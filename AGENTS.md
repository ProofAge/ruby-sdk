# ProofAge Ruby SDK — API contract for agents

Implements ProofAge SDK standard v2 (https://github.com/ProofAge/sdk-standard/tree/v2).

This gem (`proofage`, module `ProofAge`, `require "proofage"`) wraps the ProofAge v1 HTTP API with the
Ruby standard library only: it has no runtime dependency and no native extension. Resources hang off
the client: `client.workspace`, `client.verifications` and `client.webhook_subscriptions`. Request
fields are **keyword arguments named exactly as the API's properties** (an unknown keyword is an
`ArgumentError` from Ruby itself); IDs are positional. A call that answers with an empty body returns
`nil`. Responses are `ProofAge::Model` objects with a reader per field (`created.url`,
`verification.status`); they are lenient: a field the SDK does not know yet is kept (read it with
`obj[:name]` or `obj.to_h`), and an enum value the SDK does not know yet arrives as a plain String
(compare with the `ProofAge::VerificationStatus::…` constants and always handle the default case). A
machine-readable spec ships next to this file as `openapi.json` (authoritative for endpoints and
request bodies; where it does not describe a response, the shapes below are authoritative). Find both
files with `gem contents proofage` or next to `Gem.loaded_specs["proofage"].full_gem_path`.

Requests send `X-API-Key`, `X-Timestamp` and `X-HMAC-Signature`. JSON field names are **snake_case**
to match the API, and so are the readers. A single object is never wrapped in `data`; the two list
endpoints answer `{ data: [...] }` (plus `next_cursor` on `GET /verifications`). Absent or `null`
fields read as `nil`. Timestamps (`created_at`, `updated_at`, `consent_accepted_at`, `private_data_deleted_at`, `erased_at`,
`verified_at`, `reference_verified_at`) read as `Time`; a value that does not parse is returned as the
String received, never an exception. Date-only fields (`date_of_birth`, `issue_date`, `expiry_date`)
stay Strings (`YYYY-MM-DD`). Free-form values the API passes through raw (`external_metadata` in
responses, and `external_metadata`, `document`, `reauth`, `duplicate_of`, `fingerprint_signals`,
`manual_moderation` on a webhook event) are returned as received: normally a Hash with String keys,
but a PHP empty array arrives as `[]`, and a missing value as `nil`. Check before use:
`event.manual_moderation["action"] if event.manual_moderation.is_a?(Hash)`.

```ruby
require "proofage"

client = ProofAge::Client.new                 # keys from PROOFAGE_API_KEY / PROOFAGE_SECRET_KEY
created = client.verifications.create(external_id: "order-42")
puts created.url                               # send the person to this hosted page
```

In Rails, configure once and share one client (it is thread-safe):

```ruby
# config/initializers/proofage.rb
ProofAge.configure do |c|
  c.api_key    = Rails.application.credentials.dig(:proofage, :api_key)
  c.secret_key = Rails.application.credentials.dig(:proofage, :secret_key)
end
ProofAge.client.verifications.create(external_id: order.id.to_s)
```

## Configuration

Keyword → environment variable → default. The environment variables use the **Laravel/PHP/Python/Go
SDKs' units**, so one `.env` serves them all; the keyword arguments are Ruby's (seconds).

| Keyword | Environment | Default | Notes |
|---|---|---|---|
| `api_key:` | `PROOFAGE_API_KEY` | required | Workspace API key |
| `secret_key:` | `PROOFAGE_SECRET_KEY` | required | Signs requests; never sent, never printed, never stored in an instance variable (`inspect`, `to_s`, `pp`, `to_json`, YAML, `Marshal` and error messages never show it) |
| `base_url:` | `PROOFAGE_BASE_URL` | `https://api.proofage.net` | API origin; a trailing `/v1` is stripped; a path prefix (a proxy) is allowed and is not signed; a relative URL, a non-http(s) scheme, a query, a fragment or credentials raise `ProofAge::ConfigurationError` |
| `version:` | `PROOFAGE_VERSION` | `v1` | |
| `timeout:` (**seconds**) | `PROOFAGE_TIMEOUT` (**seconds**) | `30` | Bounds each socket wait (each read and write; the TCP connect and the TLS handshake get at most 10 s each), not the whole attempt. Node reads the variable in milliseconds |
| `retry_attempts:` | `PROOFAGE_RETRY_ATTEMPTS` | `3` | `1` means no retries |
| `retry_delay:` (**seconds**) | `PROOFAGE_RETRY_DELAY` (**milliseconds**) | `1.0` | Linear backoff unit (delay × attempt); `PROOFAGE_RETRY_DELAY=1000` is one second; `0` means no delay |
| `retry_after_cap:` (**seconds**) | `PROOFAGE_RETRY_AFTER_CAP` (**whole seconds**) | `60` | The longest `Retry-After` a call waits for (a 429, or a 409 `IDEMPOTENCY_KEY_IN_PROGRESS`); a longer one is raised at once with `retry_after` set. `0` never waits. In code that serves a request, or in a job with a short timeout, lower it or rescue `RateLimitError` and use `retry_after`. A negative number, `NaN` or a non-number is a `ConfigurationError`; the environment value must be a whole number (`5`, not `2.5`) |
| `adapter:` | — | owned `ProofAge::HTTP::NetHTTPAdapter` | An object answering `call(request)`; see "Adapters". A supplied adapter is the caller's responsibility, in a forked child too |
| `sdk_tokens:` | — | `[]` | `name/version` tokens for a package wrapping this SDK (see "SDK identification") |
| `user_agent:` | — | SDK default | Replaces the User-Agent; `X-ProofAge-Sdk` is still sent |
| `clock:` | — | `-> { Time.now }` | For tests |

An empty String in a keyword or variable counts as unset. `ProofAge::Client.new` raises
`ProofAge::ConfigurationError` (the message names the variable to set) for a missing key, an invalid
`base_url`, a bad `sdk_tokens` entry or `user_agent`, an environment number that does not parse, and
`timeout <= 0` or `retry_attempts < 1`. A `ProofAge::Client` is safe to share between threads and
fibers. Redirects are **never followed** (a 3xx is an `UnexpectedResponseError`). `ProofAge.configure`
stores settings for `ProofAge.client` (one memoised client) and is the default source of the keys of
the webhook helpers; `ProofAge.reset!` is for tests. `client.close` closes the pooled connections of an
adapter the client owns.

## Errors

