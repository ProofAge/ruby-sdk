# frozen_string_literal: true

require_relative "lib/proofage/version"

Gem::Specification.new do |spec|
  spec.name = "proofage"
  spec.version = ProofAge::VERSION
  spec.authors = ["ProofAge"]
  spec.email = ["support@proofage.net"]

  spec.summary = "Official Ruby SDK for the ProofAge identity and age verification API"
  spec.description = "A Ruby client for the ProofAge API with HMAC request signing, webhook signature " \
    "verification (a mountable Rack app and framework-agnostic helpers), retries that never duplicate " \
    "work, and clock-skew and replay handling. No runtime dependencies."
  spec.homepage = "https://proofage.net"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.2"

  spec.metadata = {
    "homepage_uri" => spec.homepage,
    "source_code_uri" => "https://github.com/ProofAge/ruby-sdk",
    "changelog_uri" => "https://github.com/ProofAge/ruby-sdk/blob/main/CHANGELOG.md",
    "documentation_uri" => "https://docs.proofage.net/integration/server-sdks/ruby",
    "bug_tracker_uri" => "https://github.com/ProofAge/ruby-sdk/issues",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir["lib/**/*.rb"] + %w[openapi.json AGENTS.md README.md CHANGELOG.md LICENSE]
  spec.require_paths = ["lib"]
end
