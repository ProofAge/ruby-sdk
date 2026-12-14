# frozen_string_literal: true

# Refreshes the bundled API spec (openapi.json) and vendors the ProofAge SDK standard
# (test/sdk-standard/), or checks that both are current (--check, run weekly in CI).
#
#   ruby scripts/sync.rb            sync both
#   ruby scripts/sync.rb --check    print every difference and exit 1 if there is one
#
#   PROOFAGE_OPENAPI_SRC    URL or path of the spec (default https://docs.proofage.net/openapi.json)
#   PROOFAGE_STANDARD_SRC   directory of a local checkout of ProofAge/sdk-standard (default: GitHub)
#
# Standard library only, so it runs without a bundle.

require "digest"
require "fileutils"
require "json"
require "net/http"
require "open3"
require "uri"

module ProofAgeSync
  ROOT = File.expand_path("..", __dir__)
  STANDARD_TAG = "v1"
  STANDARD_RAW = "https://raw.githubusercontent.com/ProofAge/sdk-standard"
  STANDARD_GIT = "https://github.com/ProofAge/sdk-standard.git"
  SPEC_URL = "https://docs.proofage.net/openapi.json"
  STANDARD_DIR = File.join(ROOT, "test", "sdk-standard")
  SPEC_PATH = File.join(ROOT, "openapi.json")
  VENDORED_DIRS = %w[fixtures schemas shared].freeze
  MANIFEST_PATH_PATTERN = %r{\A(?:fixtures|schemas|shared)/[A-Za-z0-9._-]+\z}
  URL_PATTERN = %r{\Ahttps?://}i

  module_function

  # The bytes at +source+, a URL or a path.
  def read(source)
    if source.match?(URL_PATTERN)
      response = Net::HTTP.get_response(URI(source))
      raise "could not fetch #{source}: HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
      response.body.b
    else
      File.binread(source)
    end
  end

  def join(source, path)
    source.match?(URL_PATTERN) ? "#{source.chomp("/")}/#{path}" : File.join(source, path)
  end

  # The spec bytes at +source+, checked to be JSON; nothing is written.
  def fetch_spec(source)
    body = read(source)
    JSON.parse(body.dup.force_encoding(Encoding::UTF_8))
    body
  end

  def sync_spec(source, destination)
    File.binwrite(destination, fetch_spec(source))
    destination
  end

  # Validates a manifest and returns its parsed form; raises ArgumentError on anything that
  # could write outside the vendored directories.
  def parse_manifest(bytes)
    manifest = JSON.parse(bytes.dup.force_encoding(Encoding::UTF_8))
    raise ArgumentError, "the manifest is not a JSON object" unless manifest.is_a?(Hash)
    unless manifest["standard"] == "1"
      raise ArgumentError, "this SDK vendors standard 1, the manifest says #{manifest["standard"].inspect}"
    end
    files = manifest["files"]
    raise ArgumentError, "the manifest has no files" unless files.is_a?(Hash) && !files.empty?
    files.each do |path, entry|
      unless path.is_a?(String) && path.match?(MANIFEST_PATH_PATTERN) && !File.basename(path).match?(/\A\.+\z/)
        raise ArgumentError, "the manifest names a path outside #{VENDORED_DIRS.join(", ")}: #{path.inspect}"
      end
      unless entry.is_a?(Hash) && entry["sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
        raise ArgumentError, "the manifest has no sha256 for #{path}"
      end
      kinds = entry["kinds"]
      valid_kinds = kinds.nil? || (kinds.is_a?(Array) && kinds.all? { |kind| kind.is_a?(String) && !kind.empty? })
      unless valid_kinds
        raise ArgumentError, "the manifest's kinds for #{path} must be an array of non-empty strings"
      end
    end
    manifest
  end

  # Reads manifest.json and every file it lists from +source+ (a directory or a URL prefix),
  # verifying each sha256, and writes nothing.
  #
  # @return [Hash{String => String}] relative path => bytes, manifest.json included
  def fetch_standard(source)
    manifest_bytes = read(join(source, "manifest.json"))
    manifest = parse_manifest(manifest_bytes)
    contents = manifest["files"].to_h do |path, entry|
      bytes = read(join(source, path))
      actual = Digest::SHA256.hexdigest(bytes)
      raise ArgumentError, "#{path}: sha256 #{actual} does not match the manifest's #{entry["sha256"]}" unless actual == entry["sha256"]
      [path, bytes]
    end
    contents["manifest.json"] = manifest_bytes
    contents
  end

  # Writes fetched files under +destination+; files under fixtures/, schemas/ and shared/ that
  # the manifest does not list are removed.
  #
  # @return [Array<String>] the paths written, relative to +destination+
  def write_standard(contents, destination)
    VENDORED_DIRS.each do |dir|
      Dir.glob(File.join(destination, dir, "*")).each do |existing|
        relative = existing.delete_prefix("#{destination}/")
        File.delete(existing) if File.file?(existing) && !contents.key?(relative)
      end
    end
    contents.each do |path, bytes|
      target = File.join(destination, path)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, bytes)
    end
    contents.keys.sort
  end

  # Fetches (verifying every sha256 before anything is written) and writes.
  def sync_standard(source, destination)
    write_standard(fetch_standard(source), destination)
  end

  # The highest +v<N>+ tag of a `git ls-remote --tags --refs` listing, by number; nil when
  # there is none. Tags such as v1.1 or nightly are ignored.
  def latest_standard_tag(ls_remote)
    numbers = ls_remote.to_s.each_line.filter_map do |line|
      match = line.strip.match(%r{\Arefs/tags/v([0-9]+)\z}) || line.strip.match(%r{\s+refs/tags/v([0-9]+)\z})
      match && match[1].to_i
    end
    numbers.empty? ? nil : "v#{numbers.max}"
  end

  # @return [Array<String>] a description of each difference of the spec; empty when none
  def check_spec(spec_source:, spec_path: SPEC_PATH)
    (read(spec_source) == File.binread(spec_path)) ? [] : ["openapi.json differs from #{spec_source}"]
  end

  # @return [Array<String>] a description of each difference of the standard; empty when none
  def check_standard(standard_source: nil, latest_tag: nil, standard_dir: STANDARD_DIR)
    differences = []
    if standard_source
      vendored = File.binread(File.join(standard_dir, "manifest.json"))
      unless read(join(standard_source, "manifest.json")) == vendored
        differences << "test/sdk-standard/manifest.json differs from #{join(standard_source, "manifest.json")}"
      end
    end
    if latest_tag && latest_tag != STANDARD_TAG
      differences << "the standard has a newer tag (#{latest_tag}); this SDK vendors #{STANDARD_TAG}"
    end
    differences
  end

  # @return [Array<String>] a description of each difference; empty when none
  def check(spec_source:, standard_source: nil, latest_tag: nil, spec_path: SPEC_PATH, standard_dir: STANDARD_DIR)
    check_spec(spec_source: spec_source, spec_path: spec_path) +
      check_standard(standard_source: standard_source, latest_tag: latest_tag, standard_dir: standard_dir)
  end

  def spec_source
    value = ENV["PROOFAGE_OPENAPI_SRC"].to_s
    value.empty? ? SPEC_URL : value
  end

  def local_standard_source
    value = ENV["PROOFAGE_STANDARD_SRC"].to_s
    value.empty? ? nil : value
  end

  def remote_latest_tag
    out, err, status = Open3.capture3("git", "ls-remote", "--tags", "--refs", STANDARD_GIT, "v*")
    raise "git ls-remote #{STANDARD_GIT} failed (#{err.lines.last.to_s.strip})" unless status.success?
    latest_standard_tag(out)
  end

  # Fetches and verifies the spec and the standard first; only then writes either, so a failed
  # fetch leaves the tree untouched.
  def run_sync(spec_source: self.spec_source, spec_path: SPEC_PATH, standard_source: nil, standard_dir: STANDARD_DIR)
    standard_source ||= local_standard_source || "#{STANDARD_RAW}/#{STANDARD_TAG}"
    spec = fetch_spec(spec_source)
    standard = fetch_standard(standard_source)
    File.binwrite(spec_path, spec)
    puts "openapi.json refreshed from #{spec_source}"
    written = write_standard(standard, standard_dir)
    puts "standard #{STANDARD_TAG}: #{written.size} files vendored from #{standard_source}"
  end

  # Compares the spec first and reports it, then the standard; a failure to reach either is one
  # line, not a backtrace.
  #
  # @return [Integer] the exit status
  def run_check(spec_path: SPEC_PATH, standard_dir: STANDARD_DIR)
    lines = guarded("could not compare the spec with #{spec_source}") do
      check_spec(spec_source: spec_source, spec_path: spec_path)
    end
    lines += guarded("could not compare the standard") do
      source = local_standard_source
      tag = nil
      if source.nil?
        tag = remote_latest_tag
        if tag.nil?
          puts "no released standard tag yet: nothing to compare the vendored standard with"
        else
          source = "#{STANDARD_RAW}/#{tag}"
        end
      end
      check_standard(standard_source: source, latest_tag: tag, standard_dir: standard_dir)
    end
    lines.each { |line| puts line }
    lines.empty? ? 0 : 1
  end

  def guarded(prefix)
    yield
  rescue => e
    ["#{prefix}: #{e.message.lines.first.to_s.strip}"]
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.include?("--check")
    exit ProofAgeSync.run_check
  else
    begin
      ProofAgeSync.run_sync
    rescue ArgumentError, RuntimeError, SystemCallError, SocketError, JSON::ParserError => e
      abort e.message
    end
  end
end
