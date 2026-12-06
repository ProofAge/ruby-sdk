# frozen_string_literal: true

require "securerandom"

module ProofAge
  # Builds the multipart/form-data body of a media upload once per call, so every attempt of
  # that call sends the same bytes (each attempt only re-signs with a new timestamp).
  #
  # @api private
  module Multipart
    CRLF = "\r\n"
    HEIC_BRANDS = %w[heic heix hevc hevx heim heis mif1 msf1].freeze
    private_constant :CRLF, :HEIC_BRANDS

    module_function

    # Reads an upload source into one binary String.
    #
    # - an IO (anything with +read+: File, StringIO, Tempfile, ActionDispatch::Http::UploadedFile)
    #   is rewound when it can be, switched to binmode and read once;
    # - a Pathname is read with +File.binread+;
    # - a String is taken as the bytes of the file, never as a path.
    #
    # @raise [ArgumentError] for any other object
    def read_file(file)
      if file.is_a?(String)
        file.b
      elsif defined?(::Pathname) && file.is_a?(::Pathname)
        File.binread(file.to_s)
      elsif file.respond_to?(:read)
        rewind(file)
        file.binmode if file.respond_to?(:binmode)
        (file.read || "").b
      else
        raise ArgumentError, "file: must be an IO, a Pathname or a String of bytes (got #{file.class}); " \
          "a String is bytes, never a path: pass Pathname.new(path) or File.open(path, \"rb\")"
      end
    end

    def rewind(io)
      io.rewind if io.respond_to?(:rewind)
    rescue IOError, SystemCallError
      nil
    end

    # The filename sent in Content-Disposition when the caller gave none.
    def default_filename(file)
      name = if file.respond_to?(:original_filename)
        file.original_filename
      elsif defined?(::Pathname) && file.is_a?(::Pathname)
        file.basename.to_s
      elsif !file.is_a?(String) && file.respond_to?(:path) && file.path
        File.basename(file.path.to_s)
      end
      (name.nil? || name.to_s.empty?) ? "upload.bin" : name.to_s
    end

    # The content type the caller's object carries (an UploadedFile), if any.
    def default_content_type(file)
      return nil unless file.respond_to?(:content_type)
      value = file.content_type
      (value.is_a?(String) && !value.empty?) ? value : nil
    end

    # Guesses an image or PDF type from the first bytes.
    def sniff_content_type(bytes)
      head = bytes.byteslice(0, 16).to_s.b
      if head.start_with?("\xFF\xD8\xFF".b)
        "image/jpeg"
      elsif head.start_with?("\x89PNG\r\n\x1A\n".b)
        "image/png"
      elsif head.start_with?("RIFF".b) && head.byteslice(8, 4) == "WEBP".b
        "image/webp"
      elsif head.byteslice(4, 4) == "ftyp".b && HEIC_BRANDS.include?(head.byteslice(8, 4).to_s)
        "image/heic"
      elsif head.start_with?("%PDF-".b)
        "application/pdf"
      else
        "application/octet-stream"
      end
    end

    # A filename for Content-Disposition: quotes, backslashes and line breaks become "_" and
    # every non-ASCII byte is percent-encoded. The filename is not signed (only the file's
    # hash is).
    def safe_filename(name)
      name.to_s.b.gsub(/["\\\r\n]/n, "_").gsub(/[^\x20-\x7E]/n) { |char| format("%%%02X", char.ord) }
    end

    def safe_header_value(value)
      value.to_s.b.gsub(/[\r\n]/n, "_")
    end

    # @param fields [Hash{String => String}] flat text fields (nil values already removed)
    # @return [Array(String, String)] the binary body and the Content-Type header value
    def build(fields, filename, content_type, file_bytes)
      boundary = SecureRandom.hex(16)
      body = String.new(encoding: Encoding::BINARY)
      fields.keys.sort_by(&:b).each do |name|
        body << "--#{boundary}#{CRLF}".b
        body << "Content-Disposition: form-data; name=\"#{safe_filename(name)}\"#{CRLF}#{CRLF}".b
        body << fields[name].to_s.b << CRLF.b
      end
      body << "--#{boundary}#{CRLF}".b
      body << "Content-Disposition: form-data; name=\"file\"; filename=\"#{safe_filename(filename)}\"#{CRLF}".b
      body << "Content-Type: ".b << safe_header_value(content_type) << CRLF.b << CRLF.b
      body << file_bytes << CRLF.b
      body << "--#{boundary}--#{CRLF}".b
      [body, "multipart/form-data; boundary=#{boundary}"]
    end
  end
end
