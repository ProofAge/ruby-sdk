# frozen_string_literal: true

module ProofAge
  # Re-encodes a JSON document the way +JSON.stringify(JSON.parse(x))+ does, which is what
  # the webhook sender's canonical form comes to (PHP's JSON_UNESCAPED_SLASHES |
  # JSON_UNESCAPED_UNICODE, except for U+2028 and U+2029). A line-by-line port of the Go SDK's
  # +signature/canonicaljson.go+:
  #
  # - whitespace outside strings is removed;
  # - object key order and duplicate keys are kept as written;
  # - strings are decoded and written again: quote and backslash escaped, \b \f \n \r \t as
  #   such, other control characters as \u00xx (lower-case hex), everything else (slash,
  #   non-ASCII, U+2028) as raw UTF-8; a lone surrogate escape stays escaped;
  # - numbers, true, false and null are copied as written.
  #
  # It answers nil when the input is not valid JSON, not valid UTF-8, or nested deeper than 64
  # levels (real payloads are under 6). The scanner is iterative, with an explicit stack,
  # because it runs on unauthenticated input before the signature is known good.
  #
  # @api private
  module CanonicalJSON
    MAX_DEPTH = 64

    ESCAPES = {
      0x22 => '\\"', 0x5C => "\\\\", 0x08 => "\\b", 0x0C => "\\f", 0x0A => "\\n", 0x0D => "\\r", 0x09 => "\\t"
    }.freeze
    SIMPLE_ESCAPES = {
      0x22 => 0x22, 0x5C => 0x5C, 0x2F => 0x2F, 0x62 => 0x08, 0x66 => 0x0C, 0x6E => 0x0A, 0x72 => 0x0D, 0x74 => 0x09
    }.freeze
    private_constant :ESCAPES, :SIMPLE_ESCAPES

    module_function

    # @param doc [String] the JSON document (any encoding; taken as bytes)
    # @return [String, nil] the canonical form (binary), or nil when there is none
    def canonicalize(doc)
      bytes = doc.b
      return nil unless bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      Scanner.new(bytes).run
    end

    # @api private
    class Scanner
      def initialize(src)
        @src = src.bytes
        @size = @src.size
        @pos = 0
        @out = String.new(encoding: Encoding::BINARY)
      end

      def run
        stack = []
        skip_space
        loop do
          opened = value(stack)
          return nil if opened.nil?
          next if opened

          # A value is complete: close containers and move to the next member.
          loop do
            if stack.empty?
              skip_space
              return (@pos == @size) ? @out : nil
            end
            skip_space
            return nil if @pos >= @size
            top = stack.last
            byte = @src[@pos]
            if byte == 0x2C # ,
              @pos += 1
              @out << ","
              skip_space
              return nil if top == 0x7B && !key
              break
            end
            if (top == 0x7B && byte == 0x7D) || (top == 0x5B && byte == 0x5D)
              @pos += 1
              @out << byte.chr
              stack.pop
              next
            end
            return nil
          end
        end
      end

      private

      def skip_space
        @pos += 1 while @pos < @size && [0x20, 0x09, 0x0A, 0x0D].include?(@src[@pos])
      end

      # Reads an object key and its colon, then the space before the member's value.
      def key
        return false if @pos >= @size || @src[@pos] != 0x22 || !string
        skip_space
        return false if @pos >= @size || @src[@pos] != 0x3A
        @pos += 1
        @out << ":"
        skip_space
        true
      end

      # Reads one value. Returns false for a complete scalar or empty container, true when a
      # non-empty container was opened (its opener written and, for an object, its first key
      # read), and nil on an error.
      def value(stack)
        return nil if @pos >= @size
        byte = @src[@pos]
        case byte
        when 0x7B, 0x5B # { [
          closer = (byte == 0x7B) ? 0x7D : 0x5D
          return nil if stack.size >= MAX_DEPTH
          @pos += 1
          @out << byte.chr
          skip_space
          if @pos < @size && @src[@pos] == closer
            @pos += 1
            @out << closer.chr
            return false
          end
          stack << byte
          return nil if byte == 0x7B && !key
          true
        when 0x22
          string ? false : nil
        when 0x2D, 0x30..0x39
          number ? false : nil
        when 0x74 then literal("true") ? false : nil
        when 0x66 then literal("false") ? false : nil
        when 0x6E then literal("null") ? false : nil
        end
      end

      def literal(word)
        stop = @pos + word.bytesize
        return false if stop > @size || @src[@pos, word.bytesize] != word.bytes
        @pos = stop
        @out << word
        true
      end

      # Copies a JSON number as written, after checking the JSON grammar.
      def number
        start = @pos
        @pos += 1 if @src[@pos] == 0x2D
        return false if @pos >= @size
        if @src[@pos] == 0x30
          @pos += 1
        elsif @src[@pos].between?(0x31, 0x39)
          digits
        else
          return false
        end
        if @pos < @size && @src[@pos] == 0x2E
          @pos += 1
          return false if digits.zero?
        end
        if @pos < @size && [0x65, 0x45].include?(@src[@pos])
          @pos += 1
          @pos += 1 if @pos < @size && [0x2B, 0x2D].include?(@src[@pos])
          return false if digits.zero?
        end
        @out << @src[start...@pos].pack("C*")
        true
      end

      def digits
        count = 0
        while @pos < @size && @src[@pos].between?(0x30, 0x39)
          @pos += 1
          count += 1
        end
        count
      end

      def hex4
        return nil if @pos + 4 > @size
        value = 0
        @src[@pos, 4].each do |byte|
          digit = case byte
          when 0x30..0x39 then byte - 0x30
          when 0x61..0x66 then byte - 0x61 + 10
          when 0x41..0x46 then byte - 0x41 + 10
          else return nil
          end
          value = (value << 4) | digit
        end
        @pos += 4
        value
      end

      # Reads a string at @pos (on the opening quote) and writes its canonical form.
      def string
        @pos += 1
        @out << '"'
        loop do
          return false if @pos >= @size
          byte = @src[@pos]
          if byte == 0x22
            @pos += 1
            @out << '"'
            return true
          elsif byte < 0x20
            return false
          elsif byte == 0x5C
            @pos += 1
            return false if @pos >= @size
            esc = @src[@pos]
            @pos += 1
            if SIMPLE_ESCAPES.key?(esc)
              write_codepoint(SIMPLE_ESCAPES[esc])
            elsif esc == 0x75 # u
              code = hex4
              return false if code.nil?
              if code.between?(0xD800, 0xDBFF)
                # A high surrogate pairs with a following \uDC00-\uDFFF escape.
                if @pos + 6 <= @size && @src[@pos] == 0x5C && @src[@pos + 1] == 0x75
                  save = @pos
                  @pos += 2
                  low = hex4
                  if low && low.between?(0xDC00, 0xDFFF)
                    write_codepoint(0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00))
                    next
                  end
                  @pos = save
                end
                write_lone_surrogate(code)
              elsif code.between?(0xDC00, 0xDFFF)
                write_lone_surrogate(code)
              else
                write_codepoint(code)
              end
            else
              return false
            end
          else
            # Copy the raw byte; the whole document was checked as UTF-8.
            @out << byte.chr
            @pos += 1
          end
        end
      end

      def write_lone_surrogate(code)
        @out << "\\u" << code.to_s(16)
      end

      def write_codepoint(code)
        if ESCAPES.key?(code)
          @out << ESCAPES[code]
        elsif code < 0x20
          @out << format("\\u%04x", code)
        else
          @out << [code].pack("U").b
        end
      end
    end
    private_constant :Scanner
  end
end
