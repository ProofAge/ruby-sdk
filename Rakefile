# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test" << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
  t.warning = true
end

desc "Run the contract test only"
Rake::TestTask.new(:contract) do |t|
  t.libs << "test" << "lib"
  t.test_files = FileList["test/contract_test.rb"]
  t.warning = true
end

desc "Run standard (the linter)"
task :standard do
  sh "bundle", "exec", "standardrb"
end

desc "Refresh openapi.json (PROOFAGE_OPENAPI_SRC) and vendor the SDK standard (PROOFAGE_STANDARD_SRC)"
task :sync_spec do
  require_relative "scripts/sync"
  ProofAgeSync.run_sync
rescue ArgumentError, RuntimeError, SystemCallError, SocketError, JSON::ParserError => e
  abort e.message
end

desc "Print every difference between the bundled spec and standard and the live ones; fail if any"
task :drift do
  require_relative "scripts/sync"
  abort "drift found" unless ProofAgeSync.run_check.zero?
rescue ArgumentError, RuntimeError, SystemCallError, SocketError => e
  abort e.message
end

desc "Regenerate lib/proofage/facts.rb from openapi.json (x-proofage)"
task :generate_facts do
  require_relative "scripts/generate_facts"
  File.binwrite(ProofAgeFacts::TARGET, ProofAgeFacts.render(JSON.parse(File.binread(ProofAgeFacts::SPEC_PATH).force_encoding("UTF-8"))))
  puts "lib/proofage/facts.rb generated"
end

task default: [:test, :standard]

desc "Live check against a real TEST workspace (keys in .env; needs cloudflared). Never run in CI."
task :live do
  Bundler.with_unbundled_env do
    gemfile = File.expand_path("test/live/Gemfile", __dir__)
    sh({"BUNDLE_GEMFILE" => gemfile}, "bundle install --quiet && bundle exec ruby test/live/live_check.rb")
  end
end
