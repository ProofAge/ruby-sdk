#!/usr/bin/env node
/**
 * An independent stand-in for the ProofAge API, for the Ruby SDK's end-to-end tests.
 *
 * It started as a copy of the Node SDK's runtimes/stand-in.mjs (proofage-node-client commit
 * c2080ee) and is extended to answer all 17 operations with fixture bodies, to strip a path
 * prefix as a proxy would, and to inject status sequences. It checks every request the way
 * app/Support/Api/CanonicalRequest.php and VerifyHmacSignature do, with its own code on
 * node:crypto, never the SDK's, and it rebuilds the canonical string from the request target
 * exactly as received (req.url), so a re-encoded path or query, a wrong multipart encoding or a
 * wrong signature is refused with 401 just as production would refuse it.
 *
 *   node stand-in.mjs [--port N] [--host ADDR] [--prefix /proxy]     prints "listening <port>" once ready
 *
 * Control endpoints (never signed, never counted):
 *   GET  /__log      every request seen: method, requestUri, verdict, status, header values
 *   POST /__reset    forget the log, the injections, the uploads, the replay memory and the clock
 *   POST /__inject   queue canned answers: {match, status, body, headers, beforeAuth, count}
 *                    match is "METHOD /path-prefix" (empty matches any); beforeAuth answers
 *                    before the signature is checked
 *   POST /__clock    {"offsetSeconds": N}: the server's clock (window check and Date header)
 */
import { createHash, createHmac, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';

export const API_KEY = 'pk_test_standin';
export const SECRET_KEY = 'sk_test_standin';
export const VERIFICATION_ID = '0192a3b4-c5d6-7e8f-9a0b-1c2d3e4f5a6b';
const TOLERANCE_SECONDS = 300;

const state = { log: [], inject: [], uploads: new Map(), seenSignatures: new Set(), clockOffset: 0 };

const args = process.argv.slice(2);
const option = (name, fallback) => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : fallback;
};
const PREFIX = option('--prefix', '');

const serverNow = () => Date.now() + state.clockOffset * 1000;

/** PHP rawurlencode (RFC 3986): encodeURIComponent plus the five characters it leaves alone. */
function rawUrlEncode(value) {
  return encodeURIComponent(value).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
}

function hmacHex(secret, message) {
  return createHmac('sha256', secret).update(message).digest('hex');
}

function sameHex(a, b) {
  return typeof a === 'string' && a.length === b.length && timingSafeEqual(Buffer.from(a), Buffer.from(b));
}

function phpDecode(part) {
  try {
    return decodeURIComponent(part.replace(/\+/g, ' '));
  } catch {
    return part;
  }
}

/** Symfony's Request::normalizeQueryString: pairs decoded the PHP way, sorted by key, encoded again. */
function normalizeQuery(raw) {
  const pairs = raw
    .split('&')
    .filter((part) => part !== '')
    .map((part) => {
      const at = part.indexOf('=');
      const key = at < 0 ? part : part.slice(0, at);
      const value = at < 0 ? '' : part.slice(at + 1);
      return [phpDecode(key), phpDecode(value)];
    });
  pairs.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return pairs.map(([k, v]) => `${rawUrlEncode(k)}=${rawUrlEncode(v)}`).join('&');
}

async function parseMultipart(contentType, rawBody) {
  const form = await new Request('http://stand-in', { method: 'POST', headers: { 'content-type': contentType }, body: rawBody }).formData();
  const fields = [];
  const files = [];
  for (const [key, value] of form.entries()) {
    if (typeof value === 'string') {
      fields.push([key, value]);
    } else {
      const bytes = Buffer.from(await value.arrayBuffer());
      files.push({ name: value.name, type: value.type, bytes, hash: createHash('sha256').update(bytes).digest('hex') });
    }
  }
  return { fields, files };
}

