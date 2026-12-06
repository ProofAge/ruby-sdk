# frozen_string_literal: true

require "openssl"

module ProofAge
  # Pure functions that build and sign the canonical request, exactly as the API verifies it
  # (app/Support/Api/CanonicalRequest.php). They touch no network and no global state.
  module Signing
    UNRESERVED = /[^A-Za-z0-9\-_.~]/n
    private_constant :UNRESERVED

    module_function

    # PHP's +rawurlencode+: RFC 3986 percent-encoding that leaves only A-Z a-z 0-9 - _ . ~
    # bare. A space is %20 and the hex digits are upper case. The input is taken as bytes.
    #
    # @param value [#to_s]
    # @return [String] US-ASCII
    def raw_url_encode(value)
      value.to_s.b.gsub(UNRESERVED) { |char| format("%%%02X", char.ord) }.force_encoding(Encoding::US_ASCII)
    end

    # The query string exactly as the API signs it (Symfony's normalised form): keys sorted
    # by bytes, keys and values encoded with {raw_url_encode}, pairs with a nil or empty value
    # dropped. Returns "" when nothing is left. The client sends this same string.
    #
    # @param params [Hash, nil]
    # @return [String]
    def query_string(params)
      return "" if params.nil? || params.empty?
      pairs = {}
      params.each do |key, value|
        next if value.nil?
        text = value.to_s
        next if text.empty?
        pairs[key.to_s.b] = text
      end
      pairs.keys.sort.map { |key| "#{raw_url_encode(key)}=#{raw_url_encode(pairs[key])}" }.join("&")
    end

    # The hex HMAC-SHA256 of +message+ under +secret+.
    def hmac_hex(secret, message)
      OpenSSL::HMAC.hexdigest("SHA256", secret, message)
    end

    # The hex SHA-256 of +data+.
    def sha256_hex(data)
      OpenSSL::Digest::SHA256.hexdigest(data)
    end

    # Returns a lambda that signs a message under +secret+. The key lives only in the closure,
    # so no object that holds the lambda can show it through inspect, to_h, YAML or Marshal.
    #
    # @return [#call]
    def signer(secret)
      key = secret.to_s.b.freeze
      ->(message) { hmac_hex(key, message) }
    end

    # The string a JSON or body-less request is signed over:
    # +{timestamp}.METHOD/v1/path?query<raw body>+. With an empty timestamp, the legacy form
    # without the "{timestamp}." prefix.
    #
    # @return [String] binary
    def canonical_json(method, path, normalized_query, body, timestamp)
      out = timestamp_prefix(timestamp)
      out << target(method, path, normalized_query)
      out << body.to_s.b
    end

    # The string a multipart (file) request is signed over:
    # +{timestamp}.METHOD/v1/path?query \n fields \n file hashes+, where +fields+ is PHP's
    # +http_build_query(ksort_recursive($fields), '', '&', PHP_QUERY_RFC3986)+ and the hashes
    # are the hex SHA-256 digests of the uploaded files, sorted and comma-joined.
    #
    # @return [String] binary
    def canonical_multipart(method, path, normalized_query, fields, file_hashes, timestamp)
      out = timestamp_prefix(timestamp)
      out << target(method, path, normalized_query)
      out << "\n".b << build_query(fields || {}).b << "\n".b << file_hashes.sort.join(",").b
    end

    def timestamp_prefix(timestamp)
      text = timestamp.to_s
      text.empty? ? String.new(encoding: Encoding::BINARY) : "#{text}.".b
    end

    def target(method, path, normalized_query)
      out = "#{method.to_s.upcase(:ascii)}#{path}".b
      out << "?".b << normalized_query.to_s.b unless normalized_query.to_s.empty?
      out
    end

    def build_query(fields)
      parts = []
      sorted_keys(fields).each { |key| walk(raw_url_encode(key), fields[key], parts) }
      parts.join("&")
    end

    def sorted_keys(hash)
      hash.keys.sort_by { |key| key.to_s.b }
    end

    def walk(prefix, value, parts)
      case value
      when nil
        nil
      when Hash
        sorted_keys(value).each { |key| walk("#{prefix}%5B#{raw_url_encode(key)}%5D", value[key], parts) }
      when Array
        value.each_with_index { |item, index| walk("#{prefix}%5B#{index}%5D", item, parts) }
      else
        parts << "#{prefix}=#{raw_url_encode(scalar_string(value))}"
      end
    end

    # The string PHP would make of a scalar.
    def scalar_string(value)
      case value
      when true then "1"
      when false then "0"
      when Float then float_string(value)
      else value.to_s
      end
    end

    def float_string(value)
      return value.to_s unless value.finite?
      return value.to_i.to_s if value == value.floor && value.abs < 1e15
      text = value.to_s
      return text unless text.include?("e")
      format("%.20f", value).sub(/0+\z/, "").sub(/\.\z/, "")
    end

    # Encodes request parameters as the JSON body that is signed and sent: nil values at the
    # top level are dropped, an empty result sends no body. +JSON.generate+ is used directly,
    # never +to_json+ (ActiveSupport's version would escape <, > and &).
    #
    # @return [String, nil] a UTF-8 String, or nil for no body
    # @raise [ArgumentError] for a String that is not valid UTF-8, a NaN or an infinite Float
    def encode_json_body(params)
      return nil if params.nil?
      cleaned = params.is_a?(Hash) ? params.reject { |_, value| value.nil? } : params
      return nil if cleaned.is_a?(Hash) && cleaned.empty?
      text = JSON.generate(normalize_json(cleaned))
      (text == "{}") ? nil : text
    rescue JSON::GeneratorError, JSON::NestingError, EncodingError => e
      raise ArgumentError, "the request body cannot be encoded as JSON: #{e.message}"
    end

    # Deep-walks a value before JSON.generate: Hash keys become Strings; a BINARY String that
    # holds valid UTF-8 (Rack values are BINARY) is re-tagged as UTF-8; other encodings are
    # converted; a String that is not valid UTF-8, a NaN and an infinite Float raise.
    def normalize_json(value)
      case value
      when Hash
        value.each_with_object({}) { |(key, item), out| out[json_key(key)] = normalize_json(item) }
      when Array
        value.map { |item| normalize_json(item) }
      when String
        normalize_string(value)
      when Symbol
        normalize_string(value.name)
      when Float
        raise ArgumentError, "the request body holds a NaN or an infinite number" unless value.finite?
        value
      else
        value
      end
    end

    def json_key(key)
      key.is_a?(String) ? normalize_string(key) : normalize_string(key.to_s)
    end

    def normalize_string(text)
      encoding = text.encoding
      if encoding == Encoding::UTF_8
        raise ArgumentError, "the request body holds a String that is not valid UTF-8" unless text.valid_encoding?
        text
      elsif encoding == Encoding::BINARY
        copy = text.dup.force_encoding(Encoding::UTF_8)
        raise ArgumentError, "the request body holds a String that is not valid UTF-8" unless copy.valid_encoding?
        copy
      else
        begin
          text.encode(Encoding::UTF_8)
        rescue EncodingError
          raise ArgumentError, "the request body holds a String that is not valid UTF-8"
        end
      end
    end
  end
end