Every error the SDK raises on purpose is a `ProofAge::Error`. A bad argument to a method call (an empty
ID, a `file:` that is not an IO, a Pathname or bytes) is an `ArgumentError`.

| Kind | When | Carries |
| --- | --- | --- |
| bad request | 400 | error code |
| authentication | 401 | error code |
| payment required | 402 | error code |
| permission | 403 | error code |
| not found | 404 | error code |
| conflict | 409 | error code |
| validation | 422 | field errors, and the error code when the body has one |
| rate limit | 429 | the wait from `Retry-After`, in seconds, or nothing when the API sent none; the error code when the body has one |
| server | 5xx | status, and the error code when the body has one |
| network / timeout | no HTTP response | the underlying error as its cause |
| webhook verification | rejected webhook | reason code |

Every kind, the webhook verification error included, descends from the SDK's one base error, so catching the base catches them all. A failure below HTTP is always wrapped in the network kind, with the original error kept as its cause.

The error code is the API's machine-readable `code`, for example `INVALID_SIGNATURE`. The API adds codes without an SDK release: branch on the ones you know and handle the rest by kind.

A 429 whose `Retry-After` is at most the cap (60 seconds by default, set in the client options) is waited out and retried by the SDK. Above the cap the rate-limit error is raised at once, carrying the wait. In code that serves a request, or in a job with a short timeout, lower the cap or catch the rate-limit error and use its wait.

```
ProofAge::Error < StandardError
├── ConfigurationError          bad setting, caught before sending
├── TransportError              no usable answer; cause is the adapter's error
│   └── TimeoutError
├── APIError                    an error status: status, code, api_message, error_data, validation_errors,
│   │                           retry_after (Float seconds), http_method, path, response_body
│   ├── BadRequestError (400)  AuthenticationError (401)  PaymentRequiredError (402)
│   ├── PermissionDeniedError (403)
│   ├── NotFoundError (404)  ConflictError (409)  ValidationError (422)  RateLimitError (429)
│   ├── ServerError (5xx)
│   └── UnexpectedResponseError
└── WebhookVerificationError    code, http_status
```

`error.message` includes the method, path, status and code. Branch on `error.code` for the reason, and
rescue the class for the kind:

```ruby
begin
  client.verifications.upload_media(id, file: image, type: "selfie")
rescue ProofAge::ValidationError => e
  e.code == "FACE_NOT_FOUND"            # a 422 media rejection
rescue ProofAge::NotFoundError          # 404
rescue ProofAge::RateLimitError         # 429, after the retries ran out
rescue ProofAge::TimeoutError           # a socket wait exceeded `timeout`
end
```

| Class | Status | Notes |
|---|---|---|
| `BadRequestError` | 400 | `IDEMPOTENCY_KEY_INVALID` |
| `AuthenticationError` | 401 | also `TIMESTAMP_OUT_OF_RANGE` (second time), `REPLAYED_REQUEST` (second time), `MISSING_SIGNATURE` |
| `PaymentRequiredError` | 402 | code `PAYMENT_METHOD_REQUIRED`; `error_data` has `free_verifications_remaining`, `trial_ends_at`, `trial_active` |
| `PermissionDeniedError` | 403 | `TEST_WORKSPACE_ONLY` from `set_test_outcome` in a live workspace; `VERIFICATION_MISMATCH` from `erase_personal_data` |
| `NotFoundError` | 404 | also an unknown webhook subscription; `MEDIA_NOT_FOUND` |
| `ConflictError` | 409 | `VERIFICATION_PROCESSING`, `ERASURE_IN_PROGRESS`, `IDEMPOTENCY_KEY_REUSED`, `REAUTH_HOSTED_ONLY` |
| `ValidationError` | 422 | `validation_errors`; media rejections carry `code` (e.g. `FACE_NOT_FOUND`); also `INVALID_STATUS`, `WEBHOOK_SUBSCRIPTION_LIMIT`, `VERIFICATION_NOT_FINAL`, `VALIDATION_ERROR`, `MISSING_REQUIRED_MEDIA` |
| `RateLimitError` | 429 | `retry_after` set when sent; `RATE_LIMIT`, `REAUTH_RATE_LIMITED` |
| `ServerError` | 5xx | `ERASURE_FAILED` (503) from `erase_personal_data` |
| `UnexpectedResponseError` | any | a 2xx that is not JSON or is empty where an object is promised (`base_url` most likely points at a website), a body over 32 MiB (download error bodies over 1 MiB), or a redirect |
| `APIError` | other | any other status, such as `418`: the base class itself, with no narrower kind |

The API uses four error body shapes; the client reads all of them:

- `{ error: { code, message } }` — most errors (401 auth, 429 `RATE_LIMIT`, submit 422, media download 404, test outcome 403 `TEST_WORKSPACE_ONLY` and 422 `INVALID_STATUS`, subscription 422 `WEBHOOK_SUBSCRIPTION_LIMIT`, and on an erasure 403 `VERIFICATION_MISMATCH`, 409 `VERIFICATION_PROCESSING` / `ERASURE_IN_PROGRESS`, 422 `VERIFICATION_NOT_FINAL` and 503 `ERASURE_FAILED`). `error_data` is the inner Hash.
- `{ code, message, ...extra }` — flat: `402 PAYMENT_METHOD_REQUIRED` and media-quality rejections on upload (`422`, e.g. `FACE_NOT_FOUND`; `500 VALIDATION_SERVICE_UNAVAILABLE`). `error_data` is the whole body.
- `{ message, errors }` — request validation (`422`). `code` is `nil`; `validation_errors` has the fields (`{"field" => ["message", …]}`).
- `{ message }` — `403` (verification not in your workspace) and `404`.

## Retries

| Request | Retried on | Never retried on |
|---|---|---|
| `GET` | 408, 429, 5xx, timeouts, transport errors | other 4xx |
| A call with an `Idempotency-Key` (`verifications.create`, `webhook_subscriptions.create`) | as `GET`, plus `409 IDEMPOTENCY_KEY_IN_PROGRESS` honouring `Retry-After`; the same key on every attempt | other 4xx |
| Any other `POST` / `DELETE` | 429; transport errors raised **before** the request was sent (DNS failure, connection refused, host or network unreachable, a TCP connect timeout) | 5xx, timeouts, a dropped connection, a TLS failure: the server may already have acted |
| `download_media` | nothing (the clock-skew resend only) | every status |

