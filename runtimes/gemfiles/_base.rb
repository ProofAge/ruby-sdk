# frozen_string_literal: true

# Included by every runtimes Gemfile: the SDK comes from the unpacked, built .gem (never from the
# source tree), and the harness gems live only in these Gemfiles, never in the gemspec or the
# root Gemfile.
source "https://rubygems.org"

gem "proofage", path: ENV.fetch("PROOFAGE_GEM_DIR")
