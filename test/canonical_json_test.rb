# frozen_string_literal: true

require "test_helper"
require "open3"

class CanonicalJsonTest < Minitest::Test
  def canon(text)
    ProofAge::CanonicalJSON.canonicalize(text)
  end

  def assert_canon(expected, input, message = nil)
    result = canon(input)
    refute_nil result, "#{message || input.inspect} should be valid"
    assert_equal expected.b, result.b, message || input.inspect
  end

  def test_whitespace_outside_strings_is_removed_and_inside_is_kept
    assert_canon '{"a":1,"b":[1,2,{"c":null}],"d":"x  y"}', " {\n \"a\" : 1 ,\t\"b\" : [ 1 , 2 , { \"c\" : null } ] , \"d\":\"x  y\" }\r\n "
  end

  def test_key_order_and_duplicate_keys_are_kept_as_written
    assert_canon '{"b":1,"a":2,"b":3}', '{"b":1,"a":2,"b":3}'
  end

  def test_numbers_and_literals_are_copied_as_written
    assert_canon "[1.0,1e5,-0,0.10,1E+2,-1.5e-3,true,false,null,12345678901234567890]", "[1.0, 1e5, -0, 0.10, 1E+2, -1.5e-3, true, false, null, 12345678901234567890]"
  end

  def test_string_escapes
    assert_canon '"a\\"b\\\\c"', '"a\\"b\\\\c"'
    assert_canon '"\\b\\f\\n\\r\\t"', '"\\b\\f\\n\\r\\t"'
    assert_canon '"a/b"', '"a\\/b"', "an escaped slash becomes a raw slash"
    assert_canon '"A"', '"\\u0041"'
    assert_canon '"é"', '"\\u00e9"'
    assert_canon '"é"', '"\\u00E9"'
    assert_canon "\"  \"", '"\\u2028\\u2029"', "U+2028 and U+2029 stay raw"
    assert_canon '"\\u0000\\u001f\\u0001"', '"\\u0000\\u001F\\u0001"', "control characters as lower-case \\u00xx"
    assert_canon "\"\u007f\"", '"\\u007f"'
    assert_canon '"😀"', '"\\ud83d\\ude00"', "a surrogate pair becomes raw UTF-8"
    assert_canon '"😀"', '"😀"'
    assert_canon "\"é/ \"", "\"é/ \""
  end

  def test_lone_surrogate_escapes_stay_escaped
    assert_canon '"\\ud800"', '"\\uD800"'
    assert_canon '"\\udc00"', '"\\uDC00"'
    assert_canon '"\\ud800a"', '"\\ud800a"'
    assert_canon '"\\ud83dx\\ude00"', '"\\ud83dx\\ude00"'
    assert_canon "\"\\ud83d😀\"", '"\\ud83d\\ud83d\\ude00"'
  end

  def test_empty_containers_and_scalars
    assert_canon "{}", " { } "
    assert_canon "[]", "[ ]"
    assert_canon '{"a":{},"b":[]}', '{"a": { }, "b": [ ]}'
    assert_canon "1", " 1 "
    assert_canon '"x"', ' "x" '
    assert_canon "null", "null"
  end

  def test_invalid_documents_have_no_canonical_form
    [
      "", " ", "{", "}", "[", "[1,]", "[,1]", '{"a":1,}', '{"a"}', '{"a":}', "{a:1}", "{'a':1}", "[1 2]", '{"a":1 "b":2}',
      "01", "-", "1.", ".5", "1e", "1e+", "+1", "--1", "tru", "nulll", "NaN", "Infinity", '"a', '"\\q"', '"\\u12"', '"\\u12zz"',
      "\"a\nb\"", "\"\t\"", "[1] x", '{"a":1}}', "[1]]", '{"a":1,}', "{1:2}", "[1,,2]", '"\\', '{"a":"b" "c"}'
    ].each do |text|
      assert_nil canon(text), text.inspect
    end
  end

  def test_invalid_utf8_has_no_canonical_form
    assert_nil canon("\"\xFF\"".b)
    assert_nil canon("[\"\xC3\"]".b)
    assert_canon "\"é\"", "\"é\"".b
  end

  def test_nesting_depth_is_limited_to_64
    ok = ("[" * 64) + ("]" * 64)
    assert_canon ok, ok
    assert_nil canon(("[" * 65) + ("]" * 65))
    deep_object = ('{"a":' * 64) + "1" + ("}" * 64)
    assert_canon deep_object, deep_object
    assert_nil canon(('{"a":' * 65) + "1" + ("}" * 65))
  end

  def test_a_very_deep_body_is_refused_without_exhausting_the_stack
    assert_nil canon("[" * 200_000)
    assert_nil canon(("[" * 200_000) + ("]" * 200_000))
  end

  # A differential check against the reference: JSON.stringify(JSON.parse(x)) in Node, on
  # documents without number literals that JavaScript rewrites.
  DOCUMENTS = [
    '{"verification_id":"0192a3b4","status":"approved","timestamp":"2026-09-02T09:00:00+00:00","reason":null}',
    '{ "a" : [ 1 , 2 , { "b" : "x\\/y" } ] , "c" : "\\u00e9\\u2028\\ud83d\\ude00" }',
    '{"k":"line\\nbreak\\ttab\\u0001\\u001f","e":"","u":"\\ud800 lone \\udc00"}',
    '{"nested":{"deeper":{"deepest":[[],[{}],[[1]]]}}}',
    "{\"raw\":\"é ü 日本語 😀     \u007f\"}",
    '["\\"", "\\\\", "/", "\\b\\f"]'
  ].freeze

  def test_it_matches_node_json_stringify_on_documents_javascript_does_not_rewrite
    skip "node is not installed" unless system("node", "--version", out: File::NULL, err: File::NULL)
    script = "const docs = JSON.parse(require('fs').readFileSync(0, 'utf8')); " \
             "process.stdout.write(JSON.stringify(docs.map((d) => JSON.stringify(JSON.parse(d)))));"
    out, status = Open3.capture2("node", "-e", script, stdin_data: JSON.generate(DOCUMENTS))
    assert status.success?
    expected = JSON.parse(out)
    DOCUMENTS.each_with_index do |doc, index|
      assert_equal expected[index].b, canon(doc).b, doc
    end
  end

  # The scanner runs on unauthenticated input: a generous guard against it becoming slow again
  # (it took 0.7 s of CPU for a 1 MiB body of numbers before it was sped up and capped).
  def test_the_scanner_is_fast_enough_for_the_largest_body_it_is_run_on
    body = "[" + (["1"] * 60_000).join(", ") + "]" # about 180 KB
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal "[" + (["1"] * 60_000).join(",") + "]", canon(body)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
    text = '{"a":"' + ("x" * 1_000_000) + '"}'
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal text, canon(text)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
  end
end
