# Changelog

All notable changes to the ProofAge Ruby SDK are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/) (the SDK stays on `0.x` until its surface is settled).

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
