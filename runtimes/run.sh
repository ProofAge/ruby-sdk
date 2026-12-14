#!/usr/bin/env bash
# Runs the SDK in every environment it may run in, against an independent stand-in API.
#
#   runtimes/run.sh                      all targets
#   runtimes/run.sh host mri4.0 forks    only the named targets (a name selects every target it prefixes)
#
# Needs: Docker, Ruby and Node on the host, and openssl. The stand-in is test/stand-in/stand-in.mjs
# (a second implementation of the server's canonical request, in another language). Docker targets
# reach it at host.docker.internal.
#
# The gem is built once. Every target installs ONLY that .gem into an empty GEM_HOME (and fails if
# the install compiled anything), then runs runtimes/scenario.rb, which prints one JSON line.
# Each target prints PASS, FAIL or SKIP (with the reason). At the end the stand-in's log is
# checked: every request it refused must be one of the scenarios' deliberate wrong-secret requests
# (or a replay the SDK resent by design), and every request must carry ProofAge-Ruby/ and ruby/.
#
# Environment: PORT (8787), TLS_PORT (8788), PROXY_PORT (8789), RUNTIMES_CACHE (Node tarballs),
# DOCKER_PLATFORM (the host's: linux/arm64 or linux/amd64), SUITE=0 skips the test suites.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RT="$ROOT/runtimes"
PORT="${PORT:-8787}"
TLS_PORT="${TLS_PORT:-8788}"
PROXY_PORT="${PROXY_PORT:-8789}"
CACHE="${RUNTIMES_CACHE:-$HOME/.cache/proofage-ruby-runtimes}"
NODE_VERSION=22.19.0
SUITE="${SUITE:-1}"
WORK="$(mktemp -d)"
API_KEY=pk_test_standin
SECRET_KEY=sk_test_standin
case "$(uname -m)" in arm64 | aarch64) HOST_PLATFORM=linux/arm64 NODE_ARCH=arm64 ;; *) HOST_PLATFORM=linux/amd64 NODE_ARCH=x64 ;; esac
PLATFORM="${DOCKER_PLATFORM:-$HOST_PLATFORM}"
NET=proofage-rt
REDIS=proofage-rt-redis
LAMBDA_NAME=proofage-rt-lambda

results=()
scenario_runs=0
PIDS=()

