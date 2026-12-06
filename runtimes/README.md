# Runtime checks

`run.sh` runs the SDK in every environment it may run in and prints PASS, FAIL or SKIP for each. Run it before a release:

```bash
runtimes/run.sh                      # everything (about 30 minutes, most of it Docker)
runtimes/run.sh host mri4.0 forks    # only the named targets; a name selects every target it prefixes
SUITE=0 runtimes/run.sh mri          # scenarios only, without the test suites
```

It needs Docker, Ruby, Node and openssl on the host. Dependencies of the harness (rails, puma, unicorn, resque,
sidekiq, async, faraday, sinatra, hanami) live only in the Gemfiles under `gemfiles/`, never in the gemspec or the root
Gemfile. They are not locked: a run resolves the newest release inside each version constraint.

## How it checks

The gem is built once. Every target installs **only the built `.gem`** into an empty `GEM_HOME` (`gem install --local
--no-document`) and fails if that compiled anything; the framework and fork targets, which need Bundler, use the
unpacked `.gem` as a path gem, never the source tree. Then each target runs `scenario.rb` (or a driver) against
`test/stand-in/stand-in.mjs`, the independent stand-in API: a second implementation of the server's canonical request,
in another language. The stand-in answers 401 to any request whose signature, timestamp or key is wrong.

`scenario.rb` verifies the golden vectors, creates, lists with a query, gets, uploads a file with every byte value and
downloads it again byte for byte (buffered, streamed and with `download_media_to`), reads its keys from the environment,
makes one request with a wrong secret that must be refused, verifies, tampers with and ages a webhook, and answers a
signed and a forged delivery through `ProofAge::WebhookApp`. It prints one JSON line.

At the end the script reads the stand-in's log. The only refusals allowed are the deliberate wrong-secret requests (one
per scenario run) and replays the SDK resent by design, and every request must carry `ProofAge-Ruby/…` and `ruby/…`.

| Target | What runs |
|---|---|
| `host` | the scenario from the built gem, then the suite, on this machine |
| `mri3.2` … `mri4.0` | `ruby:X` images, Linux (arm64 on Apple silicon): the scenario from the `.gem`, then the suite from source |
| `amd64` | the scenario on Linux amd64 (emulated) |
| `alpine` | `ruby:3.4-alpine` (musl): the scenario |
| `jruby` | `jruby:10` (Java 21): the scenario and the suite; JRuby's openssl is a Java reimplementation |
| `truffleruby` | `ghcr.io/graalvm/truffleruby-community:latest`: the scenario and the suite |
| `lambda` | `public.ecr.aws/lambda/ruby:3.3` and `:3.4` through the Runtime Interface Emulator, `--read-only` with only `/tmp` writable, the gem vendored into `/var/task` (mounted read-only); the handler runs the scenario in the image's Ruby |
| `proxy` | the scenario with `http_proxy`, then over TLS with `https_proxy`; `counting-proxy.mjs` counts what passed through it |
| `tls` | the scenario over HTTPS: a Node `tls.createServer` front (`tls-front.mjs`) pipes to the stand-in, a self-signed CA is given through `SSL_CERT_FILE` |
| `forks` | over TLS, each parent warms the pool first and each child checks that it got the answer to its own request (the stand-in echoes `external_id`); the parent's pooled connection must still be the same object, started and working after the children exit and `GC.start`. `forks-raw` (a `Process.fork` loop, one child calls `client.close`), `forks-puma` (clustered, `preload_app!`, 2 workers x 5 threads), `forks-pumafork` (`fork_worker`, reforked from a worker with live request threads), `forks-unicorn` (2 workers), `forks-resque` (a fork per job, Redis in Docker), `forks-sidekiq` (5 threads, Redis) |
| `threads` | 50 threads x 20 requests on one client, on MRI 3.4, JRuby and TruffleRuby |
| `errors` | "never sent" classification on MRI, JRuby and TruffleRuby: a refused connection, an unresolvable name and a black-holed address (with a short open timeout) are retried for a POST; a stalled TLS handshake and a 5xx are not, and the stand-in sees the 5xx once |
| `fibers` | `async` with the fiber scheduler sharing one client: the requests overlap and each fiber gets its own answer |
| `frameworks` | the README's webhook recipes run for real: Rails 7.1, 7.2, 8.0 and 8.1 (the mounted app, an `ActionController::Base` controller with `skip_forgery_protection` and an `ActionController::API` controller), Sinatra 3 on Rack 2, Sinatra 4 on Rack 3, Hanami 2.2 (action and router), and plain `rackup` on Rack 2 and 3 with Puma. Each signs a delivery with `ProofAge::Webhook.sign` and expects 200, then a forged one and a tampered one and expects 401 |
| `faraday` | the scenario through `ProofAge::Adapters::Faraday` with the `net_http` and `net_http_persistent` Faraday adapters, including a query value with a space, `+`, `/` and non-ASCII proven on the wire through the stand-in's log of raw request targets |

Windows and macOS test runs happen in CI (`.github/workflows/ci.yml`). This script cannot run Windows binaries.

A live check against a real TEST workspace is separate (`rake live`, never part of CI).
