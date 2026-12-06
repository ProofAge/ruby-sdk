#!/usr/bin/env bash
# Refuses a release tag that does not match lib/proofage/version.rb or the newest CHANGELOG
# heading, that still says Unreleased, or that rubygems.org already has (a published gem
# version can never be replaced).
#
#   scripts/check-release.sh v0.1.0
#
# PROOFAGE_RUBYGEMS_API overrides https://rubygems.org (for tests).
set -euo pipefail

tag="${1:-}"
if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "usage: $0 vX.Y.Z" >&2
  exit 2
fi
version="${tag#v}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

declared="$(sed -n 's/^ *VERSION = "\(.*\)"$/\1/p' "$root/lib/proofage/version.rb")"
if [[ "$declared" != "$version" ]]; then
  echo "error: tag $tag does not match lib/proofage/version.rb ($declared)" >&2
  exit 1
fi

heading="$(grep -m1 '^## \[' "$root/CHANGELOG.md" || true)"
changelog="$(printf '%s\n' "$heading" | sed -n 's/^## \[\([0-9][0-9.]*\)\].*/\1/p')"
if [[ "$changelog" != "$version" ]]; then
  echo "error: the newest CHANGELOG.md heading is [$changelog], not [$version]" >&2
  exit 1
fi

if [[ "$heading" == *Unreleased* ]]; then
  echo "error: the CHANGELOG.md heading for $version still says Unreleased: put the release date there" >&2
  exit 1
fi

api="${PROOFAGE_RUBYGEMS_API:-https://rubygems.org}"
body="$(mktemp)"
trap 'rm -f "$body"' EXIT
status="$(curl -s -o "$body" -w '%{http_code}' --max-time 20 "$api/api/v1/versions/proofage.json" || true)"
case "$status" in
  200)
    if grep -Eq "\"number\" *: *\"$version\"" "$body"; then
      echo "error: proofage $version is already published on $api; take the next version" >&2
      exit 1
    fi
    ;;
  404) ;; # the gem itself is not published yet
  *)
    echo "error: could not ask $api whether proofage $version exists (HTTP $status)" >&2
    exit 1
    ;;
esac

echo "ok: $tag matches lib/proofage/version.rb and CHANGELOG.md and is not published yet"