Every attempt is stamped with a fresh `X-Timestamp` and signed anew; Net::HTTP's own silent resend is
switched off, so the SDK alone decides what is sent twice. A non-GET answered `401 REPLAYED_REQUEST` (a
byte-identical request was signed in the same second; the server refuses it before anything runs) is
resent **once** in the next whole second, outside `retry_attempts`; a second one is raised. Before any
re-attempt of a non-GET the client waits until its clock is in a later second than the previous
attempt's. On `401 TIMESTAMP_OUT_OF_RANGE` with a parseable `Date` header the client stores the offset
(server `Date` minus local clock), uses it for every later timestamp and resends once, outside
`retry_attempts`. A 429 waits for `Retry-After` (seconds or an HTTP date) when it is at most
`retry_after_cap` (60 s by default; `0` never waits) — a longer one is raised at once with `retry_after`
set. The same cap bounds a `409 IDEMPOTENCY_KEY_IN_PROGRESS`. A 429 without `Retry-After` is retried with
`retry_delay × attempt` on every method, whatever its code, except `REAUTH_RATE_LIMITED`: it clears over 24
hours, so it is raised at once as a `RateLimitError` with `retry_after` nil. There is no whole-call deadline: `timeout` bounds each socket wait.

## Auth / HMAC

- `X-API-Key`: workspace API key (plaintext; the server SHA256-hashes it).
- `X-Timestamp`: current Unix time in seconds, sent on every request. The signature then covers
  `{X-Timestamp}.{canonical string}`. The server accepts a timestamp within 300 seconds and a signed
  request other than GET once.
- `Idempotency-Key`: sent only by the two create calls, a UUID per call kept across retries, or your
  `idempotency_key:` (1 to 255 printable ASCII characters, 0x21–0x7E; anything else raises
  `ArgumentError` before sending). Within 24 hours the same key and request return the first response
  (header `Idempotent-Replayed: true`). Errors: `400 IDEMPOTENCY_KEY_INVALID`, `409 IDEMPOTENCY_KEY_REUSED`
  (the same key with a different request), `409 IDEMPOTENCY_KEY_IN_PROGRESS` (the first call is still
  running; the SDK waits).
- `X-HMAC-Signature`: hex HMAC-SHA256 with the secret key over a canonical string:
  - JSON / no-file requests: `{ts}.` + `METHOD` + `/{version}/{path}` + `?query` + raw body (direct
    concatenation; the query part only when there is one, keys sorted and keys and values RFC
    3986-encoded, so `approved,declined` is `approved%2Cdeclined` and a space `%20`). The client sends
    exactly the query and body bytes it signed; an empty payload (`{}`) sends no body and signs the empty
    string. The body is `JSON.generate` of the keyword arguments with `nil` values dropped (never
    `to_json`, so ActiveSupport changes nothing).
  - Multipart (file) requests: `{ts}.METHOD/{version}/{path}\n{fields}\n{comma-joined sorted sha256(file) hashes}`
    where `{fields}` is PHP `http_build_query(ksort($fields), '', '&', PHP_QUERY_RFC3986)`.
- `ProofAge::Signing` has the pure functions (`canonical_json`, `canonical_multipart`, `query_string`,
  `hmac_hex`); golden vectors: `test/sdk-standard/fixtures/hmac-vectors.json` in the source repository.
- `client.request(:post, "verifications", body: { external_id: "x" }, query: nil, idempotency_key: nil)`
  sends any signed JSON request and returns the parsed JSON (a Hash with String keys), for a field or an
  endpoint the SDK does not model yet; `endpoint` is relative to `/{version}/`, and the caller escapes
  path segments (`ProofAge::Signing.raw_url_encode`). An endpoint with `?`, `#`, a backslash, a space, a
  control character or a `.`/`..` segment raises `ArgumentError`, and so does a `query:` key that is all digits or contains `.`, a space, `[` or `]` (the server re-normalises such keys, so the signature would not match).

## Endpoints

Request keywords are only the fields the public API documents. A `nil` keyword is not sent.

### GET /workspace — `client.workspace.get` → `WorkspaceInfo`
Request: none.
Response: `{ id, name, flow_type, mode, age_mode, age_threshold, verification_type, redirect_url, webhook_url, webhook_include_document_data, allow_expired_documents, allow_duplicate_accounts, privacy_mode, private_discard_media, private_skip_device_signals }` (`age_mode`, `age_threshold`, `redirect_url` and `webhook_url` may be `nil`). `webhook_include_document_data: false` means webhooks to `webhook_url` leave out `document`, `fingerprint_signals` and `manual_moderation.performed_by`, and no `data.updated` is sent there. `privacy_mode` is `private` or `protected`. `private_discard_media: true` means photos, video and document data are deleted right after the decision; `private_skip_device_signals: true` means no device fingerprint, IP address or device data is collected; both are `nil` in Protected mode. Read-only: the settings are changed in the console or through the MCP server.

### GET /consent — `client.workspace.consent` → `ConsentInfo`
Request: none.
Response: `{ id: Integer, version: Integer, text_sha256: String, url: String }` (`version` is informational: accept consent with `id` and `text_sha256`)

### POST /verifications — `client.verifications.create(**fields, idempotency_key: nil)` → `CreatedVerification`
Request (all optional): `callback_url: String(<=2048)`, `external_id: String(<=255)`, `external_metadata: Hash`, `metadata: Hash`, `reference_verification_id: String(uuid)`. `reference_verification_id` makes the session a **face re-verification** (see below).
Response (`201`): `{ id, external_id, external_metadata, redirect_url, status, reason, duplicate_check: DuplicateCheck, erasure: Erasure | nil, privacy_mode, private_discard_media: Boolean | nil, private_skip_device_signals: Boolean | nil, private_data_deleted_at: Time | nil, consent_accepted_at, created_at, updated_at, reauth: Reauth | nil, url }` — `url` is the hosted session the person opens. `reauth` is set on a face re-verification only.
Errors: `402` `PaymentRequiredError`; `422` `ValidationError`; `400` `BadRequestError` `IDEMPOTENCY_KEY_INVALID` and `409` `IDEMPOTENCY_KEY_REUSED` (see *Auth / HMAC*); and, only when `reference_verification_id` is sent, the refusals under *Face re-verification*.