/** The legacy canonical string, then "{X-Timestamp}." in front of it, as the middleware builds it. */
async function canonicalRequest(method, rawPath, rawQuery, headers, rawBody) {
  let canonical = method.toUpperCase() + rawPath;
  const query = normalizeQuery(rawQuery);
  if (query) canonical += `?${query}`;
  const contentType = headers['content-type'] ?? '';
  if (contentType.startsWith('multipart/form-data')) {
    const { fields, files } = await parseMultipart(contentType, rawBody);
    fields.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
    const built = fields.map(([k, v]) => `${rawUrlEncode(k)}=${rawUrlEncode(v)}`).join('&');
    canonical += `\n${built}\n${files.map((f) => f.hash).sort().join(',')}`;
    return { canonical, files };
  }
  return { canonical: canonical + rawBody.toString('utf8'), files: [] };
}

/** Why the request would be refused, or null when production would accept it. */
async function refusal(method, rawPath, rawQuery, headers, rawBody) {
  if (headers['x-api-key'] !== API_KEY) return { reason: 'X-API-Key is not the public key', status: 401, code: 'INVALID_API_KEY' };
  const timestamp = headers['x-timestamp'];
  if (!/^\d{1,12}$/.test(timestamp ?? '')) return { reason: 'X-Timestamp is missing or malformed', status: 401, code: 'MISSING_TIMESTAMP' };
  if (Math.abs(Math.floor(serverNow() / 1000) - Number(timestamp)) > TOLERANCE_SECONDS) {
    return { reason: 'X-Timestamp is outside the window', status: 401, code: 'TIMESTAMP_OUT_OF_RANGE' };
  }
  const { canonical, files } = await canonicalRequest(method, rawPath, rawQuery, headers, rawBody).catch(() => ({ canonical: null, files: [] }));
  if (canonical === null) return { reason: 'multipart body does not parse', status: 401, code: 'INVALID_SIGNATURE' };
  const expected = hmacHex(SECRET_KEY, `${timestamp}.${canonical}`);
  if (!sameHex(headers['x-hmac-signature'], expected)) {
    return { reason: 'X-HMAC-Signature does not match', status: 401, code: 'INVALID_SIGNATURE' };
  }
  if (method === 'POST' && (rawPath === '/v1/verifications' || rawPath === '/v1/webhook-subscriptions') &&
      !/^[\x21-\x7e]{1,255}$/.test(headers['idempotency-key'] ?? '')) {
    return { reason: 'Idempotency-Key missing on a create', status: 400, code: 'IDEMPOTENCY_KEY_REQUIRED' };
  }
  if (method !== 'GET' && method !== 'HEAD') {
    if (state.seenSignatures.has(expected)) return { reason: 'replayed request', status: 401, code: 'REPLAYED_REQUEST' };
    state.seenSignatures.add(expected);
  }
  return { files };
}

function send(res, status, body, headers = {}) {
  const out = { date: new Date(serverNow()).toUTCString(), ...headers };
  if (body !== null && body !== undefined && body !== '' && !out['content-type']) out['content-type'] = 'application/json';
  res.writeHead(status, out);
  res.end(status === 204 || body === null || body === undefined ? '' : body);
}

const reply = (res, status, value, headers) => send(res, status, JSON.stringify(value), headers);

function verification(status, extra = {}) {
  return {
    id: VERIFICATION_ID, external_id: 'order-42', external_metadata: { plan: 'pro' }, redirect_url: null, status, reason: null,
    duplicate_check: { checked: true, duplicate_count: 0, duplicates: [] }, erasure: null,
    privacy_mode: 'protected', private_discard_media: null, private_skip_device_signals: null, private_data_deleted_at: null,
    consent_accepted_at: '2026-12-06T10:00:00+00:00', created_at: '2026-12-06T09:59:00+00:00', updated_at: '2026-12-06T10:00:00+00:00',
    ...extra,
  };
}

