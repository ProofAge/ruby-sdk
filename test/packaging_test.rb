# frozen_string_literal: true

require "test_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require "rubygems/package"

class PackagingTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def spec
    @spec ||= Dir.chdir(ROOT) { Gem::Specification.load(File.join(ROOT, "proofage.gemspec")) }
  end

  def test_the_gem_has_no_runtime_dependency_and_no_extension
    assert_empty spec.runtime_dependencies
    assert_empty spec.extensions
    assert_equal ">= 3.2", spec.required_ruby_version.to_s
    refute_match(/add_(runtime_)?dependency/, File.read(File.join(ROOT, "proofage.gemspec")))
    assert_equal ["lib"], spec.require_paths
  end

  def test_the_metadata_is_complete
    %w[rubygems_mfa_required source_code_uri changelog_uri documentation_uri homepage_uri].each do |key|
      assert spec.metadata[key], "metadata #{key}"
    end
    assert_equal "true", spec.metadata["rubygems_mfa_required"]
    assert_equal "MIT", spec.license
    assert_equal ProofAge::VERSION, spec.version.to_s
  end

  def test_the_gem_contains_the_library_and_the_docs_and_nothing_else
    expected = Dir.chdir(ROOT) { Dir["lib/**/*.rb"] } + %w[openapi.json AGENTS.md README.md CHANGELOG.md LICENSE]
    assert_equal expected.sort, spec.files.sort
    spec.files.each do |file|
      assert File.file?(File.join(ROOT, file)), "#{file} is listed but missing"
      refute_match(%r{\A(test|runtimes|scripts|docs|\.github)/|\.env|\.gem\z}, file)
    end
    assert_includes spec.files, "lib/proofage.rb"
    assert_includes spec.files, "lib/proofage/adapters/faraday.rb"
  end

  def test_gem_build_warns_about_nothing_and_the_built_gem_has_the_same_files
    Dir.mktmpdir do |dir|
      output = File.join(dir, "proofage.gem")
      out, status = without_bundler do
        Open3.capture2e(RbConfig.ruby, "-S", "gem", "build", "proofage.gemspec", "--output", output, chdir: ROOT)
      end
      assert status.success?, out
      refute_match(/warning/i, out)
      names = Gem::Package.new(output).spec.files.sort
      assert_equal spec.files.sort, names
    end
  end

  def test_the_version_equals_the_newest_changelog_heading
    heading = File.readlines(File.join(ROOT, "CHANGELOG.md")).find { |line| line.start_with?("## [") }
    assert_equal ProofAge::VERSION, heading[/\A## \[([0-9.]+)\]/, 1]
  end

  def test_the_changelog_announces_the_ruby_33_floor
    assert_match(/2027-03-31.*Ruby 3\.3/m, File.read(File.join(ROOT, "CHANGELOG.md")))
  end

  def test_the_gitignore_keeps_secrets_and_build_output_out
    ignored = File.read(File.join(ROOT, ".gitignore")).lines.map(&:strip)
    [".env", "*.gem", "pkg/", "/vendor/"].each { |entry| assert_includes ignored, entry }
  end

  def test_every_ruby_file_has_the_frozen_string_literal_magic_comment
    files = Dir[File.join(ROOT, "{lib,test}/**/*.rb"), File.join(ROOT, "Rakefile"), File.join(ROOT, "Gemfile"), File.join(ROOT, "proofage.gemspec")]
    refute_empty files
    files.each do |file|
      assert_equal "# frozen_string_literal: true", File.foreach(file).first.chomp, file
    end
  end

  def test_requiring_the_library_loads_neither_faraday_nor_the_faraday_adapter
    out, status = without_bundler do
      Open3.capture2e(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e",
        'require "proofage"; abort("faraday loaded") if defined?(Faraday) || defined?(ProofAge::Adapters::Faraday); puts :ok')
    end
    assert status.success?, out
    assert_equal "ok", out.strip
  end

  def test_the_release_script_agrees_with_a_matching_unpublished_version
    skip "scripts/check-release.sh is bash; it runs in the Linux release job and on maintainers' machines" if Gem.win_platform?
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new do
      loop do
        client = server.accept
        client.gets
        while (line = client.gets) && line != "\r\n"; end
        client.write("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        client.close
      end
    rescue IOError
      nil
    end
    script = File.join(ROOT, "scripts", "check-release.sh")
    env = {"PROOFAGE_RUBYGEMS_API" => "http://127.0.0.1:#{server.addr[1]}"}
    out, status = Open3.capture2e(env, script, "v#{ProofAge::VERSION}")
    if File.read(File.join(ROOT, "CHANGELOG.md")).include?("## [#{ProofAge::VERSION}] - Unreleased")
      refute status.success?, "the changelog heading still says Unreleased: #{out}"
      assert_includes out, "Unreleased"
    else
      # The release commit has dated the heading: the script must now accept the unpublished version.
      assert status.success?, out
      assert_includes out, "is not published yet"
    end
    out, status = Open3.capture2e(env, script, "v9.9.9")
    refute status.success?
    assert_includes out, "does not match"
    _, status = Open3.capture2e(env, script, "latest")
    assert_equal 2, status.exitstatus
  ensure
    server&.close
    thread&.kill
  end
end
