# ProofAge Ruby SDK — identity and age verification for Ruby

Implements ProofAge SDK standard v2 (https://github.com/ProofAge/sdk-standard/tree/v2).

**Platform:** https://proofage.net | **Docs:** https://docs.proofage.net | **Gem:** https://rubygems.org/gems/proofage

A Ruby client for the [ProofAge](https://proofage.net) API with **HMAC request signing**, **webhook signature
verification** (a mountable Rack app and framework-agnostic helpers), retries that never duplicate work, and
clock-skew and replay handling. It uses the standard library only: the gemspec has **no runtime dependency** and
no native extension.

```ruby
# Gemfile
gem "proofage"
```

## Quick start

Set your keys (from the ProofAge console):

```bash
PROOFAGE_API_KEY=pk_live_...
PROOFAGE_SECRET_KEY=sk_live_...
```

```ruby
require "proofage"

client = ProofAge::Client.new # keys from the environment

created = client.verifications.create(external_id: "order-42")
redirect_to created.url # send the person to this hosted page
```

Or pass the keys explicitly: `ProofAge::Client.new(api_key: "pk_live_...", secret_key: "sk_live_...")`.

A client is safe to share between threads and fibers. Create one and share it.

Resources: `client.workspace` (`get`, `consent`), `client.verifications` (`create`, `list`, `get`, `accept_consent`,
`upload_media`, `submit`, `document`, `download_media`, `download_media_to`, `estimation`, `block_face`,
`erase_personal_data`, `set_test_outcome`) and `client.webhook_subscriptions` (`create`, `list`, `delete`). IDs are
positional; every other argument is a keyword named exactly as the API's property, and a typo is an `ArgumentError` from
Ruby itself. Responses are objects with a reader per field (`created.url`, `verification.status`, `verification.created_at`
as a `Time`), and `to_h` gives the JSON as received. The full response contract, with every field and error code, is
[`AGENTS.md`](AGENTS.md) and the bundled [`openapi.json`](openapi.json); both ship in the gem (`gem contents proofage`).

### Rails

Configure once and share one client:

```ruby
# config/initializers/proofage.rb
ProofAge.configure do |c|
  c.api_key    = Rails.application.credentials.dig(:proofage, :api_key)
  c.secret_key = Rails.application.credentials.dig(:proofage, :secret_key)
end

# anywhere
ProofAge.client.verifications.create(external_id: order.id.to_s)
```

`ProofAge.configure` stores the settings and drops the memoised client; `ProofAge.client` builds one lazily and
returns the same instance to every thread. The webhook helpers read these keys too. There is no Railtie: nothing in
this gem is Rails-specific.

## Supported Ruby versions

The gem declares `required_ruby_version >= 3.2`. A Ruby version stays supported by this SDK for 12 months after its
upstream end of life; the floor rises only in a minor release that the previous release's CHANGELOG announced.

| Ruby | Released | Upstream end of life | Supported by this SDK until |
|---|---|---|---|
| 3.2 | 2022-12-25 | 2026-03-31 | 2027-03-31 |
| 3.3 | 2023-12-25 | expected 2027-03 | 12 months later |
| 3.4 | 2024-12-25 | expected 2028-03 | 12 months later |
| 4.0 | 2025-12-25 | expected 2029-03 | 12 months later |
| JRuby 10.0 (Ruby 3.4 compatible) | 2025-04 | while JRuby supports it | same rule |
| TruffleRuby (newest) | | | tested, best effort |

**Announced:** the first release after 2027-03-31 raises the minimum to Ruby 3.3. JRuby 9.4 implements Ruby 3.1 and is
below the floor.

CI runs the suite on MRI 3.2, 3.3, 3.4 and 4.0, JRuby 10 and TruffleRuby on Linux, and on MRI 3.2 and 4.0 on macOS and
Windows, with `--enable-frozen-string-literal`.

## Configuration

Every keyword falls back to its environment variable, then to the default.

| Keyword | Environment | Default | Notes |
|---|---|---|---|
| `api_key:` | `PROOFAGE_API_KEY` | required | |
| `secret_key:` | `PROOFAGE_SECRET_KEY` | required | Signs requests. Never sent and never printed: it lives only inside a signing closure, so `inspect`, `to_s`, `pp`, `to_json` (with ActiveSupport), YAML, `instance_values` and every exception message are free of it, and `Marshal.dump(client)` raises |
| `base_url:` | `PROOFAGE_BASE_URL` | `https://api.proofage.net` | The API origin. A trailing `/v1` is stripped, so the OpenAPI `servers` entry works. A path prefix (a proxy) is allowed; the signature covers `/v1/...` only |
| `version:` | `PROOFAGE_VERSION` | `v1` | |
| `timeout:` | `PROOFAGE_TIMEOUT` | `30` | Seconds. **The environment value is in seconds too.** It bounds each socket wait, see below |
| `retry_attempts:` | `PROOFAGE_RETRY_ATTEMPTS` | `3` | `1` means no retries |
| `retry_delay:` | `PROOFAGE_RETRY_DELAY` | `1.0` | Linear backoff (delay × attempt). The keyword is in **seconds**, the environment value in **milliseconds**; `0` means no delay |
| `retry_after_cap:` | `PROOFAGE_RETRY_AFTER_CAP` | `60` | Seconds (the environment value a whole number): the longest `Retry-After` a call waits for (see below); `0` never waits |
| `adapter:` | | owned Net::HTTP adapter | See "Adapters" |
| `sdk_tokens:` | | `[]` | `"name/version"` tokens of a package that wraps this SDK, sent in `X-ProofAge-Sdk` |
| `user_agent:` | | `ProofAge-Ruby/<version> (Ruby <ver>; <engine>)` | Printable ASCII |
| `clock:` | | `-> { Time.now }` | For tests |

> **Units clash with the Node SDK.** `PROOFAGE_TIMEOUT` is in **seconds** and `PROOFAGE_RETRY_DELAY` in
> **milliseconds** here, as in the Laravel, PHP, Python and Go SDKs, so one `.env` works for all of them. The Node SDK
> reads both variables in milliseconds. `PROOFAGE_TIMEOUT=30` is 30 seconds in Ruby and 30 ms in Node.

An empty string counts as unset. `ProofAge::Client.new` raises `ProofAge::ConfigurationError` for a missing key (the
message names the variable to set), an invalid `base_url`, a bad `sdk_tokens` entry or `user_agent`, an environment
number that does not parse, and `timeout <= 0` or `retry_attempts < 1`.

**Timeouts.** Ruby has no safe whole-attempt deadline (`Timeout.timeout` can interrupt an `ensure` block), so `timeout`
bounds each socket wait: each read and each write, and the TCP connect and the TLS handshake get at most 10 seconds each
(a slow host can take twice that to connect). DNS lookup is bounded only from Ruby 3.3 on. `write_timeout` may not take
effect on Windows. A timeout is a `ProofAge::TimeoutError`.

**Redirects** are never followed: following one would send your key and signature elsewhere and turn a redirected POST
into a GET. `/v1` never redirects; a 3xx is an `UnexpectedResponseError`.

**Large answers.** A JSON answer over 32 MiB, or a download's error body over 1 MiB, is refused
(`UnexpectedResponseError`), so a `base_url` that points at a large file cannot exhaust memory. `download_media` without a
block holds the whole file in memory; give it a block or use `download_media_to` for large files.

## Retries, timeouts and clocks

The SDK retries only where a repeat cannot duplicate work on the server:

| Request | Retried on | Never retried on |
|---|---|---|
| `GET` | 408, 429, 5xx, timeouts, transport errors | other 4xx |
| `verifications.create`, `webhook_subscriptions.create` (carry an `Idempotency-Key`) | as `GET`, plus `409 IDEMPOTENCY_KEY_IN_PROGRESS` honouring `Retry-After` | other 4xx |
| Any other `POST` / `DELETE` | 429; errors raised **before** the request was sent (DNS failure, connection refused, host unreachable, a TCP connect timeout) | 5xx, timeouts, a dropped connection, a TLS failure: the server may already have acted |
| `download_media` | nothing | every status |

- Every attempt gets a fresh `X-Timestamp` and a new signature; the same `Idempotency-Key` is sent on every attempt.
  The two create calls generate a UUID key themselves; pass `idempotency_key: "order-42"` to make a call you repeat
  yourself (after a crash, from a queue) create at most one resource.
- Net::HTTP silently resends an idempotent-looking request (a `DELETE` included) once on a dropped keep-alive
  connection. The SDK turns that off, so it alone decides what is sent twice.
- A `429` waits for `Retry-After` (seconds or an HTTP date) when it is at most `retry_after_cap:` (60 s by default; also
  `PROOFAGE_RETRY_AFTER_CAP`, a whole number of seconds), else it is raised at once with `retry_after` set. A `429` without `Retry-After` waits
  `retry_delay × attempt`. `REAUTH_RATE_LIMITED` clears over 24 hours and is raised at once with no wait. In a request
  or a job with a short timeout, lower the cap (`0` never waits) or rescue `RateLimitError` and use `retry_after`.
- If your server's clock is more than 5 minutes off, the API answers `401 TIMESTAMP_OUT_OF_RANGE`; the SDK learns the
  offset from the `Date` header, uses it from then on and resends once.
- A byte-identical request signed in the same second as another is refused as `REPLAYED_REQUEST`; the SDK signs it again
  in the next second and resends once. Neither resend counts against `retry_attempts`.

## Errors

```ruby
begin
  client.verifications.create(external_id: order.id.to_s)
rescue ProofAge::ValidationError => e
  e.code, e.api_message, e.validation_errors # 422: {"external_id" => ["too long"]}
rescue ProofAge::RateLimitError
  # retried already; the budget is spent
rescue ProofAge::TimeoutError
  # a socket wait exceeded `timeout`
rescue ProofAge::Error => e
  raise
end
```

```
ProofAge::Error < StandardError
├── ConfigurationError          bad setting, caught before sending
├── TransportError              no usable answer; `cause` is the adapter's error
│   └── TimeoutError
├── APIError                    an error status: status, code, api_message, error_data, validation_errors,
│   │                           retry_after, http_method, path, response_body
│   ├── BadRequestError (400)  AuthenticationError (401)  PaymentRequiredError (402)
│   ├── PermissionDeniedError (403)
│   ├── NotFoundError (404)  ConflictError (409)  ValidationError (422)  RateLimitError (429)
│   ├── ServerError (5xx)
│   └── UnexpectedResponseError   a 2xx that is not JSON (base_url most likely points at a website), or a redirect
└── WebhookVerificationError    code, http_status
```

`code` is how you branch on a reason (`FACE_NOT_FOUND`, `TEST_WORKSPACE_ONLY`); `message` includes the method, path,
status and code, and never a key. A bad argument to a method call (an empty ID, a `file:` that is not an IO or bytes) is
an `ArgumentError`.

## Reasons and statuses

`ProofAge::VerificationStatus` and `ProofAge::Reason` are generated from the API spec (`x-proofage`). A `Reason` constant
exists for every published reason code, and `verification.reason_info` (also on a webhook event) gives its outcome and
scope. `reason` itself is always the String received: a retired code, a code added later or no reason at all gives
`reason_info` nil and never raises. `final?`, `approved?` and `needs_resubmission?` are on `VerificationStatus`,
`Verification` and `WebhookEvent`. The `list` filter and the webhook subscription pass any status String through; the
API decides.

```ruby
verification = client.verifications.get(id)
verification.reason_info&.scope   # => "document", or nil for a code this SDK does not know
client.verifications.each(status: "approved") { |v| puts v.id }   # every page; without a block, an Enumerator
```

## Test outcomes

In a test workspace, decide a verification without a person going through it. The decision webhooks are sent as usual.
`document:` is optional and picks the document values to carry; the keys you leave out are made up by the API
([all keys](AGENTS.md)).

```ruby
client.verifications.set_test_outcome(created.id, status: ProofAge::TestOutcome::APPROVED,
  document: {first_name: "Erika", date_of_birth: "2010-01-31"})
```

## Expected details

On an Identity (KYC) workspace, send the name and date of birth you expect and ProofAge compares
them with the ID document ([guide](https://docs.proofage.net/integration/expected-details)):

```ruby
created = client.verifications.create(
  external_id: "student-4821",
  expected_details: {first_name: "Ada", last_name: "Lovelace", date_of_birth: "1998-04-03"}
)

# later, or from the webhook event
details = client.verifications.get(created.id).expected_details
details&.result # "match", "partial", "mismatch", "not_compared" or nil
```

By default a mismatch leaves a live verification in `review` with a `reason`, for your team to
decide: act on the webhook.

## Uploading and downloading media

**A String is bytes, never a path.** `file:` takes an IO (anything with `read`: `File`, `StringIO`, `Tempfile`,
`ActionDispatch::Http::UploadedFile`), a `Pathname`, or a String of the file's *bytes*. To upload a file on disk, pass
`Pathname.new(path)` or `File.open(path, "rb")`: a plain String is uploaded as content, so `file: "front.jpg"` would send
the ten characters `front.jpg`.

```ruby
client.verifications.upload_media(
  id,
  file: Pathname.new("passport-front.jpg"), # or File.open(...), params[:file] from Rails, or bytes
  type: ProofAge::MediaType::DOCUMENT,
  side: ProofAge::DocumentSide::FRONT,
  document: ProofAge::DocumentType::PASSPORT
) # => nil

bytes = client.verifications.download_media(id, media_id)          # a binary String
client.verifications.download_media(id, media_id) { |chunk| io.write(chunk) } # streams, nothing buffered
client.verifications.download_media_to(id, media_id, "front.jpg") # temp file, renamed after a 2xx
```

An IO is rewound when it can be (an `UploadedFile` that a validator already read would otherwise upload zero bytes),
switched to `binmode`, and read once into memory: the file is hashed for the signature and may be sent more than once.
`type:`, `side:` and `document:` are Strings (use the constants).

## Webhooks

ProofAge signs every webhook delivery with `X-HMAC-Signature` (HMAC-SHA256 of `{timestamp}.{raw body}`). Verify the
**raw bytes** before parsing them. Keys come from `ProofAge.configure` or `PROOFAGE_API_KEY` / `PROOFAGE_SECRET_KEY`
and the tolerance from `PROOFAGE_WEBHOOK_TOLERANCE` (seconds, default 300) unless you pass them. `tolerance:` takes an
Integer, a Float or anything with `to_f` that is not a String, such as `10.minutes`; `0`, a negative number, `NaN`,
infinity or `"300"` raises `ArgumentError` when the receiver is built: nothing switches the time check off.

ProofAge retries a delivery your endpoint did not accept, and signs every retry again with a new timestamp, so a retry
carries a different signature. The delivery ID stays the same across automatic retries (a manual resend gets a new one):
de-duplicate ProofAge's retries on `event.delivery_id`. It is not covered by the signature, so it is no defence against a
replay. Inside the timestamp window a captured request still verifies: apply status changes idempotently, and remember
the signatures you accepted for the length of the window if you want the gap closed completely.
Dispatch on `event.event` first: `data.updated` is a document correction, not a decision (`event.data_updated?`). A body
without `event` reads as `status.updated`, so `event.event` is never nil (`event["event"]` shows what was received).
A body that was re-encoded in transit is also accepted when its canonical JSON form matches the signature; that
fallback is skipped for bodies over 128 KiB, which are checked against their raw bytes only.

```ruby
event.delivery_id   # the delivery-id header: the same on every automatic retry; not covered by the signature
event.signature     # the verified X-HMAC-Signature (a retry carries a new one)
event.raw_body      # the bytes received
event.to_h          # the parsed JSON
```

A signed body that is empty, not a JSON object or not parseable raises `WebhookVerificationError` with code
`INVALID_PAYLOAD` (400): the signature was right and the body is the problem. An oversized body (default 1 MiB) is
`PAYLOAD_TOO_LARGE` (413), refused before any hashing; a missing key is `CONFIGURATION_ERROR` (500).

### Rails: a mounted Rack app (recommended)

```ruby
# config/routes.rb
mount ProofAge::WebhookApp.new { |event| ProcessProofAgeEvent.perform_later(event.to_h) } => "/webhooks/proofage"
```

It is a Rack app, not a controller: no CSRF exemption, no parameter parsing, the body is capped at 1 MiB while it is
read. It answers 401 on a failed check, 400, 413 or 500 as above, 200 after your block returns, with an empty body. An
exception from your block is re-raised, so Rails answers 500 and your error reporter sees it; ProofAge then retries the
delivery. Pass `rescue_errors: true` to answer 500 yourself instead.

### Rails: a controller

```ruby
class ProofageWebhooksController < ActionController::Base
  skip_forgery_protection # an ActionController::API controller has no forgery protection and no such method

  def create
    event = ProofAge::Webhook.verify!(request.raw_post, request.headers) # raw_post reads the whole body
    return head :ok if event.data_updated?
    return head :ok if ProcessedWebhook.exists?(delivery_id: event.delivery_id) # de-duplicate

    ProcessProofAgeEvent.perform_later(event.to_h, event.delivery_id)
    head :ok
  rescue ProofAge::WebhookVerificationError => e
    head e.http_status # e.code says which check failed
  end
end
```

`request.raw_post` reads the whole body, so prefer the mounted app where a hard cap matters.

### Sinatra

```ruby
require "sinatra"
require "proofage"

post "/webhooks/proofage" do
  event = ProofAge::Webhook.verify!(request.body.read, request.env) # a Rack env Hash works as the headers
  halt 200 if ProcessedWebhook.seen?(event.delivery_id)
  process(event)
  status 200
  ""
rescue ProofAge::WebhookVerificationError => e
  halt e.http_status
end
```

or mount the Rack app: `map("/webhooks/proofage") { run ProofAge::WebhookApp.new { |event| process(event) } }`.

### Hanami

```ruby
# app/actions/webhooks/proofage.rb
module MyApp
  module Actions
    module Webhooks
      class Proofage < MyApp::Action
        def handle(request, response)
          event = ProofAge::Webhook.verify_request!(request) # Hanami::Action::Request is a Rack::Request
          ProcessProofAgeEvent.call(event.to_h)
          response.status = 200
        rescue ProofAge::WebhookVerificationError => e
          halt e.http_status
        end
      end
    end
  end
end
```

Or mount the Rack app in `config/routes.rb`: `mount ProofAge::WebhookApp.new { |event| ... }, at: "/webhooks/proofage"`.

### Plain Rack

```ruby
# config.ru
require "proofage"

run ProofAge::WebhookApp.new { |event, _env| puts "#{event.verification_id}: #{event.status}" }
```

### Testing your receiver

```ruby
require "proofage/testing"

hook = ProofAge::Testing.signed_webhook(
  {"verification_id" => "v-1", "event" => "status.updated", "status" => "approved"},
  api_key: api_key, secret_key: secret_key
)
post "/webhooks/proofage", params: hook.body, headers: hook.headers
```

## Anything the SDK does not model yet

`client.request` sends any signed JSON request through the same transport, retries and errors:

```ruby
client.request(:get, "verifications", query: {"limit" => "1"})                   # => Hash
client.request(:post, "verifications", body: {external_id: "x"}, idempotency_key: "x") # retries like a GET
```

`endpoint` is relative to `/v1/`; you escape path segments (`ProofAge::Signing.raw_url_encode`). An endpoint containing
`?`, `#`, a backslash, a space, a control character or a `.`/`..` segment raises `ArgumentError`, and so does a query
key that is all digits or contains `.`, a space, `[` or `]` (the server rewrites such keys, so the signature would not
match; the typed methods never send them).

## Threads, fibers and forks

- **Threads and fibers.** Share one client. Its only mutable state is the clock offset (behind a Mutex) and the adapter's
  connection pool. A connection is checked out for one request at a time, so it is never shared by two threads or fibers;
  there is no cap on connections in flight at once (a Falcon reactor may open many), and up to 8 idle ones are kept.
- **Interrupted calls.** A connection goes back to the pool only after the answer was read completely, decided in an
  `ensure`: `break`, `throw`, `Timeout.timeout`, `Thread#raise`/`kill`, rack-timeout and a Sidekiq shutdown around a call
  close the connection instead, so the next request never reads a stranger's answer.
- **Forks (Puma `preload_app!`, Unicorn, Resque, `Process.fork`).** The pool remembers its process. In a forked child it
  drops the connections it inherited **without closing them** (closing an SSL socket would send a TLS `close_notify` on
  the socket the parent still uses). Each process makes its own connections. A client built before the fork is safe to
  keep using in the children.
- Forking while a download block is running in another thread is unsupported.
- **A supplied adapter** is your responsibility after a fork: the SDK cannot see inside it. (The Faraday adapter below
  rebuilds its connection when it sees a new pid.)
- **AWS Lambda** and other read-only file systems need nothing: the SDK writes no file except in `download_media_to`.

## Adapters

HTTP goes through an adapter: any object that answers `call(request)` with a `ProofAge::HTTP::Response`. The default is
`ProofAge::HTTP::NetHTTPAdapter`, which honours `https_proxy` / `http_proxy` / `no_proxy` and `SSL_CERT_FILE`. For an
application that already routes its HTTP through Faraday 2.x:

```ruby
require "proofage/adapters/faraday" # Faraday is never a dependency of this gem
require "faraday/net_http_persistent" # the Faraday adapter you pick is yours to require and install
client = ProofAge::Client.new(adapter: ProofAge::Adapters::Faraday.new(adapter: :net_http_persistent))
```

The Faraday adapter builds its **own** `Faraday::Connection` (none of your middleware, so nothing can retry, follow a
redirect or raise on a status behind the SDK's back) and sends the query exactly as it was signed. Any Faraday adapter
you pass must not retry on its own. The contract for writing your own adapter is in [`AGENTS.md`](AGENTS.md).

## Wrapping this SDK

A package built on this SDK identifies itself: `ProofAge::Client.new(sdk_tokens: ["my-wrapper/1.2.0"])` sends
`X-ProofAge-Sdk: my-wrapper/1.2.0 ruby/<version>`.

## For AI agents

[`AGENTS.md`](AGENTS.md) is the response contract: every endpoint, field, error code and retry rule, checked against the
bundled [`openapi.json`](openapi.json) by `test/contract_test.rb`.

## Development

```bash
bundle install
bundle exec rake test                 # the suite; the stand-in API needs Node
bundle exec standardrb                # the linter (standardrb --fix to fix)
bundle exec rake sync_spec            # refresh openapi.json from docs.proofage.net and vendor the SDK standard
PROOFAGE_OPENAPI_SRC=../proofage-docs/openapi.json PROOFAGE_STANDARD_SRC=../proofage-sdk-standard bundle exec rake sync_spec  # from local files
bundle exec rake generate_facts       # regenerate lib/proofage/facts.rb from the spec's x-proofage
bundle exec rake drift                # compare the bundled spec and standard with the live ones
gem build proofage.gemspec
```

The tests run every request through an independent stand-in API (`test/stand-in/stand-in.mjs`, a second implementation of
the canonical request in Node) that rebuilds the canonical string from the raw request target, through the default
adapter and through Faraday, and through the conformance fixtures of ProofAge SDK standard v2 under `test/sdk-standard/` (the golden HMAC vectors
among them), which every ProofAge SDK shares.

### Release notes for maintainers

1. Make the API change with its contract: `bundle exec rake sync_spec`, then update `test/contract_test.rb`,
   `lib/proofage/types.rb` and `AGENTS.md` until `bundle exec rake test` passes. Run `bundle exec rake generate_facts` after a
   spec sync: the reason and status types in `lib/proofage/facts.rb` come from its `x-proofage`.
2. Set `ProofAge::VERSION` in `lib/proofage/version.rb` and put the release date on the newest `## [x.y.z]` heading of
   `CHANGELOG.md`. Take the next version from the registry, never from `git tag`.
3. `scripts/check-release.sh vX.Y.Z` refuses a tag that differs from `VERSION` or the CHANGELOG, or that rubygems.org
   already has. A published gem version can never be replaced.
4. Tag `vX.Y.Z` and push the tag; `.github/workflows/release.yml` publishes through RubyGems trusted publishing.
5. Pushing and tagging are outward actions: ask the owner first.

## License

MIT. See [LICENSE](LICENSE).
