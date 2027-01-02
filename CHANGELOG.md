# Changelog

All notable changes to the ProofAge Ruby SDK are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/) (the SDK stays on `0.x` until its surface is settled).

## [0.6.0] - 2027-01-02

Implements ProofAge SDK standard v3.

### Security

- **Breaking:** a webhook signature is now checked against the raw request body only. A body that
  was parsed and re-serialised before verification (by a proxy, or because your framework hands you
  parsed JSON) is refused as `INVALID_SIGNATURE`: pass the raw request body. Direct deliveries are
  unaffected, because ProofAge signs the exact bytes it sends. Before, a signature over the body's
  compact JSON re-encoding was accepted too, so a body with different whitespace or different string
  escapes verified although ProofAge never signed those bytes. The `status` your handler sees could
  not be changed this way.

### Removed

- `ProofAge::Webhook::CANONICAL_FALLBACK_MAX_BYTES` and the internal `ProofAge::CanonicalJSON`.

## [0.5.0] - 2026-12-30

### Added

- `privacy_mode`, `private_discard_media` and `private_skip_device_signals` on `WorkspaceInfo` and
  `Verification`: the workspace's privacy settings, and the ones a verification was created with. The two
  options are `nil` in Protected mode.
- `private_data_deleted_at` on `Verification`: when Private mode finished deleting the photos, video and
  document data. It is `nil` until then, and always `nil` in Protected mode and when
  `private_discard_media` is `false`.

## [0.4.0] - 2026-12-29

Implements ProofAge SDK standard v2.

### Added

- `expected_details:` on `verifications.create`, the name and date of birth you expect (Identity (KYC)
  workspaces), and `expected_details` on `Verification` and `WebhookEvent`, how they compare with the
  document (`ExpectedDetails`, `ExpectedDetailsResult`).
- The reason codes `expected_details.name.mismatch`, `expected_details.date_of_birth.mismatch` and
  `expected_details.not_compared`, `ReasonOutcome::REVIEW` and `ReasonScope::EXPECTED_DETAILS`.

### Changed

- `reason_info.outcome` can be `"review"`. Code that treats every outcome other than declined as a
  request to try again must handle it.
- A live verification created with expected details can stay in `review`, with a `reason`.

## [0.3.0] - 2026-12-14

### Added

- `ProofAge::Reason`: every published reason code with its outcome and scope, generated from the API spec, with
  `ReasonOutcome` and `ReasonScope`; `Reason.lookup` and `reason_info` on `Verification` and `WebhookEvent`.
- `final?`, `approved?` and `needs_resubmission?` on `Verification`, `WebhookEvent` and `VerificationStatus`;
  `VerificationStatus::FINAL`, `FILTERABLE` and `SUBSCRIBABLE`.
- `verifications.each`: a block or an `Enumerator` over every page; it stops with a `ProofAge::Error` on a cursor it
  has already seen.
- `ProofAge::Testing.signed_webhook` (`require "proofage/testing"`): a signed webhook for tests.
- `retry_after_cap:` (and `PROOFAGE_RETRY_AFTER_CAP`) sets the longest `Retry-After` a call waits for (60 s as before).
- `BadRequestError` (400), a subclass of `APIError`.

### Changed

- A 400 is now a `BadRequestError` (it was a plain `APIError`); `rescue ProofAge::APIError` still catches it.
- On both bundled adapters (Net::HTTP and Faraday), a response body that ends before its `Content-Length` is now an
  error for every call, not only downloads: it is a `TransportError` (retried on a GET). Before, Net::HTTP returned the
  partial body as if it were complete, so a truncated JSON answer was an `UnexpectedResponseError`.
- `WebhookEvent#event` is `"status.updated"` when the body has no `event` (or a null one); it is no longer nil.
  `event["event"]` still shows what was received.
- A 429 without `Retry-After` is retried with the backoff whatever its error code; only `REAUTH_RATE_LIMITED` is
  raised at once, now with `retry_after` nil.
- The golden vectors moved to `test/sdk-standard/fixtures/hmac-vectors.json`; the bundled `openapi.json` is refreshed;
  the SDK implements ProofAge SDK standard v1.

## [0.2.0] - 2026-12-11

### Added

- `verifications.set_test_outcome` takes `document:`, the document values a test verification carries instead of
  made-up ones.

## [0.1.0] - 2026-12-07

First release.

### Added

- All 17 operations of the public `/v1` API on `client.workspace`, `client.verifications` and
  `client.webhook_subscriptions`, signed exactly as the API verifies them (HMAC-SHA256 with a timestamp),
  with keyword arguments named as the API's properties and typed response objects.
- Retries by request kind (GET and keyed creates on 5xx, timeouts and transport errors; other writes only on
  429 and on errors raised before the request was sent), `Retry-After`, linear backoff, one resend after a
  clock-skew refusal (the offset is learned from the `Date` header) and one after `REPLAYED_REQUEST`.
- Automatic UUID idempotency keys on the two create calls, or your own with `idempotency_key:`.
- Streamed media downloads (`download_media` with a block) and an atomic `download_media_to`.
- `ProofAge::Webhook.verify!`, `verify_request!`, `verify_signature!`, `parse` and `sign`, and a mountable
  Rack app, `ProofAge::WebhookApp`, for Rails, Sinatra, Hanami and plain Rack. A tolerance can never switch
  the time check off.
- `ProofAge.configure` and `ProofAge.client` for a Rails initializer, and `Client#request`, a signed JSON
  call for fields and endpoints the SDK does not model yet.
- A default Net::HTTP adapter with a keep-alive pool that is safe under threads, fibers and `fork` (Puma
  `preload_app!`, Unicorn, Resque), and an optional Faraday adapter (`require "proofage/adapters/faraday"`).
- `X-ProofAge-Sdk` and `User-Agent` identification, with wrapper tokens (`sdk_tokens:`).
- `AGENTS.md` and a bundled `openapi.json`, kept in step with the API by a contract test.
- No runtime dependencies and no native extension.

### Notes

- The minimum Ruby version is 3.2. The first release after 2027-03-31 raises it to Ruby 3.3: Ruby 3.2 stays
  supported by this SDK for 12 months after its upstream end of life (2026-03-31).
