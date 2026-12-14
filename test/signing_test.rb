# frozen_string_literal: true

require "test_helper"

# The golden vectors are run by StandardTest (test/standard_test.rb).
class SigningTest < Minitest::Test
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