/** The 17 operations, answered with fixtures. */
function route(method, path, headers, rawBody, files, res) {
  const id = `/v1/verifications/${VERIFICATION_ID}`;
  const isMultipart = (headers['content-type'] ?? '').startsWith('multipart/');
  let input = {};
  if (rawBody.length > 0 && !isMultipart) {
    try { input = JSON.parse(rawBody.toString('utf8')); } catch { input = {}; }
  }
  const is = (m, p) => method === m && path === p;
  if (is('GET', '/v1/workspace')) {
    return reply(res, 200, { id: 'ws_1', name: 'Stand-in', flow_type: 'age', mode: 'test', age_mode: 'threshold', age_threshold: 18,
      verification_type: 'age', redirect_url: null, webhook_url: 'https://example.com/hook', webhook_include_document_data: false,
      allow_expired_documents: false, allow_duplicate_accounts: true,
      privacy_mode: 'protected', private_discard_media: null, private_skip_device_signals: null });
  }
  if (is('GET', '/v1/consent')) return reply(res, 200, { id: 3, version: 3, text_sha256: 'ab'.repeat(32), url: 'https://proofage.net/consent/3' });
  if (is('POST', '/v1/verifications')) {
    return reply(res, 201, verification('created', { external_id: input.external_id ?? null, external_metadata: input.external_metadata ?? null,
      url: 'https://idv.proofage.net/q/AB12cd34Ef', consent_accepted_at: null }));
  }
  if (is('GET', '/v1/verifications')) return reply(res, 200, { data: [verification('approved', { external_metadata: [] })], next_cursor: 'cursor-2' });
  if (is('GET', id)) return reply(res, 200, verification('approved'));
  if (is('POST', `${id}/consent`)) return reply(res, 200, { consent_version_id: input.consent_version_id, consent_accepted_at: '2026-12-06T10:00:00+00:00' });
  if (is('POST', `${id}/media`)) {
    if (files.length !== 1) return reply(res, 422, { message: 'bad multipart' });
    state.uploads.set(VERIFICATION_ID, files[0]);
    return send(res, 200, '');
  }
  if (is('POST', `${id}/submit`)) return send(res, 200, '');
  if (is('GET', `${id}/document`)) {
    return reply(res, 200, {
      document: { type: 'passport', issuing_country: 'DE', issuing_subdivision: null,
        fields: { first_name: 'Erika', last_name: 'Mustermann', date_of_birth: '1990-01-02', document_number: 'C01X00T47' } },
      media: [{ id: 'media-1', type: 'document_front', url: `https://api.proofage.net${id}/media/media-1` }],
      meta: { attempt_id: 'att_1' },
    });
  }
  if (is('GET', `${id}/media/media-1`)) {
    const upload = state.uploads.get(VERIFICATION_ID);
    return send(res, 200, upload ? upload.bytes : Buffer.alloc(0), { 'content-type': upload?.type || 'image/jpeg' });
  }
  if (is('GET', `${id}/estimation`)) {
    return reply(res, 200, { verification_id: VERIFICATION_ID, attempt_id: 'att_1',
      age_threshold: { minimum: 18, passed: true, confidence: 0.97 }, gender: { value: 0, confidence: 0.88 } });
  }
  if (is('POST', `${id}/blocked-face`)) return send(res, 204, '');
  if (is('DELETE', `${id}/personal-data`)) {
    return reply(res, 200, verification('approved', { erasure: { erased_at: '2026-12-06T10:05:00+00:00', scope: 'personal_data',
      reason: input.reason_code ?? null, requested_via: 'customer' } }));
  }
  if (is('POST', `${id}/test-outcome`)) return reply(res, 200, verification(input.status ?? 'approved'));
  if (is('POST', '/v1/webhook-subscriptions')) {
    return reply(res, 201, { id: 'whs_1', url: input.url, statuses: input.statuses ?? null, include_document_data: input.include_document_data === true,
      created_at: '2026-12-06T10:00:00+00:00' });
  }
  if (is('GET', '/v1/webhook-subscriptions')) {
    return reply(res, 200, { data: [{ id: 'whs_1', url: 'https://example.com/h', statuses: null, include_document_data: false, created_at: '2026-12-06T10:00:00+00:00' }] });
  }
  if (is('DELETE', '/v1/webhook-subscriptions/whs_1')) return send(res, 204, '');
  return reply(res, 404, { error: { code: 'NOT_FOUND', message: `${method} ${path}` } });
}

function takeInjection(method, path, beforeAuth) {
  for (let i = 0; i < state.inject.length; i += 1) {
    const inj = state.inject[i];
    if (Boolean(inj.beforeAuth) !== beforeAuth) continue;
    if (inj.match) {
      const [m, prefix] = inj.match.split(' ');
      if (m !== method || !path.startsWith(prefix)) continue;
    }
    inj.count = (inj.count ?? 1) - 1;
    if (inj.count <= 0) state.inject.splice(i, 1);
    return inj;
  }
  return null;
}