### Face re-verification — `client.verifications.create(reference_verification_id: "…")`
Confirms that the person is the one who passed an earlier ID verification. Create the session with `reference_verification_id`: the `id` of an **approved, document-based verification of the same workspace** (a KYC, or an age verification done with a document; not an age estimation by selfie, not another re-verification). The person opens `url` and takes a selfie with the workspace's liveness check; no document is asked for. The selfie is compared 1:1 with the face of the reference verification and decided automatically: `approved` when it is the same person, `declined` with reason `reference.face.mismatch` when it is not, `declined` with `reference.unavailable` when the reference was erased or reversed in the meantime. There is no manual review of a re-verification.
- Not billed, in live workspaces too. The request must be HMAC-signed (the client always signs). The person completes it in the hosted page only: `POST .../consent`, `.../media` and `.../submit` answer `409 REAUTH_HOSTED_ONLY` for such a session, so this SDK's headless capture methods do not apply.
- The result is in the webhook (`event.reauth`) and in `get` / `list` as `reauth`: `{ reference_verification_id: String | nil, reference_verified_at: Time | nil }`. Nothing of the reference's document is returned. Webhook subscriptions never receive re-verifications; the workspace webhook URL does.
- In a **test** workspace nothing is analysed: the session goes to `review` on submit like any test session, and `set_test_outcome` decides it.
- Refusals when `reference_verification_id` is sent: `401 MISSING_SIGNATURE` (`AuthenticationError`), `404 REFERENCE_VERIFICATION_NOT_FOUND` (`NotFoundError`), `422 REFERENCE_NOT_APPROVED`, `422 REFERENCE_NOT_SUPPORTED`, `422 REFERENCE_UNAVAILABLE` (all `ValidationError` with `code`), `429 REAUTH_RATE_LIMITED` (`RateLimitError`; more than 10 re-verifications of one reference in a rolling 24 hours). `REAUTH_RATE_LIMITED` is not cleared by waiting seconds, so the SDK raises it at once without retrying.
- `DuplicateCheck`: `{ checked: Boolean, duplicate_count: Integer, duplicates: [ { verification_id, external_id: String | nil, similarity_score: Float, verified_at: Time | nil } ] }` — always present.
- `Erasure`: `{ erased_at: Time, scope: "personal_data", reason: String | nil, requested_via: "customer" | "proofage" | "retention" | nil }` — `nil` until the verification's personal data is erased. `reason` is an erasure reason code or `nil` if unrecorded.
- Privacy (always present): `privacy_mode`, `private_discard_media` and `private_skip_device_signals` as on the workspace, with the values the verification was created with. `private_data_deleted_at` is when Private mode finished deleting the photos, video and document data, normally within a minute of the final status; `nil` until then, and always `nil` in Protected mode and when `private_discard_media` is `false`. The decision webhook is sent first, so a read from your webhook handler can still get `nil`: read again a minute later. This deletion does not set `erasure`, because it is not an erasure. If you erase the data first, `erasure` is set and the date stays `nil`.

### Expected details — `client.verifications.create(expected_details: {…})`
**Identity (KYC) workspaces only.** The name and date of birth you expect, compared with the ID document: `first_name` and `last_name`, or `full_name` (not both), and `date_of_birth` (`YYYY-MM-DD`, past) alone or with either. Refusals: `401 MISSING_SIGNATURE` for an unsigned request (the client always signs); `422` `ValidationError` under `expected_details` for another workspace type, a face re-verification, an empty object, an unknown field or a half name.
The create response, `list`, `each` and `erase_personal_data` do not return it. `get` and `set_test_outcome` give `Verification#expected_details`, and `WebhookEvent#expected_details` the same (`ExpectedDetails`, nil when none was sent): `result` and `fields.first_name` / `.last_name` / `.full_name` / `.date_of_birth`, each with `result`, `expected`, `document`. `result` is `match`, `partial` (approved: one of two surnames, or an initial), `mismatch` or `not_compared` (`ExpectedDetailsResult`), and nil until a document is compared; the overall one is the worst. `expected` and `document` are nil after erasure or the retention period, and in a webhook without document data.
A mismatch never overrides a failed check. When the other checks pass, a mismatch gives `review` (default), `declined` or `approved`, by the workspace setting; `not_compared` gives `review` or `approved`, never `declined`. The `reason` is `expected_details.name.mismatch`, `expected_details.date_of_birth.mismatch` or `expected_details.not_compared`. A live `review` waits for your team (console **Needs review**, or the MCP server) after the person has seen the final screen: act on the webhook.

