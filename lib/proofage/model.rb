# frozen_string_literal: true

require "time"

module ProofAge
  # Base class of the response objects. A class declares its fields with {.field}; each gets a
  # reader. Unknown fields the API adds later are kept (read them with {#[]} or {#to_h}),
  # never an error: a new API field must not break an older SDK.
  #
  #   verification.status          # => "approved"
  #   verification.created_at      # => a Time
  #   verification[:status]        # the value as received, by any key
  #   verification.to_h            # the Hash as received, with String keys
  class Model
    # @api private
    def self.fields
      @fields ||= superclass.respond_to?(:fields) ? superclass.fields.dup : {}
    end

    # Declares a field and its reader.
    #
    # @param name [Symbol] the key in the API's JSON
    # @param type [nil, :time, Class, Array<Class>] +:time+ parses an ISO 8601 String into a
    #   Time (a value that does not parse is returned as the String received); a Model class
    #   wraps an object; +[Klass]+ wraps each element of an array
    def self.field(name, type = nil)
      fields[name.to_sym] = type
      key = name.to_s
      define_method(name) { read(key, type) }
    end

    # @param data [Hash] the decoded JSON object (String keys)
    def initialize(data = {})
      @data = data.is_a?(Hash) ? data : {}
      @cache = {}
    end

    # The value as received for any key, declared or not.
    def [](key)
      @data[key.to_s]
    end

    # @return [Object, nil] like +Hash#dig+, with String keys (a Symbol first key is accepted)
    def dig(key, *rest)
      @data.dig(key.to_s, *rest)
    end

    # The Hash as received (String keys, nested Hashes and Arrays).
    def to_h
      @data
    end

    def ==(other)
      other.class == self.class && other.to_h == @data
    end
    alias_method :eql?, :==

    def hash
      [self.class, @data].hash
    end

    def inspect
      shown = self.class.fields.keys.map { |name| "#{name}=#{public_send(name).inspect}" }
      "#<#{self.class.name} #{shown.join(" ")}>"
    end
    alias_method :to_s, :inspect

    private

    def read(key, type)
      value = @data[key]
      return value if value.nil? || type.nil?
      return @cache[key] if @cache.key?(key)
      @cache[key] = convert(value, type)
    end

    def convert(value, type)
      if type == :time
        return value unless value.is_a?(String)
        begin
          Time.iso8601(value)
        rescue ArgumentError
          value
        end
      elsif type.is_a?(Array)
        if value.is_a?(Array)
          value.map { |item| item.is_a?(Hash) ? type.first.new(item) : item }
        else
          value
        end
      else
        value.is_a?(Hash) ? type.new(value) : value
      end
    end
  end
end