async function readBody(req) {
  const chunks = [];
  for await (const chunk of req) chunks.push(chunk);
  return Buffer.concat(chunks);
}

async function control(req, res, pathname, rawBody) {
  if (req.method === 'GET' && pathname === '/__log') return reply(res, 200, state.log), true;
  if (req.method === 'POST' && pathname === '/__reset') {
    state.log = []; state.inject = []; state.uploads = new Map(); state.seenSignatures = new Set(); state.clockOffset = 0;
    return reply(res, 200, { ok: true }), true;
  }
  if (req.method === 'POST' && pathname === '/__inject') {
    const parsed = JSON.parse(rawBody.toString('utf8') || '[]');
    state.inject.push(...(Array.isArray(parsed) ? parsed : [parsed]));
    return reply(res, 200, { queued: state.inject.length }), true;
  }
  if (req.method === 'POST' && pathname === '/__clock') {
    state.clockOffset = Number(JSON.parse(rawBody.toString('utf8')).offsetSeconds ?? 0);
    return reply(res, 200, { ok: true }), true;
  }
  return false;
}

const server = createServer(async (req, res) => {
  const rawBody = await readBody(req);
  const target = req.url;
  if (target.startsWith('/__') && (await control(req, res, target.split('?')[0], rawBody))) return;

  const entry = {
    method: req.method, requestUri: target, verdict: null, status: null,
    sdk: req.headers['x-proofage-sdk'] ?? null, userAgent: req.headers['user-agent'] ?? null,
    idempotencyKey: req.headers['idempotency-key'] ?? null, timestamp: req.headers['x-timestamp'] ?? null,
    signature: req.headers['x-hmac-signature'] ?? null, accept: req.headers.accept ?? null,
    contentType: req.headers['content-type'] ?? null, contentLength: req.headers['content-length'] ?? null,
    marker: req.headers['x-test-marker'] ?? null, bodyBase64: rawBody.toString('base64'),
  };
  const finish = (status, verdict) => { entry.status = status; entry.verdict = verdict; state.log.push(entry); };
  if (req.headers['x-test-marker']) res.setHeader('x-echo-marker', req.headers['x-test-marker']);

  try {
    // The request target exactly as received, with a proxy's prefix removed.
    let stripped = target;
    if (PREFIX) {
      if (!target.startsWith(`${PREFIX}/`)) { send(res, 404, '{"message":"no such prefix"}'); return finish(404, 'outside the prefix'); }
      stripped = target.slice(PREFIX.length);
    }
    const q = stripped.indexOf('?');
    const rawPath = q < 0 ? stripped : stripped.slice(0, q);
    const rawQuery = q < 0 ? '' : stripped.slice(q + 1);

    const before = takeInjection(req.method, rawPath, true);
    if (before) { send(res, before.status, before.body ?? '', before.headers ?? {}); return finish(before.status, 'injected before auth'); }

    const verdict = await refusal(req.method, rawPath, rawQuery, req.headers, rawBody);
    if (verdict.reason) {
      reply(res, verdict.status, { error: { code: verdict.code, message: verdict.reason } });
      return finish(verdict.status, verdict.reason);
    }
    const after = takeInjection(req.method, rawPath, false);
    if (after) { send(res, after.status, after.body ?? '', after.headers ?? {}); return finish(after.status, 'accepted'); }
    route(req.method, rawPath, req.headers, rawBody, verdict.files, res);
    return finish(res.statusCode, 'accepted');
  } catch (error) {
    entry.error = String(error);
    send(res, 500, JSON.stringify({ message: String(error) }));
    return finish(500, `stand-in error: ${error}`);
  }
});

server.keepAliveTimeout = 0; // never close an idle keep-alive connection: the fork scenarios hold pooled sockets for a while
server.listen(Number(option('--port', '0')), option('--host', '127.0.0.1'), () => {
  console.log(`listening ${server.address().port}`);
});