### GET /verifications — `client.verifications.list(status: nil, external_id: nil, limit: nil, cursor: nil)` → `VerificationList`
Request (query, all optional; `nil` values are left out): `status` (a String, or an Array joined with commas; `VerificationStatus::DOCUMENTS_REQUIRED` is not a filter, such a verification is stored as `started`), `external_id: String(<=255)` (exact, case-sensitive), `limit: Integer(1..100, default 20)`, `cursor: String` (the previous page's `next_cursor`; send the same filters with it).
Auto-pagination: `client.verifications.each(status: nil, external_id: nil, limit: nil, cursor: nil)` yields every `Verification` of every page (`limit` is the page size, not a total) and returns `nil`; a `next_cursor` the walk has already seen (the starting `cursor` included) raises a `ProofAge::Error` instead of looping, an empty `next_cursor` ends the walk, and every iteration of the `Enumerator` starts again from the first page; without a block it returns an `Enumerator` (`first(3)`, `lazy`, `take_while` work; a page is fetched only when the previous one is used up). An API error is raised from the iteration.
Response: `{ data: [Verification], next_cursor: String | nil }` — newest first, each item the shape `get` returns; `next_cursor` is `nil` on the last page. Only the API key's workspace is listed.
Errors: `422` `ValidationError` (unknown status, `limit` out of range).

```ruby
cursor = nil
loop do
  page = client.verifications.list(status: %w[approved declined], limit: 100, cursor: cursor)
  page.data.each { |verification| process(verification) }
  cursor = page.next_cursor
  break if cursor.nil?
end
```

### GET /verifications/{verification} — `client.verifications.get(id)` → `Verification`
Request: none.
Response: same as create **without** `url`.

### POST /verifications/{verification}/consent — `client.verifications.accept_consent(id, consent_version_id:, text_sha256:)` → `AcceptConsentResult`
Request: `consent_version_id: Integer, text_sha256: String(64 hex)`. Both come from `client.workspace.consent` (`id` and `text_sha256`). Custom capture flows only.
Response: `{ consent_version_id: Integer, consent_accepted_at: Time }`

### POST /verifications/{verification}/media — `client.verifications.upload_media(id, file:, type:, side: nil, document: nil, filename: nil, content_type: nil)` → `nil`
Request (multipart): `file:` an IO (anything with `read`: `File`, `StringIO`, `Tempfile`, `ActionDispatch::Http::UploadedFile`), a `Pathname` (read with `File.binread`) or a String of the file's **bytes**. **A String is bytes, never a path**: pass `Pathname.new(path)` or `File.open(path, "rb")` for a file on disk. An IO is rewound when it can be, set to `binmode` and read once, fully, into memory because the file is hashed for the signature and may be sent more than once; image, <=10 MB; documents >=200px per edge. `type:` `MediaType::SELFIE` or `MediaType::DOCUMENT`; `side:` (`DocumentSide::FRONT`/`BACK`) and `document:` (`DocumentType::ID`, `DRIVER_LICENSE`, `PASSPORT`, `RESIDENCE_PERMIT`) are required when `type` is `document`. `type`, `side` and `document` must be Strings (use the constants). Optional `filename:` (default the File/Pathname basename, an UploadedFile's `original_filename`, else `upload.bin`; it is sent in the part header and is not signed) and `content_type:` (default an UploadedFile's, else detected from the first bytes: JPEG, PNG, WebP, HEIC, PDF, else `application/octet-stream`). Requires consent accepted first.
Response: `200` with an **empty body** (returns `nil`).
Errors: `422` `ValidationError` with `code` when the image is rejected (e.g. `FACE_NOT_FOUND`) or `validation_errors` for invalid fields; `500` `ServerError` `VALIDATION_SERVICE_UNAVAILABLE`.

### POST /verifications/{verification}/submit — `client.verifications.submit(id)` → `nil`
Request: none.
Response: `200` with an **empty body**. Error: `422` `{ error: { code, message } }` (e.g. `MISSING_REQUIRED_MEDIA`).

### GET /verifications/{verification}/document — `client.verifications.document(id)` → `VerificationDocument`
Request: none.
Response: `{ document: { type: String | nil, issuing_country: String | nil, issuing_subdivision: String | nil, fields: { first_name, last_name, date_of_birth, document_number, middle_name, gender, nationality, place_of_birth, address, issue_date, expiry_date } }, media: [ { id: String, type: "selfie" | "document_front" | "document_back", url: String | nil } ], meta: { attempt_id: String | nil } }`. `media.url` is `nil` once the media has been purged or is past retention.

Document semantics. `nil` means the field was not read or is not printed on that document (a passport has no address, many cards print no place of birth, the German identity card prints no sex). `type` is an open enum (`passport`, `id`, `driver_license`, `residence_permit`, `other`): `other` is a readable document that is not an identity card, passport, driving licence or residence permit, such as a health insurance card, and `id` is the same value the upload endpoint takes. `issuing_subdivision` is the state or province of issuance as a bare code (`FL` with `US`) or `nil`: filled today for US driving licences and ID cards, and kept after erasure. `issuing_country` and `nationality` are ISO 3166-1 alpha-2 (`XK` for Kosovo) and can differ, for example on a residence permit. `gender` is `F`, `M` or `X` (`X` means the document states that the sex is unspecified). `date_of_birth`, `issue_date` and `expiry_date` are `YYYY-MM-DD` Strings: a document that prints only the month or year of expiry reports the last day of that period, a partially printed birth or issue date is `nil`, and a permanent document has a `nil` `expiry_date`. `place_of_birth` is the printed text. `address` is the printed text as read (trimmed, `nil` when empty, not parsed, may contain line breaks). Age workspaces receive only `type`, `issuing_country` and `first_name`, `last_name`, `date_of_birth`, `document_number`; on them the other seven keys are absent and read as `nil`.

### GET /verifications/{verification}/media/{media} — `client.verifications.download_media(id, media_id)` / `client.verifications.download_media(id, media_id) { |chunk| … }` / `client.verifications.download_media_to(id, media_id, path)`
Without a block `download_media` returns the image bytes as a binary String. With a block the chunks are yielded as they arrive, nothing is buffered, and the method returns `nil`; if the block raises (or `break`s), the connection is closed, never reused. `download_media_to` streams to disk and returns `path`, writing a temporary file in the same directory and renaming it only after a complete 2xx download, so a failure never leaves a partial file. `media_id` is `media[].id` from `document`; check its `url` is not `nil` first. Requests send `Accept: application/json, */*;q=0.8` so errors come back as JSON. Error: `404` `NotFoundError` with `code == "MEDIA_NOT_FOUND"`. An HTTP status is never retried, 429 included, except `401 TIMESTAMP_OUT_OF_RANGE` with a `Date` header, which learns the clock offset and is resent once. `timeout` bounds each wait for a chunk. A failure while the stream is being read (a connection reset or cut short mid-body, a timeout) is a `TransportError` (a `TimeoutError` for a timeout) with the original as `cause`; an exception your own block raises is never wrapped, and `download_media_to` leaves a local file-system error (`SystemCallError`, `IOError`) as Ruby raised it. There is no opt-in pre-header retry of a download. The buffered form holds the whole file in memory; use a block or `download_media_to` for large files.

### GET /verifications/{verification}/estimation — `client.verifications.estimation(id)` → `AgeEstimation`
Request: none.
Response: `{ verification_id: String, attempt_id: String | nil, age_threshold: { minimum: Numeric | nil, passed: Boolean | nil, confidence: Float | nil }, gender: { value: Integer | nil (0=female, 1=male), confidence: Float | nil } | nil }`.

### POST /verifications/{verification}/blocked-face — `client.verifications.block_face(id, reason_code: nil, reason: nil)` → `nil`
Request: `reason_code:` a `BlockFaceReasonCode`, `reason: String(<=1000)`.
Response: `204 No Content`.

### DELETE /verifications/{verification}/personal-data — `client.verifications.erase_personal_data(id, reason_code:, reason: nil)` → `Verification`
Irreversibly erases the verification's personal data: images, recordings, document fields, analysis results and device data. The status, reason, dates, audit trail and the fact of the erasure stay. No webhook is sent. Afterwards `get` carries `erasure: { erased_at, scope: "personal_data", reason, requested_via: "customer" }`, `document` returns `nil` fields and every media item with `url: nil`, and the media download answers 404.
Request: `reason_code:` an `ErasureReasonCode` (required), `reason: String(<=1000)` (required when `reason_code` is `other`).
Response: the `Verification`, as `get` returns it, with its `erasure` block. A repeat call on an erased verification answers `200` with it again and changes nothing.
Only `approved`, `declined`, `abandoned`, `expired` and live `review` verifications can be erased (an erased review can then only be declined). Errors: `422` `ValidationError` with `code == "VERIFICATION_NOT_FINAL"` for any other status, or `code == "VALIDATION_ERROR"` and `validation_errors` for a missing or unknown `reason_code` or `other` without a `reason`; `403` `PermissionDeniedError` with `code == "VERIFICATION_MISMATCH"` for another workspace's verification; `409` `ConflictError` with `code == "VERIFICATION_PROCESSING"` (the decision was made a moment ago and the pipeline is finishing) or `"ERASURE_IN_PROGRESS"` (another erasure of it is running), with `Retry-After: 3`; `503` `ServerError` with `code == "ERASURE_FAILED"` and `Retry-After: 3` (deleting the stored files failed, the erasure was rolled back and nothing was erased; safe to call again). The SDK retries neither the 409 nor the 503: call again after about 3 seconds. Limited to 60 calls a minute per workspace (a 429 is retried).

### POST /verifications/{verification}/test-outcome — `client.verifications.set_test_outcome(id, status:, reason: nil, document: nil)` → `Verification`
**Test workspaces only.** Finishes the verification with the given outcome without a person, so an integration's handling of each outcome can be tested end to end; the decision webhooks are sent as for a real outcome. A verification nobody opened is moved through `started` and `submitted` first. Works from `created`, `started`, `submitted`, `review` and `resubmission_requested`.
Request: `status:` a `TestOutcome` (`approved`, `declined`, `review`, `resubmission_requested`), `reason: String(<=1000)` — a note kept with a `resubmission_requested` outcome in the verification's history, **not** the decision `reason` code; `document: Hash` (see below).
`document:` — nobody reads a document in a test workspace, so in a document check `approved`, `declined` and `resubmission_requested` fill it with made-up values (last name `SAMPLE`, a document number starting `TEST`), which `document` and the webhooks then carry; a plain `review` leaves it empty. Pass `document:` to choose values; keys left out stay made up. It is **one flat Hash** (no `fields` level), all keys optional Strings: `type` (a `DocumentType`), `issuing_country`, `issuing_subdivision`, `first_name`, `middle_name`, `last_name`, `date_of_birth`, `gender` (`F`, `M`, `X`), `nationality`, `place_of_birth`, `address`, `document_number`, `issue_date`, `expiry_date` (countries ISO 3166-1 alpha-2, dates `YYYY-MM-DD`). An age workspace takes only `type`, `issuing_country`, `issuing_subdivision`, `first_name`, `last_name`, `date_of_birth`, `document_number`. Not allowed in a check that reads no document, and with `review` only when the verification has expected details and the document would send it to review: that is how to rehearse a mismatch.
Response: the `Verification`, as `get` returns it, with its new `status`.
Errors: `403` `PermissionDeniedError` with `code == "TEST_WORKSPACE_ONLY"` in a live workspace (or `{ message }` for a verification of another workspace); `422` `ValidationError` with `code == "INVALID_STATUS"` when the verification is already final, or `validation_errors` for an invalid field. Not retried on 5xx.

### POST /webhook-subscriptions — `client.webhook_subscriptions.create(url:, statuses: nil, include_document_data: nil, idempotency_key: nil)` → `WebhookSubscription`
Subscribes a URL to the decision webhooks, in addition to the workspace webhook URL set in the console. Built for REST hooks such as Zapier: subscribe when an automation is turned on, delete the subscription when it is turned off. Up to 50 per workspace.
Request: `url: String` (http or https, <=2048, a public address: private, local and cloud-metadata addresses are refused), `statuses: Array<String>` (any of `approved`, `declined`, `resubmission_requested`, `review`, `abandoned`, `expired`; empty or `nil` for all of them), `include_document_data: Boolean` (API default false).
Response (`201`): `{ id: String, url: String, statuses: Array<String> | nil (nil when every decision status is delivered), include_document_data: Boolean, created_at: Time }`.
Errors: `422` `ValidationError` with `code == "WEBHOOK_SUBSCRIPTION_LIMIT"` at 50 subscriptions, or `validation_errors` for an invalid field. Sends an `Idempotency-Key` like `verifications.create`; retried on 5xx with the same key.

Deliveries have the workspace webhook's body and headers (see "Outbound webhook"), only `event == "status.updated"` (never `data.updated`) and only for the subscribed statuses. They are signed with the secret key that signed the create request while that key exists, then with the active secret key. Unless `include_document_data` is true, the body leaves out `document`, `fingerprint_signals` and `manual_moderation.performed_by`. A delivery answered `410 Gone` deletes the subscription.

### GET /webhook-subscriptions — `client.webhook_subscriptions.list` → `WebhookSubscriptionList`
Request: none.
Response: `{ data: [WebhookSubscription] }`, newest first. Not paginated (at most 50).

### DELETE /webhook-subscriptions/{subscription} — `client.webhook_subscriptions.delete(id)` → `nil`
Request: none.
Response: `204 No Content`. Deliveries already queued are not sent.
Errors: `404` `NotFoundError` for an id not in the workspace. Retried only on 429 and on a connection that was never made, never on 5xx.

A `nil`, empty, `.` or `..` ID raises `ArgumentError` before anything is sent. IDs go into the path through `ProofAge::Signing.raw_url_encode` (RFC 3986).

## Enums

All enums are open: modules of String constants with an `ALL` list; an unknown value arrives as is.

- `status` (`VerificationStatus`, generated from the API spec): `CREATED`, `STARTED`, `SUBMITTED`, `RESUBMISSION_REQUESTED`, `APPROVED`, `DECLINED`, `ABANDONED`, `EXPIRED`, `REVIEW`, or `DOCUMENTS_REQUIRED` (the last is surfaced from the latest attempt's state, not a verification status). `VerificationStatus::FINAL`, `FILTERABLE` and `SUBSCRIBABLE` are the lists of the statuses that are final, that `verifications.list(status:)` filters on and that a webhook subscription accepts; the SDK never validates a status against them (any other String is sent as is and the API decides), so a status added later works without an SDK release. `final?`, `approved?` and `needs_resubmission?` exist on `VerificationStatus` (taking a status), `Verification` and `WebhookEvent`; each is false for nil and for a status this SDK does not know.
- `status` of `set_test_outcome` (`TestOutcome`): `APPROVED`, `DECLINED`, `REVIEW`, `RESUBMISSION_REQUESTED`.
- `reason_code` of `erase_personal_data` (`ErasureReasonCode`): `data_subject_request` (the verified person asked for their data to be erased), `customer_request` (you are erasing it on your own initiative), `retention_policy` (your retention window elapsed), `test_data` (a test or synthetic session), `other` (explain in `reason`, which is then required).
- `reason_code` of `block_face` (`BlockFaceReasonCode`): `presentation_attack` (spoof: screen, print or mask), `fraudulent_document` (forged, edited, or not a real document), `scam_or_abuse` (identity may be genuine — blocked for behaviour on your platform), `underage`, `other` (explain in `reason`). Optional over the API, mandatory in the ProofAge consoles: send it whenever a person made the decision, or the block cannot be told apart from an automated one in reporting.
- `MediaType`, `DocumentSide`, `DocumentType`, `DocumentGender` (`F`, `M`, `X`) and `WebhookEventKind` (`status.updated`, `data.updated`).
- `reason` (on `declined` / `resubmission_requested` and a `review` caused by expected details; nil otherwise, `resubmission_requested` without a reason included): the String received, always. `Reason` has one constant per published code (`Reason::DOCUMENT_FACE_MISMATCH` is `"document.face.mismatch"`), generated from the API spec. `Reason::ALL` maps each code to a `Reason::Info` (`code`, `outcome`, `scope`), `Reason.lookup(code)` returns it, and `verification.reason_info` / `webhook_event.reason_info` look up the object's own reason. A retired code, a code added later and an absent reason all give `nil` and never raise. `ReasonOutcome` is `DECLINED`, `RESUBMISSION` or `REVIEW`; `ReasonScope` lists the scopes (`document`, `selfie`, …).

## Outbound webhook (ProofAge → your `callback_url` / workspace webhook URL / webhook subscription)

Headers: `X-Auth-Client` (api key), `X-Timestamp` (unix seconds), `X-HMAC-Signature`
(= hex HMAC-SHA256 of `{timestamp}.{rawJsonBody}` with the active secret key, or for a webhook
subscription the secret key that created it while that key exists),
`X-ProofAge-Webhook-Delivery-Id` (the same on every automatic retry of one delivery, a new one on a
manual resend).

The signature proves the request came from ProofAge and was not altered. The timestamp window (5 minutes by default) means a captured request cannot be sent again after it. Never skip the check.

Inside the window a captured request still verifies. Two things close that gap: apply status changes idempotently (a status you already hold changes nothing), and, if you want the gap closed completely, remember the signatures you accepted for the length of the window and refuse a repeat.

ProofAge retries a delivery your endpoint did not accept, and signs every retry again with a new timestamp, so a retry carries a different signature. The delivery ID stays the same across automatic retries (a manual resend gets a new one): de-duplicate ProofAge's retries on it. It is not covered by the signature, so it is no defence against a replay.

```ruby
# Rails: a mounted Rack app. No controller, no CSRF exemption, and the body is capped at 1 MiB.
# config/routes.rb
mount ProofAge::WebhookApp.new { |event| ProcessProofAgeEvent.perform_later(event.to_h) } => "/webhooks/proofage"

# Any framework that gives you the raw body and the headers:
begin
  event = ProofAge::Webhook.verify!(request.raw_post, request.headers)    # => ProofAge::WebhookEvent
  # or: ProofAge::Webhook.verify_request!(request)                        # Rack::Request / ActionDispatch::Request
rescue ProofAge::WebhookVerificationError => e
  head e.http_status                                                      # e.code says which check failed
end
```

- `ProofAge::Webhook.verify!(raw_body, headers, **opts)` verifies and parses; `headers` is a Rack env Hash (`HTTP_X_HMAC_SIGNATURE`), a Hash of header names in any case, or any object answering `[]` with header names (`ActionDispatch::Http::Headers`). `verify_request!(request, **opts)` reads the body from `rack.input` (at most `max_body_bytes`, default 1 MiB, refused before any hashing otherwise; an `ActionDispatch::Request` is read with `raw_post`, which reads everything). `ProofAge::Webhook.verify_signature!(raw_body:, signature:, timestamp:, auth_client:, api_key: nil, secret_key: nil, tolerance: nil, now: nil)` is the core check and returns `true` or raises. `ProofAge::Webhook.parse(raw_body)` parses without verifying. `ProofAge::Webhook.sign(raw_body, secret_key:, timestamp:)` makes a signature for tests and mock senders. `require "proofage/testing"` then `ProofAge::Testing.signed_webhook(payload, api_key:, secret_key:, timestamp: nil, delivery_id: nil)` returns a `SignedWebhook` (`body`, a binary String, and `headers`: `X-HMAC-Signature` over exactly those bytes, `X-Timestamp`, `X-Auth-Client`, `X-ProofAge-Webhook-Delivery-Id`) to test a handler without ProofAge; an empty key raises `ArgumentError`.
- `ProofAge::WebhookApp.new(api_key: nil, secret_key: nil, tolerance: nil, max_body_bytes: 1_048_576, rescue_errors: false) { |event, env| … }` is a Rack app: the error's `http_status` on a failed check (401, 400 for `INVALID_PAYLOAD`, 413 for an oversized body, 500 for a misconfiguration), 200 after the block returns, always with an empty body (`content-type: text/plain`, lower-case header names). An exception from the block is **re-raised** (the server answers 500 and your error reporter sees it; ProofAge retries the delivery); with `rescue_errors: true` it is answered 500 and its class and message go to `env["rack.errors"]`. The HTTP method is not checked.
- Keys fall back to `ProofAge.configuration` and then `PROOFAGE_API_KEY`, `PROOFAGE_SECRET_KEY`. The tolerance falls back to `PROOFAGE_WEBHOOK_TOLERANCE` (seconds, a positive integer, anything else ignored), then 300, in both directions. An explicit `tolerance:` must be an Integer, a Float or anything answering `to_f` that is not a String (an `ActiveSupport::Duration` such as `10.minutes` works), finite and above zero; anything else (`0`, a negative number, `NaN`, infinity, `"300"`, a Complex) raises `ArgumentError` when the receiver is built or called. **Nothing switches the time check off.**
- Pass the body **exactly as received**. A body that a proxy or framework re-encoded (whitespace removed, `\/` and `\uXXXX` escapes changed) is also accepted when its canonical JSON form (`JSON.stringify(JSON.parse(body))`, number literals kept as written) matches the signature (skipped for bodies over 128 KiB, which are checked against their raw bytes only).
- A repeated `X-HMAC-Signature`, `X-Timestamp` or `X-Auth-Client` header (an Array, or a value with a comma, as Rack joins repeats) is `INVALID_SIGNATURE`.
- Error codes (`WebhookVerificationError#code`, `#http_status`), in check order: `INVALID_SIGNATURE` for a repeated header; `MISSING_SIGNATURE`, `MISSING_TIMESTAMP`, `MISSING_AUTH_CLIENT` (401); `CONFIGURATION_ERROR` (500, keys missing — checked after the three headers); `INVALID_AUTH_CLIENT`, `MISSING_TIMESTAMP` for a timestamp that is not 1 to 12 digits, `TIMESTAMP_TOO_OLD`, `INVALID_SIGNATURE` (401); `INVALID_PAYLOAD` (400, correctly signed but empty, not a JSON object, not UTF-8 or not parseable); `PAYLOAD_TOO_LARGE` (413).
- `ProofAge::WebhookEvent` (a `Model`; timestamps stay Strings and loosely specified blocks are returned as received, so a format change on the sender's side cannot make parsing fail):

```
verification_id       String
event                 "status.updated" | "data.updated" | a String added later; never nil: a body without `event` (or with a null one) reads as status.updated, while event["event"] and to_h show what was received
status                VerificationStatus value; on data.updated: the current status, unchanged
external_id           String | nil
external_metadata     Hash | Array | nil
reason                String | nil       a code only on resubmission_requested, declined, or a review caused by expected details
timestamp             String
document              Hash | nil         as client.verifications.document returns it, no media; nil on a body sent before it existed, on a subscription delivery without include_document_data, and when the workspace's webhook_include_document_data is false
reauth                Hash | nil         only on a face re-verification; its document fields are all null
expected_details      ExpectedDetails | nil  only when the verification was created with expected_details; see Expected details
changed_fields        Array<String>      only on data.updated: names of what the correction changed (document.fields keys, or type, issuing_country, issuing_subdivision), no values
duplicate_detected    Boolean            the three duplicate_* keys appear together
duplicate_count       Integer
duplicate_of          Hash               { verification_id, external_id }
fingerprint_signals   Hash | nil         nil on a subscription delivery without include_document_data, and when webhook_include_document_data is false
manual_moderation     Hash | nil         after a console approve/decline: action, reason, source, performed_by (nil without document data), source_status, source_reason
delivery_id           String | nil       from X-ProofAge-Webhook-Delivery-Id, not part of the body, not signed; the same on every automatic retry: de-duplicate ProofAge's retries on it
signature             String             the verified X-HMAC-Signature (a retry carries a new one, so it is not a key for ProofAge's retries; it is the key for refusing a replay inside the window)
raw_body              String             the body as received (binary)
```

**Dispatch on `event.event` first** (or use `status_updated?` / `data_updated?`). `status.updated` (a body without `event` reads as this) is every webhook you already know: the verification moved to `status`. `data.updated` means someone on the tenant's team corrected document fields the reader got wrong (console or MCP): `status` is the current one and a correction never changes it, `document` holds the corrected values and `changed_fields` names what changed. It is not a decision: update the stored document fields and leave the verification's status alone. A handler that ignores `event` sees what looks like a resend of the same status, which it must tolerate anyway. An event added later arrives as a plain String.

## Adapters

`adapter:` is any object that answers `call(request)` with a `ProofAge::HTTP::Response`:

```ruby
# request: ProofAge::HTTP::Request  verb ("GET"…), url (String, sent byte for byte), headers (Hash),
#          body (binary String or nil), open_timeout, read_timeout, write_timeout (Floats), max_body_bytes
# returns: ProofAge::HTTP::Response status (Integer), headers (Hash, lower-case keys), body (String)
# with a block: yield the chunks of a 2xx body and return a Response whose body is nil
adapter.call(request) { |chunk| ... }
```

An adapter must not follow redirects, must not retry, must not re-encode the URL, and must raise
`ProofAge::HTTP::ConnectError` (the request certainly did not leave: DNS failure, connection refused,
unreachable, a TCP connect timeout), `ProofAge::HTTP::TimeoutError`, `ProofAge::HTTP::BodyTooLarge` (the
answer exceeds `max_body_bytes`) or `ProofAge::HTTP::Error` (anything else, with the original as `cause`).
The default adapter is `ProofAge::HTTP::NetHTTPAdapter` (a small keep-alive pool, a fork guard, the
proxy from `https_proxy` / `http_proxy` / `no_proxy`). `require "proofage/adapters/faraday"` loads
`ProofAge::Adapters::Faraday` (Faraday 2.x; never a dependency of this gem).

## Process models

One client per process, shared by every thread and fiber, is the intended use (Puma, Falcon, Sidekiq,
Lambda). A connection is checked out for one request at a time and returned to the pool only after a
complete, clean answer, so `break`, `throw`, `Timeout.timeout` and `Thread#raise` around a call can never
leave a half-read connection behind. After `fork` (Puma `preload_app!`, Unicorn, Resque) the default
adapter drops the connections it inherited without closing them, so a child never uses a socket the
parent still uses. A custom adapter you supply must do the same for itself.

## SDK identification

Every request carries `X-ProofAge-Sdk: [wrapper tokens ]ruby/{version}` (wrappers pass
`sdk_tokens: ["telegram-bot/1.2.0"]`, outermost first; a wrapper token named `ruby` is dropped, and an
entry that is not `name/version` in printable ASCII raises `ConfigurationError`) and
`User-Agent: ProofAge-Ruby/{version} (Ruby {x.y.z}; {RUBY_ENGINE})` unless you pass `user_agent:`.
Neither header is part of the signature.

## Runtimes

MRI 3.2 to 4.0, JRuby 10 and TruffleRuby, on Linux (glibc and musl), macOS and Windows; no native
extension, no dependency outside the standard library (`net/http`, `openssl`, `json`, `securerandom`,
`uri`, `time`).

## Keeping this in sync

This contract is drift-tested against `openapi.json` by `test/contract_test.rb`, so it stays aligned
with the API. Maintainers refreshing it after an API change: `bundle exec rake sync_spec` (set
`PROOFAGE_OPENAPI_SRC` to a file before the docs are published), then make `test/contract_test.rb`,
`lib/proofage/types.rb` and this file agree (`bundle exec rake generate_facts` rewrites `lib/proofage/facts.rb` from the spec's `x-proofage`); see the checklist for carrying an API change to every
client, `.ai/rules` (api-changes) in the ProofAge app repo.

The conformance fixtures, schemas and shared paragraphs of ProofAge SDK standard v2 are vendored under
`test/sdk-standard/` by `rake sync_spec` (`PROOFAGE_STANDARD_SRC` points at a local checkout);
`test/standard_test.rb` runs every case, and `rake drift` compares the bundled spec and standard with the live ones.
