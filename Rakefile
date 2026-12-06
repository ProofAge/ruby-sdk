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

desc "Refresh openapi.json from https://docs.proofage.net/openapi.json, or from PROOFAGE_OPENAPI_SRC (a URL or a path)"
task :sync_spec do
  require "net/http"
  require "uri"
  require "json"
  source = ENV["PROOFAGE_OPENAPI_SRC"].to_s.empty? ? "https://docs.proofage.net/openapi.json" : ENV["PROOFAGE_OPENAPI_SRC"]
  body = if source.match?(%r{\Ahttps?://}i)
    response = Net::HTTP.get_response(URI(source))
    abort "could not fetch #{source}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
    response.body
  else
    File.binread(source)
  end
  JSON.parse(body)
  File.binwrite(File.expand_path("openapi.json", __dir__), body)
  puts "openapi.json refreshed from #{source}"
end

task default: [:test, :standard]
