# frozen_string_literal: true

source "https://rubygems.org"

gemspec

# Development tools. Gemfile.lock is committed so CI resolves the same versions as the
# developer (a floating linter makes CI fail on code that passed locally).
group :development, :test do
  gem "minitest", "~> 5.25"
  gem "rack", "~> 3.1"
  gem "rake", "~> 13.0"
end

# Used by the tests only; never a dependency of the gem.
group :test do
  gem "activesupport"
  gem "faraday", "~> 2.0"
  gem "faraday-net_http_persistent", "~> 2.0"
end

group :lint do
  gem "standard", "~> 1.0"
  # parallel 2.3 (pulled in by rubocop) needs Ruby 3.3; the lockfile must resolve on the 3.2 floor.
  gem "parallel", "< 2.3"
end
