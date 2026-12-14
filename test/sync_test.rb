# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "digest"
require "json"
require_relative "../scripts/sync"

class SyncTest < Minitest::Test
  # Builds a small standard under +root+ and returns its manifest as a Hash.
  def build_standard(root, files, standard: "1", hashes: {})
    entries = {}
    files.each do |path, content|
      FileUtils.mkdir_p(File.dirname(File.join(root, path)))
      File.binwrite(File.join(root, path), content)
      entries[path] = {"sha256" => hashes.fetch(path) { Digest::SHA256.hexdigest(content) }}
    end
    manifest = {"standard" => standard, "files" => entries}
    File.binwrite(File.join(root, "manifest.json"), JSON.pretty_generate(manifest))
    manifest
  end

  def with_dirs
    Dir.mktmpdir do |tmp|
      source = File.join(tmp, "source")
      destination = File.join(tmp, "destination")
      FileUtils.mkdir_p([source, destination])
      yield source, destination
    end
  end

  def listing(destination)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: destination).select { |p| File.file?(File.join(destination, p)) }.sort
  end

  def test_sync_copies_the_listed_files_byte_for_byte
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{\"x\":1}\r\n", "schemas/a.schema.json" => "{}", "shared/p.md" => "one\r\ntwo\n"})
      written = ProofAgeSync.sync_standard(source, destination)
      assert_equal %w[fixtures/a.json manifest.json schemas/a.schema.json shared/p.md], listing(destination)
      assert_equal "one\r\ntwo\n".b, File.binread(File.join(destination, "shared/p.md"))
      assert_equal File.binread(File.join(source, "manifest.json")), File.binread(File.join(destination, "manifest.json"))
      assert_equal listing(destination).sort, written.sort
    end
  end

  def test_sync_refuses_a_file_whose_hash_differs_and_writes_nothing
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}", "shared/p.md" => "text"}, hashes: {"shared/p.md" => "0" * 64})
      assert_raises(ArgumentError) { ProofAgeSync.sync_standard(source, destination) }
      assert_empty listing(destination)
    end
  end

  def test_sync_refuses_a_path_outside_fixtures_and_shared
    ["../x.json", "/etc/x", "fixtures/sub/x.json", "other/x.json", "fixtures/..", "fixtures/."].each do |path|
      with_dirs do |source, destination|
        manifest = {"standard" => "1", "files" => {path => {"sha256" => "0" * 64}}}
        File.binwrite(File.join(source, "manifest.json"), JSON.generate(manifest))
        assert_raises(ArgumentError, path) { ProofAgeSync.sync_standard(source, destination) }
        assert_empty listing(destination), path
        refute File.exist?(File.join(File.dirname(destination), "x.json")), path
      end
    end
  end

  def test_sync_refuses_another_standard_version
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}"}, standard: "2")
      assert_raises(ArgumentError) { ProofAgeSync.sync_standard(source, destination) }
      assert_empty listing(destination)
    end
  end

  def test_sync_removes_a_vendored_file_the_manifest_dropped
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}", "fixtures/b.json" => "{}"})
      ProofAgeSync.sync_standard(source, destination)
      FileUtils.rm_f(File.join(source, "fixtures/b.json"))
      build_standard(source, {"fixtures/a.json" => "{}"})
      File.binwrite(File.join(destination, "README.local"), "mine")
      ProofAgeSync.sync_standard(source, destination)
      assert_equal %w[README.local fixtures/a.json manifest.json], listing(destination)
    end
  end

  def test_check_reports_a_changed_spec_and_a_changed_manifest
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}"})
      ProofAgeSync.sync_standard(source, destination)
      spec_live = File.join(source, "openapi.json")
      spec_local = File.join(destination, "openapi.json")
      File.binwrite(spec_live, "{\"a\":1}")
      File.binwrite(spec_local, "{\"a\":2}")
      build_standard(source, {"fixtures/a.json" => "{}", "fixtures/c.json" => "[]"})
      differences = ProofAgeSync.check(spec_source: spec_live, standard_source: source, spec_path: spec_local, standard_dir: destination)
      assert_equal 2, differences.size, differences.inspect
      assert(differences.any? { |d| d.include?("openapi.json") })
      assert(differences.any? { |d| d.include?("manifest.json") })
    end
  end

  def test_check_is_empty_when_nothing_differs
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}"})
      ProofAgeSync.sync_standard(source, destination)
      spec = File.join(source, "openapi.json")
      File.binwrite(spec, "{}")
      assert_empty ProofAgeSync.check(spec_source: spec, standard_source: source, spec_path: spec, standard_dir: destination, latest_tag: "v1")
      assert_empty ProofAgeSync.check(spec_source: spec, standard_source: nil, spec_path: spec, standard_dir: destination, latest_tag: nil)
    end
  end

  def test_check_reports_a_newer_standard_tag
    with_dirs do |source, destination|
      build_standard(source, {"fixtures/a.json" => "{}"})
      ProofAgeSync.sync_standard(source, destination)
      spec = File.join(source, "openapi.json")
      File.binwrite(spec, "{}")
      differences = ProofAgeSync.check(spec_source: spec, standard_source: source, spec_path: spec, standard_dir: destination, latest_tag: "v2")
      assert_equal 1, differences.size
      assert_includes differences.first, "v2"
    end
  end

  def test_latest_standard_tag_is_the_highest_number
    lines = <<~OUT
      aaaa\trefs/tags/v1
      bbbb\trefs/tags/v2
      cccc\trefs/tags/v10
      dddd\trefs/tags/v1.1
      eeee\trefs/tags/nightly
      ffff\trefs/tags/v9
      0000\trefs/tags/v10^{}
    OUT
    assert_equal "v10", ProofAgeSync.latest_standard_tag(lines)
    assert_nil ProofAgeSync.latest_standard_tag("")
    assert_nil ProofAgeSync.latest_standard_tag("aaaa\trefs/tags/nightly\n")
  end
end
