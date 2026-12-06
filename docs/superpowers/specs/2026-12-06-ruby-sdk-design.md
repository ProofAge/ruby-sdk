# ProofAge Ruby SDK — gem `proofage`

Date: 2026-12-06. Status: draft, reviewed by Fable (findings folded in); decisions D1–D6 approved by the owner on 2026-12-06.

## 0. Why

ProofAge has official SDKs for Node, PHP, Laravel, Python and Go. Production traffic shows no Ruby clients yet; the owner chose Ruby as the next SDK as a bet on indie SaaS and marketplaces built with Rails. The tenant MCP tells an agent to sign requests by hand when its language has no SDK, and hand-written HMAC signing is where integrations go wrong.

What success looks like: a Rails developer or an agent adds `gem "proofage"`, creates a verification in three lines, mounts a webhook endpoint in one, and never thinks about the canonical request, timestamps, retries, replays, threads or forks.

**Goals**
- All 17 operations of the public API (`/v1`), signed exactly as `app/Support/Api/CanonicalRequest.php` does.
- The same behaviour as `@proofage/node` 0.20.1, `github.com/ProofAge/go-sdk` 0.1.0 and `proofage` (Python) 0.15.0: signing, retries, idempotency, clock-skew correction, replay handling, webhook checks, identification headers. Where Ruby has a better idiom (keyword arguments, exceptions, blocks), the surface is Ruby's and the behaviour stays the others'.
- Safe in every common Ruby process model: Puma threads sharing one client, Puma clustered with `preload_app!`, Unicorn, Sidekiq, Resque, Falcon fibers, AWS Lambda.
- Runs on MRI 3.2–4.0, JRuby 10 and TruffleRuby, on Linux (glibc and musl), macOS and Windows, with no native extension.
- A response contract an agent can read from the installed gem (`AGENTS.md`, bundled `openapi.json`), kept honest by a drift test.

**Non-goals (v0.1)**
- No code generation from `openapi.json`.
- No Railtie and no Rails-specific code (D5). One mountable Rack app plus a framework-agnostic `verify!` cover Rails, Sinatra, Hanami and plain Rack.
- No RBS or Sorbet signatures. Doc comments (YARD syntax) and `AGENTS.md` carry the types.
- No logging or instrumentation hooks, no CLI, no MCP tooling.
- No browser-only request fields (the ones the widget sends and the spec hides with `@ignoreParam`).

**Anti-goals**
- Any runtime dependency in the gemspec.
- A signature that differs from the bytes sent, through any adapter.
- A webhook check that can be switched off by a `nil`, zero, negative, NaN or infinite tolerance.
- The secret key appearing in any exception message, `inspect`, `to_s`, `pp` or log line.
- A connection opened in one process serving a request, or delivering a response, in another.

---

## 1. Decisions

### 1.1 Approved by the owner (2026-12-06)

| # | Decision |
|---|---|
| D1 | Gem `proofage` (free on rubygems.org: the API answered 404 on 2026-12-06), module `ProofAge`, `require "proofage"`. |
| D2 | `required_ruby_version >= 3.2`. Support rule (§10.1): a version stays supported 12 months after upstream end of life; the floor rises only in a minor release announced one release ahead; the README keeps a dated table. |
| D3 | Zero runtime dependencies: `net/http`, `openssl`, `json`, `securerandom`, `uri`, `time` from the standard library. HTTP goes through an injectable adapter; a Faraday adapter ships but is loaded only on request (`require "proofage/adapters/faraday"`) and never declared as a dependency. |
| D4 | The default adapter keeps a small keep-alive pool: a connection is checked out for one request at a time and returned only after a clean, fully read response. A forked child throws the inherited pool away without closing the parent's sockets (§5.6). |
| D5 | No Railtie. `ProofAge.configure` plus a README initializer, and a mountable Rack app for webhooks. |
| D6 | Hand-written response classes plus a contract test against the bundled `openapi.json` and `AGENTS.md`, as in the Python and Go SDKs. |

### 1.2 Calls made in this spec (owner to check while reading)