cleanup() {
  local pid
  for pid in ${PIDS[@]+"${PIDS[@]}"}; do kill "$pid" 2>/dev/null; done
  docker rm -f "$REDIS" "$LAMBDA_NAME" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT

# --- results -------------------------------------------------------------------------------------

add_result() { results+=("$1"); echo "--> $1"; }
skip() { add_result "SKIP  $1 ($2)"; }

# finish_target <label> <status> <output file> [suite summary]: PASS only when the command exited 0
# and the scenario's JSON line says ok.
finish_target() {
  local label="$1" status="$2" out="$3" line detail suite
  line="$(grep '^{"target"' "$out" | tail -1)"
  [[ -n "$line" ]] && echo "$line" | cut -c1-260
  suite="$(grep -E '^[0-9]+ runs, ' "$out" | tail -1)"
  detail="$(echo "$line" | sed -nE 's/.*"ruby":"([^"]*)","engine":"([^"]*)".*/\2 \1/p')"
  [[ -n "$suite" ]] && detail="$detail; suite: $suite"
  if [[ "$status" == 0 && "$line" == *'"ok":true,"checks":'* ]]; then
    add_result "PASS  $label [$detail]"
  else
    tail -25 "$out" | cut -c1-300
    add_result "FAIL  $label [$detail]"
  fi
}

wanted() { # wanted <target>: true when no targets were named, or this one starts with one that was
  [[ ${#SELECTED[@]} -eq 0 ]] && return 0
  local t
  local hit=1
  for t in ${SELECTED[@]+"${SELECTED[@]}"}; do [[ "$1" == "$t"* ]] && { MATCHED+=("$t"); hit=0; }; done
  return $hit
}
SELECTED=(${@+"$@"})
MATCHED=()
wanted_group() { # wanted_group <prefix>: true when a selected name is the prefix, or starts with it
  [[ ${#SELECTED[@]} -eq 0 ]] && return 0
  local t
  local hit=1
  for t in ${SELECTED[@]+"${SELECTED[@]}"}; do [[ "$t" == "$1"* || "$1" == "$t"* ]] && { MATCHED+=("$t"); hit=0; }; done
  return $hit
}

# --- stand-in, gem, helpers ----------------------------------------------------------------------

BIND=127.0.0.1
[[ "$(uname -s)" == Linux ]] && BIND=0.0.0.0 # a container reaches the host's gateway address, not its loopback
node "$ROOT/test/stand-in/stand-in.mjs" --port "$PORT" --host "$BIND" >"$WORK/standin.log" 2>&1 &
PIDS+=($!)
for _ in $(seq 50); do grep -q listening "$WORK/standin.log" && break; sleep 0.1; done
grep -q listening "$WORK/standin.log" || { echo "stand-in did not start: $(cat "$WORK/standin.log")"; exit 1; }

echo "== building the gem once"
(cd "$ROOT" && gem build proofage.gemspec --output "$WORK/proofage.gem" >/dev/null 2>"$WORK/build.err") || { cat "$WORK/build.err"; exit 1; }
[[ -s "$WORK/build.err" ]] && { echo "gem build warned:"; cat "$WORK/build.err"; exit 1; }
gem unpack "$WORK/proofage.gem" --target "$WORK/unpacked" >/dev/null &&
  gem unpack "$WORK/proofage.gem" --target "$WORK/unpacked/proofage" --spec >/dev/null || { echo "gem unpack failed"; exit 1; }

STANDIN_DOCKER="http://host.docker.internal:$PORT"
TLS_DOCKER="https://host.docker.internal:$TLS_PORT"
docker_base=(--add-host host.docker.internal:host-gateway -v "$ROOT:/src:ro" -v "$WORK:/rt")
docker_env=(-e "PROOFAGE_API_KEY=$API_KEY" -e "PROOFAGE_SECRET_KEY=$SECRET_KEY")

# Installs the built gem, and only it, into an empty GEM_HOME; fails if anything was compiled.
INSTALL_GEM='
export GEM_HOME=/tmp/gemhome GEM_PATH=/tmp/gemhome
mkdir -p "$GEM_HOME"
gem install --local --no-document --no-user-install /rt/proofage.gem >/tmp/install.log 2>&1 || { cat /tmp/install.log; exit 1; }
if grep -qiE "building native extension|^make|gcc " /tmp/install.log; then echo "the install compiled something:"; cat /tmp/install.log; exit 1; fi
echo "installed: $(gem list proofage | tr "\n" " ") from only the built .gem"
'

# The test suite from source, in a container: Node (for the stand-in) comes from the cache.
SUITE_SH='
if [ "${SUITE:-1}" = 1 ]; then
  mkdir -p /work && cd /src && tar --exclude=./vendor --exclude=./.git --exclude=./.bundle -cf - . | tar -xf - -C /work && cd /work
  ( export PATH=/opt/node/bin:$PATH BUNDLE_PATH=/bundle; unset GEM_HOME GEM_PATH PROOFAGE_BASE_URL PROOFAGE_API_KEY PROOFAGE_SECRET_KEY SCENARIO_TARGET
    bundle install --quiet && RUBYOPT=--enable-frozen-string-literal bundle exec rake test ) || exit 1
fi
'

ensure_node() {
  [[ -x "$CACHE/node-$NODE_ARCH/bin/node" ]] && return 0
  mkdir -p "$CACHE/node-$NODE_ARCH"
  curl -fsSL "https://nodejs.org/dist/v$NODE_VERSION/node-v$NODE_VERSION-linux-$NODE_ARCH.tar.xz" | tar -xJ -C "$CACHE/node-$NODE_ARCH" --strip-components=1
}

bundle_volume() { echo "proofage-rt-bundle-$(echo "$1" | tr ':/.' '---')-${PLATFORM##*/}"; }

# image_run <label> <image> <platform> <scenario target> <script run after the install> [docker flags]
image_run() {
  local label="$1" image="$2" platform="$3" target="$4" script="$5"
  shift 5
  docker run --rm --platform "$platform" "${docker_base[@]}" -v "$CACHE/node-$NODE_ARCH:/opt/node:ro" \
    -v "$(bundle_volume "$image"):/bundle" "${docker_env[@]}" -e "PROOFAGE_BASE_URL=$STANDIN_DOCKER" -e "SCENARIO_TARGET=$target" \
    -e "SUITE=$SUITE" "$@" "$image" sh -c "set -e; $INSTALL_GEM $script" >"$WORK/out.txt" 2>&1
  local status=$?
  sed -E 's/^/    /' "$WORK/out.txt" | grep -E 'installed:|compiled|runs,' | head -5
  finish_target "$label" $status "$WORK/out.txt"
}

SCENARIO_SH='ruby /src/runtimes/scenario.rb'

# --- TLS front, certificates, proxy, Redis (started when a target needs them) -----------------

TLS_READY=0
ensure_tls() {
  [[ $TLS_READY == 1 ]] && return 0
  mkdir -p "$WORK/tls" && (
    cd "$WORK/tls" &&
      openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=proofage runtimes CA" >/dev/null 2>&1 &&
      openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=host.docker.internal" >/dev/null 2>&1 &&
      printf 'subjectAltName=DNS:host.docker.internal,DNS:localhost,IP:127.0.0.1\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\n' >ext.cnf &&
      openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem -days 2 -extfile ext.cnf >/dev/null 2>&1
  ) || { echo "could not make the certificates"; return 1; }
  node "$RT/tls-front.mjs" "$TLS_PORT" "$PORT" "$WORK/tls/server.pem" "$WORK/tls/server.key" >"$WORK/tls.log" 2>&1 &
  PIDS+=($!)
  for _ in $(seq 50); do grep -q listening "$WORK/tls.log" && break; sleep 0.1; done
  grep -q listening "$WORK/tls.log" || { echo "TLS front did not start: $(cat "$WORK/tls.log")"; return 1; }
  TLS_READY=1
}

PROXY_READY=0
ensure_proxy() {
  [[ $PROXY_READY == 1 ]] && return 0
  node "$RT/counting-proxy.mjs" "$PROXY_PORT" >"$WORK/proxy.log" 2>&1 &
  PIDS+=($!)
  for _ in $(seq 50); do grep -q listening "$WORK/proxy.log" && break; sleep 0.1; done
  PROXY_READY=1
}

REDIS_READY=0
ensure_redis() {
  if [[ $REDIS_READY == 0 ]]; then
    docker network create "$NET" >/dev/null 2>&1
    docker rm -f "$REDIS" >/dev/null 2>&1
    docker run -d --rm --name "$REDIS" --network "$NET" redis:7-alpine >/dev/null || return 1
    sleep 1
    REDIS_READY=1
  fi
  docker exec "$REDIS" redis-cli flushall >/dev/null
}

# bundled_run <label> <gemfile> <ruby script under runtimes/> <target> [docker flags]: a driver run with
# its own Gemfile (harness gems only), on the ruby:3.4 image, SDK from the unpacked .gem.
BUNDLED_IMAGE=ruby:3.4
bundled_run() {
  local label="$1" gemfile="$2" script="$3" target="$4"
  shift 4
  docker network inspect "$NET" >/dev/null 2>&1 || docker network create "$NET" >/dev/null 2>&1
  docker run --rm --platform "$PLATFORM" --network "$NET" "${docker_base[@]}" -v "$(bundle_volume "$BUNDLED_IMAGE"):/bundle" \
    "${docker_env[@]}" -e "PROOFAGE_BASE_URL=$STANDIN_DOCKER" -e "SCENARIO_TARGET=$target" \
    -e "BUNDLE_GEMFILE=/tmp/rtw/gemfiles/$gemfile.gemfile" -e BUNDLE_PATH=/bundle -e PROOFAGE_GEM_DIR=/rt/unpacked/proofage \
    -e "REDIS_URL=redis://$REDIS:6379/0" "$@" "$BUNDLED_IMAGE" \
    sh -c "set -e; cp -r /src/runtimes /tmp/rtw; cd /tmp/rtw; bundle install --quiet; bundle exec ruby $script" >"$WORK/out.txt" 2>&1
  local status=$?
  finish_target "$label" $status "$WORK/out.txt"
}

tls_flags() { echo "-e PROOFAGE_BASE_URL=$TLS_DOCKER -e SSL_CERT_FILE=/rt/tls/ca.pem"; }

mkdir -p "$CACHE"
ensure_node

# --- host ----------------------------------------------------------------------------------------

if wanted host; then
  echo "== host ($(uname -sm), $(ruby -v | cut -d' ' -f1-2)): scenario from the built gem, then the suite from source"
  rm -rf "$WORK/hostgems"
  (
    export GEM_HOME="$WORK/hostgems" GEM_PATH="$WORK/hostgems"
    gem install --local --no-document --no-user-install "$WORK/proofage.gem" >"$WORK/install.log" 2>&1 || { cat "$WORK/install.log"; exit 1; }
    grep -qiE 'building native extension' "$WORK/install.log" && { echo "the install compiled something"; exit 1; }
    env -u RUBYOPT -u BUNDLE_GEMFILE -u BUNDLE_BIN_PATH PROOFAGE_BASE_URL="http://127.0.0.1:$PORT" PROOFAGE_API_KEY="$API_KEY" \
      PROOFAGE_SECRET_KEY="$SECRET_KEY" SCENARIO_TARGET=host ruby "$RT/scenario.rb"
  ) >"$WORK/out.txt" 2>&1
  status=$?
  if [[ $status == 0 && "$SUITE" == 1 ]]; then
    (cd "$ROOT" && RUBYOPT=--enable-frozen-string-literal bundle exec rake test) >>"$WORK/out.txt" 2>&1
    status=$?
  fi
  finish_target "host $(uname -s)/$(uname -m)" $status "$WORK/out.txt"
  scenario_runs=$((scenario_runs + 1))
fi

# --- MRI versions: scenario from the .gem, suite from source ---------------------------------------

for v in 3.2 3.3 3.4 4.0; do
  wanted "mri$v" || continue
  echo "== ruby:$v $PLATFORM: scenario from the built gem, then the suite from source"
  image_run "mri$v $PLATFORM (ruby:$v)" "ruby:$v" "$PLATFORM" "mri$v" "$SCENARIO_SH; $SUITE_SH"
  scenario_runs=$((scenario_runs + 1))
done

if wanted amd64; then
  echo "== ruby:3.4 linux/amd64 (emulated): scenario"
  image_run "amd64 linux/amd64 emulated (ruby:3.4)" ruby:3.4 linux/amd64 amd64 "$SCENARIO_SH"
  scenario_runs=$((scenario_runs + 1))
fi

if wanted alpine; then
  echo "== ruby:3.4-alpine (musl): scenario"
  image_run "alpine $PLATFORM (ruby:3.4-alpine, musl)" ruby:3.4-alpine "$PLATFORM" alpine "$SCENARIO_SH"
  scenario_runs=$((scenario_runs + 1))
fi

if wanted jruby; then
  echo "== jruby:10: scenario, then the suite from source"
  image_run "jruby $PLATFORM (jruby:10)" jruby:10 "$PLATFORM" jruby "$SCENARIO_SH; $SUITE_SH" -e BUNDLE_WITHOUT=lint
  scenario_runs=$((scenario_runs + 1))
fi

if wanted truffleruby; then
  echo "== truffleruby: scenario, then the suite from source"
  image_run "truffleruby $PLATFORM (truffleruby-community)" ghcr.io/graalvm/truffleruby-community:latest "$PLATFORM" truffleruby \
    "$SCENARIO_SH; $SUITE_SH" -e BUNDLE_WITHOUT=lint
  scenario_runs=$((scenario_runs + 1))
fi

# --- AWS Lambda: the image's runtime, a read-only root, only /tmp writable ---------------------------

for lv in 3.3 3.4; do
  wanted lambda || break
  echo "== public.ecr.aws/lambda/ruby:$lv through the Runtime Interface Emulator, --read-only, gem vendored in /var/task"
  image="public.ecr.aws/lambda/ruby:$lv"
  task="$WORK/task-$lv"
  rm -rf "$task" && mkdir -p "$task/lib" && cp "$RT/scenario.rb" "$task/" && cp "$RT/lib/harness.rb" "$task/lib/" &&
    cp "$ROOT/test/sdk-standard/fixtures/hmac-vectors.json" "$task/" &&
    cat >"$task/lambda_function.rb" <<'RUBY'
require "rbconfig"
require "open3"

# The handler runs the scenario in a child Ruby of this image, with the vendored gems on GEM_PATH.
def handler(event:, context:)
  env = {"GEM_PATH" => "/var/task/gems:#{ENV["GEM_PATH"]}", "VECTORS" => "/var/task/hmac-vectors.json",
         "SCENARIO_TARGET" => "lambda-ruby#{RUBY_VERSION[/\d+\.\d+/]}"}
  out, err, status = Open3.capture3(env, RbConfig.ruby, "/var/task/scenario.rb")
  {"exit" => status.exitstatus, "stdout" => out, "stderr" => err[-2000..], "readonly_root" => !File.writable?("/var/task")}
end
RUBY
  docker run --rm --platform "$PLATFORM" --entrypoint sh -v "$WORK:/rt" -v "$task:/var/task" "$image" \
    -c "GEM_HOME=/var/task/gems gem install --local --no-document --no-user-install /rt/proofage.gem >/tmp/i.log 2>&1 || { cat /tmp/i.log; exit 1; }; grep -qi 'building native' /tmp/i.log && exit 1; exit 0" ||
    { add_result "FAIL  lambda ruby:$lv (installing the gem into the task directory)"; continue; }
  lport=$((9100 + ${lv#*.}))
  docker rm -f "$LAMBDA_NAME" >/dev/null 2>&1
  docker run -d --name "$LAMBDA_NAME" --platform "$PLATFORM" --read-only --tmpfs /tmp --add-host host.docker.internal:host-gateway \
    -v "$task:/var/task:ro" -p "$lport:8080" "${docker_env[@]}" -e "PROOFAGE_BASE_URL=$STANDIN_DOCKER" \
    "$image" lambda_function.handler >/dev/null
  sleep 2
  status=1
  for _ in 1 2 3 4 5; do
    curl -s --max-time 120 -XPOST "http://127.0.0.1:$lport/2015-03-31/functions/function/invocations" -d '{}' >"$WORK/lambda.json" && [[ -s "$WORK/lambda.json" ]] && break
    sleep 2
  done
  ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); puts r["stdout"]; warn r["stderr"].to_s unless r["exit"] == 0; exit(r["exit"] == 0 && r["readonly_root"] ? 0 : 1)' "$WORK/lambda.json" >"$WORK/out.txt" 2>&1
  status=$?
  docker rm -f "$LAMBDA_NAME" >/dev/null 2>&1
  finish_target "lambda ruby:$lv (RIE, --read-only, /tmp only)" $status "$WORK/out.txt"
  scenario_runs=$((scenario_runs + 1))
done

# --- proxy: the counting proxy must see the traffic -------------------------------------------------

if wanted proxy; then
  ensure_tls && ensure_proxy
  echo "== http_proxy / https_proxy from the environment (a counting proxy on the host)"
  before="$(grep -c PROXIED "$WORK/proxy.log")"
  image_run "proxy: http_proxy honoured (ruby:3.4)" ruby:3.4 "$PLATFORM" proxy-http "$SCENARIO_SH" -e "http_proxy=http://host.docker.internal:$PROXY_PORT"
  scenario_runs=$((scenario_runs + 1))
  mid="$(grep -c PROXIED "$WORK/proxy.log")"
  image_run "proxy: https_proxy honoured, CONNECT tunnel (ruby:3.4)" ruby:3.4 "$PLATFORM" proxy-https "$SCENARIO_SH" \
    -e "https_proxy=http://host.docker.internal:$PROXY_PORT" -e "PROOFAGE_BASE_URL=$TLS_DOCKER" -e SSL_CERT_FILE=/rt/tls/ca.pem
  scenario_runs=$((scenario_runs + 1))
  after="$(grep -c PROXIED "$WORK/proxy.log")"
  if [[ $((mid - before)) -ge 20 && $((after - mid)) -ge 1 ]]; then
    add_result "PASS  proxy saw the traffic [$((mid - before)) plain requests, $((after - mid)) CONNECT tunnel(s)]"
  else
    add_result "FAIL  proxy saw the traffic [$((mid - before)) plain requests, $((after - mid)) CONNECT tunnels]"
  fi
fi

# --- tls: the scenario over a TLS front, self-signed CA through SSL_CERT_FILE -----------------------

if wanted tls; then
  ensure_tls
  echo "== the scenario over TLS (Node tls.createServer front, SSL_CERT_FILE)"
  image_run "tls: scenario over HTTPS (ruby:3.4)" ruby:3.4 "$PLATFORM" tls "$SCENARIO_SH" -e "PROOFAGE_BASE_URL=$TLS_DOCKER" -e SSL_CERT_FILE=/rt/tls/ca.pem
  scenario_runs=$((scenario_runs + 1))
fi

# --- forks over TLS ----------------------------------------------------------------------------------

if wanted_group forks; then
  ensure_tls && ensure_redis
  tls_env=(-e "PROOFAGE_BASE_URL=$TLS_DOCKER" -e SSL_CERT_FILE=/rt/tls/ca.pem)
  wanted forks-raw && { echo "== raw Process.fork loop over TLS"; bundled_run "forks: raw Process.fork loop" puma forks/raw_fork.rb forks-raw "${tls_env[@]}"; }
  wanted forks-puma && { echo "== Puma clustered, preload_app! (2 workers x 5 threads)"; bundled_run "forks: Puma clustered preload_app! 2x5" puma forks/puma.rb forks-puma "${tls_env[@]}" -e PUMA_MODE=cluster; }
  wanted forks-pumafork && { echo "== Puma fork_worker"; bundled_run "forks: Puma fork_worker" puma forks/puma.rb forks-pumafork "${tls_env[@]}" -e PUMA_MODE=fork_worker; }
  wanted forks-unicorn && { echo "== Unicorn (2 workers)"; bundled_run "forks: Unicorn 2 workers" unicorn forks/unicorn.rb forks-unicorn "${tls_env[@]}"; }
  wanted forks-resque && { echo "== Resque (a fork per job)"; ensure_redis; bundled_run "forks: Resque, fork per job" resque forks/resque.rb forks-resque "${tls_env[@]}"; }
  wanted forks-sidekiq && { echo "== Sidekiq (5 threads)"; ensure_redis; bundled_run "forks: Sidekiq 5 threads" sidekiq forks/sidekiq.rb forks-sidekiq "${tls_env[@]}"; }
fi

# --- threads and errors on MRI, JRuby and TruffleRuby --------------------------------------------------

for spec in "ruby:3.4:mri3.4" "jruby:10:jruby" "ghcr.io/graalvm/truffleruby-community:latest:truffleruby"; do
  image="${spec%:*}" name="${spec##*:}"
  if wanted threads; then
    echo "== threads: 50 x 20 on one client ($name)"
    image_run "threads 50x20 on $name" "$image" "$PLATFORM" "threads-$name" 'ruby /src/runtimes/threads.rb'
  fi
  if wanted errors; then
    echo "== errors: never-sent classification ($name)"
    image_run "errors: never-sent classification on $name" "$image" "$PLATFORM" "errors-$name" 'ruby /src/runtimes/errors.rb'
  fi
done

if wanted fibers; then
  echo "== fibers: async with the fiber scheduler"
  bundled_run "fibers: async scheduler, one shared client" fibers fibers.rb fibers
fi

# --- frameworks ----------------------------------------------------------------------------------------

if wanted_group frameworks; then
  for spec in rails71:frameworks/rails.rb rails72:frameworks/rails.rb rails80:frameworks/rails.rb rails81:frameworks/rails.rb \
    sinatra3:frameworks/sinatra.rb sinatra4:frameworks/sinatra.rb hanami:frameworks/hanami.rb rackup2:frameworks/rackup.rb rackup3:frameworks/rackup.rb; do
    gemfile="${spec%%:*}" script="${spec#*:}"
    wanted "frameworks-$gemfile" || continue
    echo "== framework recipes: $gemfile"
    bundled_run "frameworks: $gemfile" "$gemfile" "$script" "frameworks-$gemfile"
  done
fi

# --- faraday ------------------------------------------------------------------------------------------

if wanted faraday; then
  for adapter in net_http net_http_persistent; do
    echo "== faraday ($adapter)"
    bundled_run "faraday: $adapter, query with space + / and non-ASCII" faraday faraday_scenario.rb "faraday-$adapter" -e "FARADAY_ADAPTER=$adapter"
    scenario_runs=$((scenario_runs + 0))
  done
fi

# --- the stand-in's log -----------------------------------------------------------------------------------

echo "== stand-in log"
curl -s "http://127.0.0.1:$PORT/__log" >"$WORK/log.json"
node -e '
  const log = require(process.argv[1]); const runs = Number(process.argv[2]);
  const isReplay = (e) => e.verdict === "replayed request";
  const refused = log.filter((e) => e.verdict !== "accepted" && !String(e.verdict).startsWith("injected"));
  const replays = refused.filter(isReplay);
  const wrongSecret = refused.filter((e) => !isReplay(e));
  const stray = wrongSecret.filter((e) => e.verdict !== "X-HMAC-Signature does not match");
  const wrongUa = log.filter((e) => !String(e.userAgent).startsWith("ProofAge-Ruby/") || !/(^| )ruby\/[0-9]/.test(String(e.sdk)));
  console.log(`${log.length} requests, ${wrongSecret.length} refused (expected ${runs}: one wrong-secret request per scenario run), ${replays.length} replays resent by design, ${stray.length} refused for another reason, ${wrongUa.length} without the Ruby SDK headers`);
  process.exit(wrongSecret.length === runs && stray.length === 0 && wrongUa.length === 0 ? 0 : 1);
' "$WORK/log.json" "$scenario_runs"
if [[ $? == 0 ]]; then add_result "PASS  stand-in log: only the deliberate refusals, every request carries ProofAge-Ruby/ and ruby/"; else add_result "FAIL  stand-in log: only the deliberate refusals"; fi

# A selected name that matched no target (a typo, a renamed group) must not pass silently.
for t in ${SELECTED[@]+"${SELECTED[@]}"}; do
  found=0
  for m in ${MATCHED[@]+"${MATCHED[@]}"}; do [[ "$m" == "$t" ]] && found=1; done
  [[ $found == 0 ]] && add_result "FAIL  no target matches \"$t\""
done

echo
printf '%s\n' "${results[@]}"
for r in "${results[@]}"; do [[ "$r" == FAIL* ]] && exit 1; done
exit 0
