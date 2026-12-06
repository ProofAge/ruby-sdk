# frozen_string_literal: true

require "test_helper"
require "base64"

# The golden vectors are shared by every ProofAge SDK and by the API's own test suite.
class SigningTest < Minitest::Test
  EXPECTED_VERSION = 1

  def setup
    assert_equal EXPECTED_VERSION, vectors["version"],
      "hmac-vectors.json changed version: review the vector changes and update EXPECTED_VERSION"
  end

  def secret
    vectors["secret"]
  end

  def normalized_query(raw)
    return "" if raw.nil?
    ProofAge::Signing.query_string(URI.decode_www_form(raw).to_h)
  end

  def file_hashes(files)
    files.map do |file|
      content = file["content_base64"].unpack1("m")
      digest = ProofAge::Signing.sha256_hex(content)
      assert_equal file["sha256"], digest, "sha256 of #{file["filename"]}"
      digest
    end
  end

  def test_json_vectors
    vectors["json"].each do |vector|
      canonical = ProofAge::Signing.canonical_json(
        vector["method"], vector["path"], normalized_query(vector["query"]), vector["body"], ""
      )
      assert_bytes_equal vector["canonical"], canonical, vector["name"]
      assert_equal vector["expected"], ProofAge::Signing.hmac_hex(secret, canonical), vector["name"]
    end
  end

  def test_multipart_vectors
    vectors["multipart"].each do |vector|
      canonical = ProofAge::Signing.canonical_multipart(
        vector["method"], vector["path"], "", vector["fields"], file_hashes(vector["files"]), ""
      )
      assert_bytes_equal vector["canonical"], canonical, vector["name"]
      assert_equal vector["expected"], ProofAge::Signing.hmac_hex(secret, canonical), vector["name"]
    end
  end

  def test_timestamped_vectors
    refute_empty vectors["timestamped"]
    vectors["timestamped"].each do |vector|
      timestamp = vector["timestamp"].to_s
      canonical = case vector["form"]
      when "json"
        ProofAge::Signing.canonical_json(
          vector["method"], vector["path"], normalized_query(vector["query"]), vector["body"], timestamp
        )
      when "multipart"
        ProofAge::Signing.canonical_multipart(
          vector["method"], vector["path"], "", vector["fields"], file_hashes(vector["files"]), timestamp
        )
      else
        flunk "unknown form #{vector["form"].inspect}"
      end
      assert_bytes_equal vector["canonical"], canonical, vector["name"]
      assert_equal vector["expected"], ProofAge::Signing.hmac_hex(secret, canonical), vector["name"]
    end
  end

  def test_webhook_vectors
    vectors["webhook"].each do |vector|
      timestamp = vector["timestamp"]
      assert_equal vector["expected"], ProofAge::Webhook.sign(vector["payload"], secret_key: secret, timestamp: timestamp),
        vector["name"]
      verify = ->(signature) do
        ProofAge::Webhook.verify_signature!(
          raw_body: vector["payload"], signature: signature, timestamp: timestamp.to_s, auth_client: "pk",
          api_key: "pk", secret_key: secret, now: timestamp
        )
      end
      assert verify.call(vector["expected"]), "#{vector["name"]}: raw-body signature refused"
      next unless vector["expected_canonical"]

      assert verify.call(vector["expected_canonical"]), "#{vector["name"]}: canonical signature refused"
      canonical = ProofAge::CanonicalJSON.canonicalize(vector["payload"])
      refute_nil canonical
      refute_equal vector["payload"].b, canonical
    end
  end

  def test_raw_url_encode_matches_php_rawurlencode
    assert_equal "a%20b%2Bc%2Fd~-_.", ProofAge::Signing.raw_url_encode("a b+c/d~-_.")
    assert_equal "%C3%A9", ProofAge::Signing.raw_url_encode("é")
    assert_equal "%2A%27%28%29%21", ProofAge::Signing.raw_url_encode("*'()!")
    assert_equal "%FF", ProofAge::Signing.raw_url_encode("\xFF".b)
  end

  def test_query_string_sorts_by_bytes_and_drops_empty_values
    query = ProofAge::Signing.query_string("status" => "approved,declined", :limit => 5, "cursor" => nil, "x" => "", "B" => "1")
    assert_equal "B=1&limit=5&status=approved%2Cdeclined", query
    assert_equal "", ProofAge::Signing.query_string(nil)
    assert_equal "", ProofAge::Signing.query_string("a" => nil)
  end

  def test_json_body_drops_nil_and_sends_nothing_for_an_empty_object
    assert_nil ProofAge::Signing.encode_json_body(nil)
    assert_nil ProofAge::Signing.encode_json_body({})
    assert_nil ProofAge::Signing.encode_json_body({a: nil})
    assert_equal '{"a":1,"b":{"c":[1,2]}}', ProofAge::Signing.encode_json_body({a: 1, b: {c: [1, 2]}, d: nil})
  end

  def test_json_body_keeps_html_slash_and_unicode_raw
    body = ProofAge::Signing.encode_json_body({s: "a/b <>&  é"})
    assert_equal "{\"s\":\"a/b <>&  é\"}", body
  end

  def test_json_body_retags_binary_utf8_and_refuses_the_rest
    binary = "café".b
    assert_equal '{"s":"café"}', ProofAge::Signing.encode_json_body({s: binary})
    assert_raises(ArgumentError) { ProofAge::Signing.encode_json_body({s: "\xFF\xFE".b}) }
    assert_raises(ArgumentError) { ProofAge::Signing.encode_json_body({s: "\xFF"}) }
    assert_raises(ArgumentError) { ProofAge::Signing.encode_json_body({s: Float::NAN}) }
    assert_raises(ArgumentError) { ProofAge::Signing.encode_json_body({s: [Float::INFINITY]}) }
    assert_equal '{"s":"é"}', ProofAge::Signing.encode_json_body({s: "é".encode("ISO-8859-1")})
  end

  def test_multipart_canonical_handles_booleans_floats_and_nesting
    canonical = ProofAge::Signing.canonical_multipart(
      "post", "/v1/x", "", {"b" => true, "a" => {"z" => 1, "y" => [false, 2.5, 3.0]}, "n" => nil}, [], "10"
    )
    assert_bytes_equal "10.POST/v1/x\na%5By%5D%5B0%5D=0&a%5By%5D%5B1%5D=2.5&a%5By%5D%5B2%5D=3&a%5Bz%5D=1&b=1\n", canonical
  end
end