| # | Call | Why |
|---|---|---|
| C1 | `PROOFAGE_TIMEOUT` is read in **seconds** and `PROOFAGE_RETRY_DELAY` in **milliseconds**, as in Laravel, PHP, Python and Go. The keyword arguments `timeout:` and `retry_delay:` are seconds (Numeric), the Ruby convention. | One `.env` serves every server SDK. |
| C2 | Errors are a class hierarchy under `ProofAge::Error`, named as in the Python SDK, plus `ConflictError` and `UnexpectedResponseError` (§6). | Ruby idiom is `rescue` by class. |
| C3 | The webhook canonical-JSON fallback is a port of the Go SDK's hand-written scanner: number literals and key order are kept exactly as written. | `JSON.generate(JSON.parse(body))` rewrites `1.0`, `1e5` and other numbers differently from both PHP and JavaScript; the scanner is identical to Node on every payload the API sends and is the same rule as Go. |
| C4 | A webhook `CONFIGURATION_ERROR` carries HTTP status 500, as in Python and Go (Node: 418). | 500 is what a misconfigured server should answer. |
| C5 | `download_media_to` writes a temporary file in the target's directory and renames it after a 2xx, as in Python and Go. | A failed download never leaves a partial file. |
| C6 | `Client#request` sends any signed JSON request (Go's `Do`, Node's `makeRequest`). | An integrator or agent can call a field or endpoint before the SDK models it, still signed correctly. |
| C7 | Request methods take keyword arguments named exactly as the spec's request properties; an unknown keyword is an `ArgumentError` from Ruby itself. | Typos fail at once; the contract test compares the keyword lists with the spec. |
| C8 | Redirects are never followed; a 3xx is `UnexpectedResponseError`. | `/v1` never redirects; following one would send the key and signature elsewhere. |
| C9 | Each attempt has `open_timeout = min(10, timeout)` (it bounds the TCP connect and, separately, the TLS handshake, so a slow host can take twice that) and `timeout` for each read and write. There is no whole-attempt deadline: Ruby has no safe one (`Timeout.timeout` can interrupt `ensure` blocks). DNS lookup is not bounded on Ruby 3.2 (Net::HTTP bounds it from 3.3 on). | Same practical bound as Python's httpx timeouts. The README says `timeout` bounds each socket wait. |
| C10 | A signed webhook body that is empty, not a JSON object, or does not parse is `INVALID_PAYLOAD` (400), as in Python and Go. `WebhookEvent` keeps timestamps as strings and the raw body, so a format change cannot make parsing fail. | A 400 tells the operator the body, not the key, is the problem. |
| C11 | Webhook `tolerance:` in seconds. `nil` means the environment's `PROOFAGE_WEBHOOK_TOLERANCE` (a positive integer, else ignored), then 300. An explicit value must be an Integer, a Float, or anything answering `to_f` that is not a String (an `ActiveSupport::Duration` such as `10.minutes` works), finite and above zero; anything else (`0`, negative, `NaN`, `Float::INFINITY`, `"300"`, `Complex`) raises `ArgumentError` when the receiver is built or called. There is no "no limit" value, as in Go. | The anti-goal: nothing switches the time check off. Raising instead of silently using 300 s (Go's choice) catches a Rails `10.minutes` or a typo at boot, where Ruby developers expect it. |
| C12 | `base_url` may carry a path prefix (a proxy), as in Node and Go: the prefix is on the URL, the signature covers `/{version}/…` only. A trailing `/v1` is stripped. | The proxy strips the prefix before the API sees the request. |
| C13 | Response readers for `*_at` timestamps return `Time` (parsed with `Time.iso8601`); a value that does not parse is returned as the String received, never an exception. Date-only fields (`date_of_birth`, `issue_date`, `expiry_date`) stay Strings. | Rails code expects `Time`; a format change must not break a poller or a webhook. |
| C14 | A supplied adapter is the caller's responsibility after a fork: the SDK cannot see inside it. The README says so. The Faraday adapter builds its **own** `Faraday::Connection` (no caller middleware, so no retry, redirect or raise-error middleware can break §5.5) and rebuilds it when it sees a new `Process.pid`. | Python refuses a supplied client after a fork; Ruby adapters have no common way to tell, and refusing would break adapters that open a connection per request. |
| C16 | `WebhookApp` re-raises an exception from the block (the server answers 500 and Sentry, `Rails.error` or the framework's logger sees it); `rescue_errors: true` swallows it and answers 500 itself, as Go and Node do. | Ruby apps report errors through the framework; a swallowed exception would be invisible. |
| C17 | A GET is retried on any transport error, a TLS failure included, as in Go; a non-GET only on `HTTP::ConnectError` (certainly not sent). A TLS failure is never `ConnectError`. | Go's rule; a certificate error on a GET costs a few wasted attempts, never a duplicate. |
| C18 | Responses over 32 MiB and download error bodies over 1 MiB are refused (`UnexpectedResponseError`), as in Go. | A misconfigured `base_url` pointing at a large file must not exhaust memory. |
| C15 | `Gemfile.lock` is committed and dev tools (minitest, rake, rack, standard) are pinned in it. | The Pint drift lesson from the PHP SDK (`sdk-ci-traps`): CI must resolve the same linter as the developer. |

---

## 2. Repository layout

```
proofage.gemspec            no runtime dependencies; files listed explicitly (no `git ls-files`)
Gemfile  Gemfile.lock       development only
Rakefile                    test, standard, contract, sync_spec, build
lib/proofage.rb             entry: requires the parts, ProofAge.configure / ProofAge.client
lib/proofage/version.rb     ProofAge::VERSION = "0.1.0"
lib/proofage/client.rb      Client, Config resolution, #request
lib/proofage/transport.rb   attempt loop: signing per attempt, retries, skew, replay
lib/proofage/signing.rb     canonical request (JSON and multipart), query string, HMAC (pure functions)
lib/proofage/multipart.rb   body builder: one boundary and one byte string per call
lib/proofage/http.rb        HTTP::Request, HTTP::Response, adapter error classes
lib/proofage/http/net_http_adapter.rb   default adapter with the keep-alive pool and fork guard
lib/proofage/adapters/faraday.rb        optional; not required by lib/proofage.rb
lib/proofage/errors.rb
lib/proofage/identification.rb          X-ProofAge-Sdk and User-Agent
lib/proofage/model.rb       base class for response objects
lib/proofage/types.rb       response classes and enum constants
lib/proofage/resources/{workspace,verifications,webhook_subscriptions}.rb
lib/proofage/webhook.rb     Webhook.verify!, verify_signature!, sign, header lookup
lib/proofage/webhook_app.rb ProofAge::WebhookApp (Rack)
lib/proofage/canonical_json.rb          port of the Go SDK's canonicaljson.go
openapi.json  AGENTS.md     shipped in the gem
test/                       minitest; test/fixtures/hmac-vectors.json (verbatim copy of the PHP SDK's)
test/stand-in/stand-in.mjs  the independent stand-in (§9.3)
runtimes/                   the runtime harness (§9.4)
scripts/check-release.sh
.github/workflows/ci.yml  .github/workflows/release.yml
README.md  CHANGELOG.md  LICENSE (MIT)
docs/superpowers/specs/     this spec
```

`openapi.json` and `AGENTS.md` sit at the gem root, so an agent finds them with `gem contents proofage` or next to `Gem.loaded_specs["proofage"].full_gem_path`. Nothing reads `openapi.json` at runtime; only tests do. Every `.rb` file starts with `# frozen_string_literal: true`.

---

## 3. Client surface

### 3.1 Construction

```ruby
require "proofage"

client = ProofAge::Client.new                      # keys from the environment
client = ProofAge::Client.new(api_key: "pk_...", secret_key: "sk_...")

created = client.verifications.create(external_id: "order-42")
redirect_to created.url
```

Keyword arguments, each falling back to its environment variable, then to the default:

| Keyword | Environment | Default |
|---|---|---|
| `api_key:` | `PROOFAGE_API_KEY` | required |
| `secret_key:` | `PROOFAGE_SECRET_KEY` | required |
| `base_url:` | `PROOFAGE_BASE_URL` | `https://api.proofage.net` |
| `version:` | `PROOFAGE_VERSION` | `"v1"` |
| `timeout:` (seconds) | `PROOFAGE_TIMEOUT` (seconds) | 30 |
| `retry_attempts:` | `PROOFAGE_RETRY_ATTEMPTS` | 3 (1 means no retries) |
| `retry_delay:` (seconds) | `PROOFAGE_RETRY_DELAY` (milliseconds) | 1.0; linear backoff, delay × attempt |
| `adapter:` | — | a new `ProofAge::HTTP::NetHTTPAdapter` owned by the client |
| `sdk_tokens:` | — | `[]`; wrapper tokens (§3.4) |
| `user_agent:` | — | the SDK's (§3.4) |
| `clock:` | — | `-> { Time.now }`; for tests |

- An empty string in a keyword or variable counts as unset. A missing key raises `ProofAge::ConfigurationError` naming the variable to set. So do a `base_url` that is not an absolute http(s) URL or carries a query, fragment or credentials; a bad `sdk_tokens` entry or `user_agent`; an environment number that does not parse; and `timeout <= 0` or `retry_attempts < 1`. `retry_delay: 0` is allowed (no delay).
- **Global configuration** for Rails initializers:

  ```ruby
  # config/initializers/proofage.rb
  ProofAge.configure do |c|
    c.api_key    = Rails.application.credentials.dig(:proofage, :api_key)
    c.secret_key = Rails.application.credentials.dig(:proofage, :secret_key)
  end
  ProofAge.client.verifications.create(external_id: order.id.to_s)
  ```

  `ProofAge.configure` stores the settings and drops the memoised client; `ProofAge.client` builds one lazily under a Mutex and returns the same instance to every thread. `ProofAge.reset!` exists for tests. The webhook helpers read `ProofAge.configuration` keys before the environment.
- **Thread safety.** A client is safe to share between threads and fibers. Its only mutable state is the clock offset (§5.4), guarded by a Mutex (assignments are not guaranteed atomic on JRuby and TruffleRuby), and the adapter's pool (§5.6).
- **The secret never leaks.** No object keeps the secret in an instance variable: it lives only inside a signing closure (`@signer = ->(message) { OpenSSL::HMAC.hexdigest("SHA256", secret, message) }`), so `instance_values`/`as_json` (ActiveSupport), YAML and `Marshal` (a Proc cannot be dumped: `Marshal.dump(client)` raises) never see it. The same for `ProofAge.configuration`, which stores the secret behind a closure too. `Client#inspect`, `#to_s` and `#pretty_print` show the base URL, version and the API key's first 8 characters. Tests assert the secret is absent from `inspect`, `to_s`, `pp`, `to_json` with ActiveSupport loaded, `to_yaml`, every exception message and `full_message`.

### 3.2 Resources

IDs are positional; everything else is keyword arguments named as in the spec (C7). Methods whose endpoint answers with an empty body return `nil`.

| Method | Endpoint | Returns |
|---|---|---|
| `workspace.get` | `GET /workspace` | `WorkspaceInfo` |
| `workspace.consent` | `GET /consent` | `ConsentInfo` |
| `verifications.create(**params, idempotency_key: nil)` | `POST /verifications` | `CreatedVerification` |
| `verifications.list(status: nil, external_id: nil, limit: nil, cursor: nil)` | `GET /verifications` | `VerificationList` |
| `verifications.get(id)` | `GET /verifications/{id}` | `Verification` |
| `verifications.accept_consent(id, **params)` | `POST /verifications/{id}/consent` | `AcceptConsentResult` |
| `verifications.upload_media(id, file:, type:, side: nil, document: nil, filename: nil, content_type: nil)` | `POST /verifications/{id}/media` (multipart) | `nil` |
| `verifications.submit(id)` | `POST /verifications/{id}/submit` | `nil` |
| `verifications.document(id)` | `GET /verifications/{id}/document` | `VerificationDocument` |
| `verifications.download_media(id, media_id)` / with a block | `GET /verifications/{id}/media/{media}` | binary `String` / yields chunks, returns `nil` |
| `verifications.download_media_to(id, media_id, path)` | same | `path` (C5) |
| `verifications.estimation(id)` | `GET /verifications/{id}/estimation` | `AgeEstimation` |
| `verifications.block_face(id, **params)` | `POST /verifications/{id}/blocked-face` | `nil` |
| `verifications.erase_personal_data(id, **params)` | `DELETE /verifications/{id}/personal-data` | `Verification` |
| `verifications.set_test_outcome(id, **params)` | `POST /verifications/{id}/test-outcome` | `Verification` |
| `webhook_subscriptions.create(**params, idempotency_key: nil)` | `POST /webhook-subscriptions` | `WebhookSubscription` |
| `webhook_subscriptions.list` | `GET /webhook-subscriptions` | `WebhookSubscriptionList` |
| `webhook_subscriptions.delete(id)` | `DELETE /webhook-subscriptions/{id}` | `nil` |

`**params` above stands for explicit keyword parameters, one per spec property; the builder writes them out (the contract test reads them through `Method#parameters`).

- A `nil` or empty ID, or an ID that is `.` or `..`, raises `ArgumentError` before anything is sent (Go's `isDotSegment`: a dot segment would be resolved away by a proxy and sign another path). IDs are path-escaped with RFC 3986 rules (§5.1).
- `idempotency_key:` sets the `Idempotency-Key` of a create; without it a fresh `SecureRandom.uuid` is sent. A key that is not 1–255 printable ASCII characters (0x21–0x7E) is refused before sending.
- `list(status:)` takes a String or an Array (joined with commas); `nil` values are left out of the query.
- `upload_media(file:)` takes an IO (anything with `read`: `File`, `StringIO`, `ActionDispatch::Http::UploadedFile`, `Tempfile`), a `Pathname` (read with `File.binread`), or a String of **bytes**. A plain String is never treated as a path; the README says so in bold. An IO is rewound when it can be (an `UploadedFile` already read by a validator would otherwise upload zero bytes), switched to `binmode` (a text-mode `File` on Windows corrupts bytes), and read once into memory: it has to be hashed for the signature and may be sent more than once. `type`, `side` and `document` are Strings (C7: exactly the spec's fields); the multipart normaliser accepts only Strings and `nil`. The filename in `Content-Disposition` has `"`, `\\`, CR and LF replaced by `_` and non-ASCII bytes percent-encoded (it is not signed; only the file's hash is). `filename` defaults to the File/Pathname basename, the UploadedFile's `original_filename`, else `upload.bin`; `content_type` to the UploadedFile's, else sniffed from the magic bytes (JPEG, PNG, WebP, HEIC, PDF), else `application/octet-stream`.
- `download_media` is never retried on an HTTP status (Node's rule); only the clock-skew resend applies (§5.4). It sends `Accept: application/json, */*;q=0.8` so errors come back as JSON. With a block, chunks are yielded as they arrive and nothing is buffered; if the block raises, the connection is closed, never returned to the pool.
- Doc comments (what `reason_code` means, which statuses can be erased, which errors each call raises) are ported from Node's `src/resources/*.ts`, Go's doc comments and `AGENTS.md`.

### 3.3 `Client#request` (C6)

```ruby
client.request(:post, "verifications", body: { external_id: "x" }, idempotency_key: nil) # => Hash
client.request(:get, "verifications", query: { "status" => "approved" })                 # => Hash
```

`endpoint` is relative to `/{version}/`; the caller escapes path segments. As Go's `checkEndpoint`, an endpoint containing `?`, `#`, a backslash, a control character, a space or a `.`/`..` segment raises `ArgumentError` (the query goes in `query:`). Returns the parsed JSON (`Hash` with String keys), or `nil` for an empty 2xx body. Same transport, retries and errors as the typed methods, which are built on it. JSON only.

### 3.4 Identification

Same contract as every ProofAge client (`../proofage-node-client/src/sdk-identification.ts`):

- **`X-ProofAge-Sdk`** on every attempt: `sdk_tokens` (outermost wrapper first), then `ruby/<VERSION>`. A wrapper token named `ruby` (any case) is dropped. Each token must match `\A[\x21-\x2E\x30-\x7E]+/[\x21-\x2E\x30-\x7E]+\z`; anything else raises `ConfigurationError` at construction.
- **`User-Agent`**: `ProofAge-Ruby/<VERSION> (Ruby <RUBY_VERSION>; <RUBY_ENGINE>)`, e.g. `ProofAge-Ruby/0.1.0 (Ruby 3.4.7; ruby)` or `(Ruby 3.4.2; jruby)`. Each interpolated value is reduced to `[A-Za-z0-9.+_-]` and 32 characters. A caller's `user_agent:` must be printable ASCII (0x20–0x7E), else `ConfigurationError`.
- Neither header is signed. The app adds `ruby` to its known SDK names (§11).

---

## 4. Types

- `ProofAge::Model` is the base: a class declares its fields (`field :id`, `field :created_at, :time`, `field :document, DocumentFields`, `field :data, [Verification]`); each gets a reader. `#[]` reads any key, including ones the SDK does not know yet; `#to_h` returns the hash as received (String keys, deep); `#==`, `#dig` and an `#inspect` listing the declared fields are defined. Unknown fields are kept, never an error. The contract test reads the declared field names.
- Readers of absent or `null` fields return `nil`. Timestamps per C13. Free-form objects (`external_metadata`, `metadata`, `device_info`) are returned as received: a Hash, or an Array when PHP sent an empty array.
- Field lists come from Python's `models.py`, Go's `types.go` and Node's `AGENTS.md`, checked against `openapi.json` by the contract test (§8) and confirmed against real responses in the live check (§9.6).
- **Enums are open**: modules of String constants with an `ALL` list (`ProofAge::VerificationStatus::APPROVED == "approved"`). Same for `BlockFaceReasonCode`, `ErasureReasonCode`, `TestOutcome`, `MediaType`, `DocumentSide`, `DocumentType`. A value the SDK does not know arrives as is. `reason` (decline and resubmission reasons) is a plain String.
- Request keyword values: `nil` is "not sent". `true`/`false` are sent as JSON booleans (and as `"1"`/`"0"` in multipart, §5.1).

---

## 5. Transport

### 5.1 Signing (`ProofAge::Signing`, pure functions)

- **JSON and body-less:** `{X-Timestamp}.` + METHOD + `/{version}/{path}` + (`?` + query when there is one) + raw body. Hex HMAC-SHA256 with the secret (`OpenSSL::HMAC.hexdigest("SHA256", ...)`).
- **Body bytes.** The params Hash, `nil` values removed at the top level, is encoded once per call with `JSON.generate` (no HTML or `/` escaping, UTF-8 kept raw: Ruby's defaults). If it is empty, no body is sent and the empty string is signed, as Node's `serializeJsonBody`. The exact String that is signed is the String that is sent, with `Content-Type: application/json` when there is a body; `Accept: application/json` on every normal request. Before generating, the params are deep-walked: Hash keys become Strings; a BINARY-tagged String holding valid UTF-8 (Rack values are BINARY) is re-tagged as UTF-8; a String that is not valid UTF-8, a NaN or an infinite Float raises `ArgumentError`; any `JSON::GeneratorError` becomes `ArgumentError`. `JSON.generate` is called directly, never `to_json` (ActiveSupport's `to_json` escapes `<`, `>` and `&` and would still sign correctly, but differ from the other SDKs).
- **Query string.** Symfony's normalised form: keys sorted (byte order; PHP's `ksort` orders numeric keys numerically and rewrites `.`, space and `[` in keys, so `Client#request` refuses a key that is all digits or contains `.`, space, `[` or `]` with `ArgumentError`; amended after review), keys and values encoded as PHP's `rawurlencode` (only `A-Z a-z 0-9 - _ . ~` bare, space `%20`), empty and `nil` values dropped. The SDK's own encoder (`str.b.gsub(/[^A-Za-z0-9\-_.~]/n) { format("%%%02X", _1.ord) }`), never `URI.encode_www_form` (space `+`) or `ERB::Util` (not loaded by default). The same string goes on the URL and into the signature.
- **Path segments** (IDs) use the same encoder.
- **Multipart:** `{X-Timestamp}.` + METHOD + path + `\n` + fields + `\n` + the file SHA-256s, hex, sorted, comma-joined. Fields are PHP's `http_build_query(ksort_recursive($fields), '', '&', PHP_QUERY_RFC3986)`: nested Hashes and Arrays as `key%5Bsub%5D=value`, as Go's `signature/request.go` does, because the golden vectors exercise nesting and several files even though `upload_media` sends one file and flat fields.
- **Field normalisation.** `upload_media` sends only String fields; `nil` ones are dropped. The canonical builder (`Signing.canonical_multipart`) still handles nested Hashes and Arrays and Integers, because the golden vectors do; it is a pure function the upload path calls with flat Strings.
- **Hash once, build once.** The multipart body is built once per call into one binary String with a boundary from `SecureRandom.hex(16)`, and the file's SHA-256 is computed once. Each attempt re-signs with a new timestamp and sends the same String.
- **Body-less POST.** `submit` has no body: the request is built as `Net::HTTPGenericRequest.new(verb, request_has_body = !body.nil?, response_has_body = true, target)` with `Content-Length: 0` set explicitly, so Net::HTTP neither injects a form `Content-Type` nor warns (it does both when a POST is built with a body flag and no body). A DELETE with a body (`erase_personal_data`) is built with the body flag on.
- **Exact bytes on the wire.** The adapter receives the full URL String (`base_url` prefix + `/{version}/{path}` + `?query`) and must send that request target byte for byte (§5.6). The stand-in rebuilds the canonical string from the raw request target, so any re-encoding fails a test.

### 5.2 Retries

Node's `sendWithRetry` rules, unchanged (identical to Go spec §5.2):

| Request | Retried on | Never retried on |
|---|---|---|
| `GET` | 408, 429, 5xx, timeouts, transport errors | other 4xx |
| A request with an `Idempotency-Key` (the two creates) | as `GET`, plus `409 IDEMPOTENCY_KEY_IN_PROGRESS` honouring `Retry-After`; the same key on every attempt | other 4xx |
| Any other `POST` / `DELETE` | 429; transport errors raised **before** the request was sent | 5xx, timeouts, a dropped connection |
| Download | nothing (skew resend only) | every status |

- **"Never sent"** is decided by the adapter, which raises `ProofAge::HTTP::ConnectError` only when the request certainly did not leave: DNS failure (`SocketError`, which `Socket::ResolutionError` subclasses on 3.3+; never name the subclass, 3.2 lacks it), `Errno::ECONNREFUSED`, `EHOSTUNREACH`, `ENETUNREACH`, `EADDRNOTAVAIL`, and a `Net::OpenTimeout` raised during the TCP connect. A TLS handshake failure is never `ConnectError` (C17). JRuby and TruffleRuby map socket errors to the same `Errno` classes in most cases; the harness checks refused, DNS failure and a black-holed address on both (§9.4) and the adapter adds whatever they raise instead. Everything else after the connection opened (`Net::ReadTimeout`, `Net::WriteTimeout`, `EOFError`, `Errno::ECONNRESET`, `EPIPE`) may have reached the server.
- **Net::HTTP's own retry is off** (`max_retries = 0`). By default Net::HTTP silently resends an idempotent-looking request (including `DELETE`) once on a dropped keep-alive connection, with the same signature; the SDK owns every resend.
- **429:** waits for `Retry-After` (delta-seconds or an HTTP date, `Time.httpdate`) when it is at most 60 s; a longer one raises at once. Without `Retry-After`, only `RATE_LIMIT` (or a body with no code) is retried; `REAUTH_RATE_LIMITED` raises at once.
- **Backoff** without `Retry-After`: `retry_delay × attempt`. Sleeps go through an internal hook so tests do not sleep.

### 5.3 Timeouts

Per C9: `open_timeout = min(10, timeout)`, `read_timeout = write_timeout = timeout`. `ssl_timeout` is not set: it is the TLS session lifetime, not a handshake timeout. (`write_timeout` may not take effect on Windows; the README notes it.) A timeout is a `ProofAge::TimeoutError` (a `TransportError`), retried only where the table allows. For a download, `read_timeout` bounds each wait for a chunk.

### 5.4 Timestamps, clock skew and replays

- **`X-Timestamp`** on every attempt: Unix seconds from `clock` plus the learned offset. Each attempt signs anew.
- **Clock skew.** On `401 TIMESTAMP_OUT_OF_RANGE` with a parseable `Date` header, the client stores `server_time − local_time` and resends once; a second refusal is raised. Downloads too. Only Unix seconds are used.
- **Replays.** A non-GET answered `401 REPLAYED_REQUEST` is re-signed in the next whole second and sent once more; that resend does not count against `retry_attempts`. Every re-attempt of a non-GET first waits until the clock is in a new second (Node's `untilNewSecond`, its 50 ms margin and its frozen-clock guard).

### 5.5 Adapter contract

```ruby
# request: ProofAge::HTTP::Request — verb ("GET"…), url (String, sent byte for byte), headers (Hash),
#          body (binary String or nil), open_timeout, read_timeout, write_timeout
# returns: ProofAge::HTTP::Response — status (Integer), headers (Hash, lower-case keys), body (String)
# with a block: yields body chunks for a 2xx and returns a Response whose body is nil
adapter.call(request) { |chunk| ... }
```

An adapter must not follow redirects, must not retry, must not re-encode the URL, and must raise `ProofAge::HTTP::ConnectError` (certainly not sent), `ProofAge::HTTP::TimeoutError` or `ProofAge::HTTP::Error` (anything else, with the original as `cause`). The transport maps them to the public errors (§6). An adapter object may respond to `close`; `Client#close` calls it for an owned adapter.

**`ProofAge::Adapters::Faraday`** (`require "proofage/adapters/faraday"`, Faraday 2.x; the file raises a clear `LoadError` message when Faraday is absent):

- It builds its own `Faraday::Connection` with no middleware but the adapter (C14): `ProofAge::Adapters::Faraday.new(adapter: :net_http_persistent, adapter_options: {...}, proxy: nil, ssl: {})`. No caller middleware, so nothing can retry, follow a redirect or raise on a status behind the SDK's back.
- **Query pass-through.** Faraday splits a URL's query, parses it and re-encodes it (sorted, space as `+`). Each request is made with the path and the already-normalised query set so that Faraday does not touch them: a pass-through `params_encoder` (an object whose `encode` returns the pre-built query String and whose `decode` keeps it as a single opaque entry), set per request in `req.options.params_encoder`. The e2e and `faraday` scenarios send a query value holding a space, `+`, `/` and non-ASCII to prove the bytes on the wire.
- **Errors.** "Never sent" is decided from `error.wrapped_exception` (the underlying `Errno`/`SocketError`/`Net::OpenTimeout`), never from the Faraday class: `Faraday::ConnectionFailed` also wraps `ECONNRESET`, `EPIPE` and `EOFError`. `Faraday::TimeoutError` maps to `HTTP::TimeoutError`.
- **No hidden resend.** With `:net_http_persistent` it sets the connection's `max_retries = 0` (its default resends an idempotent-looking request, `DELETE` included, once). With `:net_http` it sets `max_retries = 0` through the adapter's configuration block. Other Faraday adapters are allowed; the README says they must not retry.
- **Fork.** It records `Process.pid` and builds a new connection, without closing the old one, when the pid changes.
- **Streaming** uses `req.options.on_data`; the adapters that do not support it fall back to a buffered body, documented.

### 5.6 The default adapter and the fork guard

`ProofAge::HTTP::NetHTTPAdapter`:

- **Pool.** Keyed by origin and proxy (scheme, host, port, proxy URI), up to 8 idle started `Net::HTTP` objects in an Array guarded by a Mutex. There is no cap on connections checked out at once (a Falcon reactor may open many); the README says so. A connection is never shared by two threads or fibers. `max_retries = 0` on every connection.
- **Check-in decided in `ensure`.** `call` checks a connection out (or starts a new one) and sets `success = true` only after the response body was read completely. In `ensure`, a connection is checked in only when `success` is true; otherwise it is closed and dropped. This covers what a `rescue` would miss: `break` or `throw` out of a download block, `Thread#kill`/`Thread#raise`, `Timeout::ExitException` (rack-timeout, a Sidekiq shutdown) and `Async::Stop`; Net::HTTP's own cleanup rescues only `StandardError`. Tests cover `break`, `throw`, `Thread#raise` and `Timeout.timeout` around a call, each followed by a request that must get its own answer.
- **Idle connections.** Net::HTTP's `keep_alive_timeout` (2 s) makes it reconnect by itself before sending on an idle connection. On checkout the pool also closes and drops idle entries older than `keep_alive_timeout`, so dead descriptors do not linger.
- **Proxy.** `Net::HTTP.new(host, port)` alone does **not** honour `https_proxy` (its `proxy_uri` builds an `http` URI whatever `use_ssl` says). The adapter resolves the proxy itself with `URI(url).find_proxy` (which reads `https_proxy`/`http_proxy`/`no_proxy`) and passes host, port, user and password explicitly. `SSL_CERT_FILE` and `SSL_CERT_DIR` work as usual.
- **Request target.** The adapter sends `Net::HTTPGenericRequest` with the path-and-query String taken from the URL as given (never `URI#request_uri` rebuilt from parsed parts, never `URI.encode_www_form`).
- **Fork guard.** The pool remembers `Process.pid`. On every checkout and checkin, if `Process.pid` differs, the pool replaces its idle list with a new empty one and records the new pid, **without** calling `finish` on the inherited objects: `finish` on an `OpenSSL::SSL::SSLSocket` sends a TLS `close_notify` on the socket the parent still uses. The inherited objects are just dropped; when the child garbage-collects them it closes only its own copy of the file descriptor. A connection that a parent thread had checked out at the moment of the fork is not in the idle list, so the child never sees it. A checkin in a process other than the one that checked the connection out drops it the same way, without `finish`.
- **`close` respects the pid too.** `Client#close` / `adapter.close` in a process other than the pool's drops the idle list without `finish`, like a checkout does.
- Forking while a download block is running in another thread is unsupported (the README says so); the child simply never sees that connection.
- **What the harness proves** (§9.4): after a parent warmed the pool over TLS, children forked by Puma `preload_app!`, Unicorn, Resque and a raw `Process.fork` make their own requests and each gets its own answer; after the children exit and GC, the parent's next request on its pooled connection succeeds; no response ever reaches the wrong process.
- JRuby has no `fork`; the guard is a cheap pid comparison there.

---

## 6. Errors

```
ProofAge::Error < StandardError
├── ProofAge::ConfigurationError          bad setting or argument, caught before sending
├── ProofAge::TransportError              no usable answer (cause: the adapter's error)
│   └── ProofAge::TimeoutError
├── ProofAge::APIError                    an error status; status, code, message, error_data,
│   │                                     validation_errors, retry_after, http_method, path, response_body
│   ├── AuthenticationError (401)  PaymentRequiredError (402)  PermissionDeniedError (403)
│   ├── NotFoundError (404)  ConflictError (409)  ValidationError (422)  RateLimitError (429)
│   ├── ServerError (5xx)
│   └── UnexpectedResponseError           a 2xx that is not JSON or is empty where an object is promised, or a 3xx
└── ProofAge::WebhookVerificationError    code, http_status
```

- The body is parsed in the four shapes the API sends, as Node's `parseErrorBody`: `{"error": {...}}`, flat `{"code", "message", ...}`, Laravel's `{"message", "errors"}` and `{"message"}`. Any other status is a plain `APIError`.
- `code` is how callers branch on a reason (`FACE_NOT_FOUND`, `TEST_WORKSPACE_ONLY`). `message` includes the method, path, status and code; never a header value.
- A non-empty 2xx that is not JSON raises `UnexpectedResponseError` whose message says `base_url` most likely points at a website rather than the API.
- `ArgumentError` (not `ConfigurationError`) for a bad argument to a method call (empty ID, both or neither of two exclusive options), the Ruby convention.

---

## 7. Webhooks

### 7.1 Core: `ProofAge::Webhook.verify_signature!`

```ruby
ProofAge::Webhook.verify_signature!(raw_body:, signature:, timestamp:, auth_client:,
                                    api_key: nil, secret_key: nil, tolerance: nil, now: nil) # => true or raises
ProofAge::Webhook.sign(raw_body, secret_key:, timestamp:)                                   # => hex, for tests and mocks
```

Keys fall back to `ProofAge.configuration`, then `PROOFAGE_API_KEY` / `PROOFAGE_SECRET_KEY`; the tolerance to `PROOFAGE_WEBHOOK_TOLERANCE` (a positive integer, else ignored), then 300 (C11). All three header values are taken as bytes (`.b`) before any check, so an invalid UTF-8 header can never raise inside a regex (that would be a 500, not a 401). Checks, in Node's order with Go's repeated-header rule first (Node also answers 418 for a configuration error and accepts an infinite tolerance; both differ here, C4 and C11), each raising `WebhookVerificationError(code, message, http_status)`:

1. a signature that is an Array, or a String containing `,` (a repeated header as Rack joins it) → `INVALID_SIGNATURE`; the same rule for a repeated timestamp or auth client;
2. empty signature → `MISSING_SIGNATURE`;
3. empty timestamp → `MISSING_TIMESTAMP`;
4. empty auth client → `MISSING_AUTH_CLIENT`;
5. empty API key or secret → `CONFIGURATION_ERROR` (500, C4), only after the presence checks;
6. auth client ≠ API key (constant-time) → `INVALID_AUTH_CLIENT`;
7. a timestamp that is not 1–12 ASCII digits (`\A\d{1,12}\z`, as the server's own check) → `MISSING_TIMESTAMP`;
8. `|now − ts| > tolerance` → `TIMESTAMP_TOO_OLD`;
9. constant-time compare against `HMAC(secret, timestamp_header + "." + raw_body)` over the header string as received, then against the canonical form (§7.3) when it differs from the raw body; else `INVALID_SIGNATURE`.

All are 401 except `CONFIGURATION_ERROR`. The body is treated as bytes (`raw_body.b`); an empty body is signed as the empty string (the `empty payload` vector). **Constant-time compare:** `OpenSSL.secure_compare` (hashes both sides, so no length branch) when it exists (openssl gem ≥ 2.2), else a pure-Ruby XOR loop over the bytes of equal-length inputs; never `==`. The fallback is tested directly, and the JRuby target reports which path ran (jruby-openssl's support is unverified). `Rack::Utils.secure_compare` is not used, because the core must not need Rack.

### 7.2 Request helpers and the Rack app

```ruby
event = ProofAge::Webhook.verify!(raw_body, headers, **opts)   # => ProofAge::WebhookEvent
event = ProofAge::Webhook.verify_request!(request, **opts)     # Rack::Request / ActionDispatch::Request
ProofAge::Webhook.parse(raw_body)                              # => WebhookEvent, no verification

mount ProofAge::WebhookApp.new { |event| ProcessProofAgeEvent.perform_later(event.to_h) } => "/webhooks/proofage"
```

- **Header lookup** accepts a Rack env Hash (`HTTP_X_HMAC_SIGNATURE`), a Hash of header names in any case, or any object answering `[]` with header names (`ActionDispatch::Http::Headers`).
- **Body size and reading.** A body over `max_body_bytes` (default 1 MiB) is `PAYLOAD_TOO_LARGE` (413), as in Go, before any hashing: `CONTENT_LENGTH` is checked first, then the input is read with `read(max + 1)`. `rack.input` may be `nil` under Rack 3.1 (empty body) and may not be rewindable: it is rewound before reading (an upstream middleware may already have read it) and after, whenever it answers `rewind`. (Amended after review.) `verify!` takes a raw body the caller already has (Rails' `request.raw_post`, which reads everything: the README says so and recommends the mounted app for a hard cap).
- After a valid signature the body is parsed into `WebhookEvent`; a signed body that is empty, not a JSON object, or does not parse raises `INVALID_PAYLOAD` (400, C10).
- **De-duplication.** `event.delivery_id` comes from the `X-ProofAge-Webhook-Delivery-Id` header, `event.raw_body` keeps the bytes, `event.signature` the verified signature. The signature has no replay protection inside the window, and the delivery-id header is **not** signed (an attacker replaying a captured delivery can change it), so README and `AGENTS.md` say, as the Go SDK does: de-duplicate on `event.delivery_id`, which stays the same on every automatic retry; it is not covered by the signature, so also apply status changes idempotently. (Amended after review: de-duplicating on the signature fails, because ProofAge signs every retry with a new timestamp.)
- **`WebhookApp`** (`ProofAge::WebhookApp.new(api_key: nil, secret_key: nil, tolerance: nil, max_body_bytes: 1 MiB, rescue_errors: false) { |event, env| ... }`) is a Rack app: the error's `http_status` on a failed check (401, 400 `INVALID_PAYLOAD`, 413, 500 configuration), 200 after the block returns, with an empty body, `content-type: text/plain` and lower-case header names (valid on Rack 2 and 3; both run under `Rack::Lint` in the tests). An exception from the block is re-raised (C16); with `rescue_errors: true` it is answered 500 and written to `env["rack.errors"]` as class and message only. It does not check the method, as Node and Go do not. It needs no CSRF exemption when mounted (it is not a controller); the README shows the controller variant with `skip_forgery_protection`.
- `WebhookEvent` follows Node's `AGENTS.md` "Outbound webhook", including `event`, `changed_fields` and the optional `document`, `fingerprint_signals`, `manual_moderation` and `reauth` blocks; timestamps stay Strings here (C10).
- README recipes: Rails (mounted app and controller), Sinatra, Hanami, plain Rack. Each is run by the harness (§9.4).

### 7.3 Canonical-JSON fallback

Run only for bodies up to 128 KiB (amended after review: the fallback runs on unauthenticated input before the signature is known good, so a 1 MiB body would cost a Puma worker most of a second). A line-by-line port of the Go SDK's `signature/canonicaljson.go` (C3): whitespace outside strings removed; key order and duplicates kept as written; strings decoded and re-encoded (`"` and `\` escaped, `\b \f \n \r \t` as such, other controls `\u00xx` lower-case, everything else including `/`, non-ASCII and U+2028 as raw UTF-8, a lone surrogate escape kept escaped); numbers, `true`, `false`, `null` copied as written; invalid JSON, invalid UTF-8 or nesting beyond 64 levels means "no canonical form". Iterative, so a deep body cannot exhaust the stack. The `expected_canonical` vector and a unit test per rule pin it.

---

## 8. Contract with the API

`test/contract_test.rb` reads `openapi.json`, `AGENTS.md` and an operation table mapping each SDK method to its verb, path, response class and request keywords, and asserts, as Python's `test_api_contract.py` and Go's `contract_test.go`:

1. every table entry exists in the spec and every spec operation has an entry (17);
2. the keyword parameters of each method (`Method#parameters`, minus `idempotency_key`) equal the spec's request properties (multipart: plus `file`, `filename`, `content_type` mapped to the `file` part);
3. `list`'s keywords equal the spec's query parameters;
4. each response class's declared fields equal the spec's top-level properties for every operation the spec describes, with a tripwire on that set (Python's 12);
5. among the operations whose 2xx the spec declares without JSON content, the methods returning `nil` are exactly upload, submit and block-face (as Go's check 5). Subscription delete also returns `nil` but is outside this check: the spec declares its `204` with `application/json`; the download returns bytes;
6. `AGENTS.md` has a heading per endpoint;
7. enum constants match the spec's enums (as Go's check 7);
8. `idempotency_key:` exists on exactly the two creates, which are exactly the operations with an `Idempotency-Key` header.

`rake sync_spec` downloads `https://docs.proofage.net/openapi.json`, or copies `PROOFAGE_OPENAPI_SRC` (a URL or a path), into `openapi.json`.

---

## 9. Testing

Minitest only; no WebMock, VCR or RSpec. Tests decode base64 with `unpack1("m")` (the `base64` gem is no longer default from Ruby 3.4). Warnings are errors in the suite (`Warning[:deprecated] = true` and a `Warning.warn` override that raises), and CI runs with `RUBYOPT=--enable-frozen-string-literal`.

### 9.1 Golden vectors first
`test/fixtures/hmac-vectors.json` is a verbatim copy of `../proofage-php-sdk/resources/hmac-vectors.json` (`json`, `multipart`, `timestamped`, `webhook`). The signing tests run every vector and are written before any client code; a test fails if the copy's `version` differs from the expected one.

### 9.2 Unit tests (with a fake adapter)
The Go spec's §9.2 list, translated: query and path encoding, multipart normalisation, empty-hash body; the retry table row by row per verb with attempt counts; `Retry-After` forms and limits; `REAUTH_RATE_LIMITED`; `409 IDEMPOTENCY_KEY_IN_PROGRESS`; the same `Idempotency-Key` and a fresh timestamp and signature per attempt; clock skew learned once and reused, on downloads too; replay resend in a new second, not counted, frozen-clock guard; the four error shapes and each class; `UnexpectedResponseError` for HTML 200 and for a 3xx; identification headers and validation; the secret absent from `inspect`/`to_s`/`pp`/messages; every webhook check in order, repeated headers (Array and comma-joined), each bad tolerance (`nil`, 0, −1, NaN, Infinity, "300") still refusing a timestamp 301 s old, `INVALID_PAYLOAD`, `max_body_bytes`, the Rack app's statuses; each canonical-JSON rule; `download_media_to` leaves no file on failure; a block raising mid-download closes the connection; 50 threads sharing one client while the offset is learned; the pool's `ensure` rule under `break`, `throw`, `Thread#raise` and `Timeout.timeout`; a body-less POST sends `Content-Length: 0` and no `Content-Type`, with no warning; BINARY and invalid-UTF-8 params; dot-segment IDs and bad `Client#request` endpoints; the 32 MiB / 1 MiB caps; an invalid UTF-8 webhook header answered 401; a `tolerance: 10.minutes`-style object accepted and each bad explicit tolerance raising; the secret absent from `to_json` (ActiveSupport loaded in that test only), YAML and `Marshal`.

### 9.3 End-to-end against an independent stand-in
`test/stand-in/stand-in.mjs` starts from `../proofage-node-client/runtimes/stand-in.mjs` (a second implementation of the canonical request, on `node:crypto`, in another language) and is extended to answer all 17 operations with fixture bodies, to strip a path prefix as a proxy would (C12), and to inject status sequences (500 then 200, `REPLAYED_REQUEST`, `TIMESTAMP_OUT_OF_RANGE` with a `Date` 10 minutes ahead, 429 with `Retry-After`). It rebuilds the canonical string from the raw request target and body. The suite starts it as a child process with `node` (present on every GitHub runner); `test/e2e_test.rb` calls every SDK method through the **default adapter** and through the Faraday adapter, and asserts the stand-in accepted each. A control request with a tampered body must get 401, so a stand-in that accepts everything is caught. The Node SDK's copy stays the reference; the header of our copy names the commit it came from.

### 9.4 Runtime harness (`runtimes/run.sh`)
Builds the gem once (`gem build`), then for each target installs **only the built `.gem`** into an empty `GEM_HOME` (`gem install --local --no-document`; the install must compile nothing) and runs `runtimes/scenario.rb` against the stand-in. The scenario: vectors, create, list with a query, get, workspace, multipart upload and a byte-exact download, `download_media_to`, keys from ENV, one wrong-secret request that must be refused, webhook verify / tamper / age, the Rack app. It prints one JSON line; the script reads the stand-in's log at the end: the only refusals allowed are the deliberate wrong-secret requests, and every request must carry `ProofAge-Ruby/…` and `ruby/…`.

| Target | What runs |
|---|---|
| `host` | test suite and scenario on this machine (macOS) |
| `mri3.2` … `mri4.0` | `ruby:X` images, Linux arm64: suite (from source) and scenario (from the `.gem`) |
| `amd64` | the scenario on Linux amd64 (emulated) |
| `alpine` | `ruby:3.4-alpine` (musl) |
| `jruby` | `jruby:10` (Java 21): suite and scenario; JRuby's openssl is a Java reimplementation |
| `truffleruby` | the newest TruffleRuby image: suite and scenario |
| `lambda` | `public.ecr.aws/lambda/ruby:3.3` and `:3.4`, the gem vendored into the task directory, mounted read-only; only `/tmp` writable |
| `proxy` | the scenario with `https_proxy`/`http_proxy` set; a small counting proxy confirms traffic passed through it |
| `tls` | a TLS front (Node `tls.createServer` piping to the stand-in, self-signed CA via `SSL_CERT_FILE`) for the fork targets below |
| `forks` | over TLS: Puma clustered with `preload_app!` (2 workers × 5 threads), Puma with `fork_worker` (workers forked from a warm worker that has live request threads), Unicorn (2 workers), Resque (forks per job, Redis in Docker), Sidekiq (threads, Redis), a raw `Process.fork` loop. Each parent warms the pool first; each child request checks it got the answer to its own request (the stand-in echoes a per-request marker); the parent's pooled connection still works after the children exit and `GC.start` |
| `threads` | 50 threads × 20 requests on one client, on MRI, JRuby and TruffleRuby |
| `errors` | "never sent" classification on MRI, JRuby and TruffleRuby: connection refused, a DNS name that does not resolve, a black-holed address (open timeout); a POST must be retried in the first three and the stand-in must see each request at most once |
| `fibers` | Falcon (or `async` with the fiber scheduler) sharing one client |
| `frameworks` | the README's webhook recipes: Rails 7.1, 7.2, 8.0, 8.1 (mounted app and controller), Sinatra 3 (Rack 2) and 4 (Rack 3), Hanami 2.2, plain `rackup` on Rack 2 and 3 |
| `faraday` | the scenario through `ProofAge::Adapters::Faraday` (Faraday 2.x, `net_http` and `net_http_persistent` adapters), including a query value with a space, `+`, `/` and non-ASCII |

Each prints PASS or FAIL. Windows (MRI 3.2 and 4.0) and macOS run in CI (§10). Dependencies the harness needs (rails, puma, unicorn, resque, sidekiq, faraday) live only in per-target Gemfiles under `runtimes/`, never in the SDK's gemspec or Gemfile.

### 9.5 Packaging checks
`gem build` warns about nothing; the `.gem` contains `lib/`, `openapi.json`, `AGENTS.md`, `README.md`, `CHANGELOG.md`, `LICENSE` and nothing else (no tests, no `runtimes/`, no `.env`); `spec.extensions` is empty; runtime dependencies are empty; `required_ruby_version` is `>= 3.2`; metadata has `rubygems_mfa_required`, `source_code_uri`, `changelog_uri`, `documentation_uri`. A test asserts each.

### 9.6 Live check (before any release, with the owner)
Against the owner's TEST workspace "WordPress plugin test" (`01a1d618-6d13-735c-9458-f07e587b76fc`, tenant IT Brains), with keys in a gitignored mode-600 `.env`: `workspace.get`, `consent`, create → get → list with filters → `set_test_outcome(approved)` → get, subscription create, list and delete, an upload of a test image (expect `422 FACE_NOT_FOUND`: the multipart signature was accepted), and one real webhook delivery: `rackup` serving `ProofAge::WebhookApp` behind a `cloudflared tunnel --url` quick tunnel, subscribed, outcome set, delivery verified and answered 200, subscription deleted. `rake live`, never part of CI. The keys are removed afterwards.

---

## 10. Tooling, CI and release

`.github/workflows/ci.yml` on push and pull request (the repository is public, so minutes are free):

- **test**: `ruby/setup-ruby` matrix MRI 3.2, 3.3, 3.4, 4.0 on `ubuntu-latest`; JRuby 10 and TruffleRuby on `ubuntu-latest`; MRI 3.2 and 4.0 on `windows-latest` and `macos-latest`. `bundle exec rake test` with `RUBYOPT=--enable-frozen-string-literal`; Node from the runner image runs the stand-in.
- **lint**: `standard` (pinned through `Gemfile.lock`, in a `:lint` Gemfile group that the JRuby and TruffleRuby jobs skip with `BUNDLE_WITHOUT=lint`), the packaging checks (§9.5), `gem build`.
- **Lockfile.** `Gemfile.lock` carries the platforms of every CI leg (`bundle lock --add-platform x86_64-linux aarch64-linux arm64-darwin x64-mingw-ucrt java`). The Rakefile requires `bundler/gem_tasks` (`rubygems/release-gem` runs `rake release`, which refuses a dirty tree, so the release job must not change the lock).
- **runtimes**: on `ubuntu-latest`, the Docker targets of `runtimes/run.sh` that need no emulation (Alpine, Lambda, forks, frameworks, faraday); the rest run locally before a release.

### 10.1 Supported Ruby versions

| Ruby | Released | Upstream end of life | Supported by this SDK until |
|---|---|---|---|
| 3.2 | 2022-12-25 | 2026-03-31 | 2027-03-31 |
| 3.3 | 2023-12-25 | expected 2027-03 | 12 months later |
| 3.4 | 2024-12-25 | expected 2028-03 | 12 months later |
| 4.0 | 2025-12-25 | expected 2029-03 | 12 months later |
| JRuby 10.0 (Ruby 3.4 compatible) | 2025-04 | while JRuby supports it | same rule |
| TruffleRuby (newest) | | | tested, best effort |

0.1.0's CHANGELOG already announces that the first release after 2027-03-31 raises the floor to 3.3. JRuby 9.4 implements Ruby 3.1 and is below the floor.

### 10.2 Release (needs the owner)
- `ProofAge::VERSION` equals the tag and the newest `CHANGELOG.md` heading (a test checks it). `scripts/check-release.sh vX.Y.Z` refuses a tag that differs from `VERSION` or a version rubygems.org already has (`https://rubygems.org/api/v1/versions/proofage.json`).
- `.github/workflows/release.yml` runs on a `v*` tag push, in a GitHub environment `release`, with `permissions: id-token: write, contents: write`, and uses `rubygems/release-gem@v1` (trusted publishing: no API key stored anywhere).
- The owner, once: on rubygems.org (account with MFA) add a **pending trusted publisher** for gem `proofage`: repository `ProofAge/ruby-sdk`, workflow `release.yml`, environment `release`. Then create the public repository, push, wait for green CI, date the CHANGELOG, run `check-release.sh`, tag `v0.1.0` and push the tag. Each step needs the owner's explicit yes.

---

## 11. Changes outside this repo (each needs the owner's approval; prepared as patches)

1. `proofageapp/app/Support/Verification/CreationSdk.php`: add `ruby` to `KNOWN`, with its test; `SdkSuggestionFinder::SERVER_SDKS` and the console's server-SDK snippet if they list languages (the Go patch touches the same lines: the Ruby patch is prepared on top of it).
2. `proofageapp/.ai/guidelines/api-changes.md` (compiled into `CLAUDE.md` by `boost:update`): add `ProofAge/ruby-sdk` / `proofage` (RubyGems) to the table, with its sync command (`bundle exec rake sync_spec`) and drift files (`test/contract_test.rb`, `lib/proofage/types.rb`, `AGENTS.md`), and the release rule (tag publishes through trusted publishing).
3. `ProofAge/docs`: `integration/server-sdks/ruby.mdx`, a Ruby row in `integration/sdks.mdx`, navigation in `docs.json`, a changelog entry.
4. The tenant MCP's instructions and integration guide (`ManagesTenantWorkspaces::serverSdkGuide`), which list the SDK per language; then `ProofAge/mcp` sync and listings, per the api-changes rule step 6.

---

## 12. Left to the builder

- Exact readers of every response class, from Python's `models.py`, Go's `types.go` and Node's `AGENTS.md`, confirmed in the live check.
- Doc-comment wording, ported from Node and Go.
- Internal structure of the transport, as long as §5 holds and the tests in §9 pass.
- Which TruffleRuby image, and whether the Falcon target uses Falcon or bare `async`.
