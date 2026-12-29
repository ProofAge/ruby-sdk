# frozen_string_literal: true

require "securerandom"

module ProofAge
  module Resources
    # Creates and manages verifications. Every method that takes an ID raises ArgumentError
    # before anything is sent when it is nil, empty, or a +.+ or +..+ path segment.
    class Verifications
      # @api private
      def initialize(transport)
        @transport = transport
      end

      # Creates a verification (POST /v1/verifications) and returns it with the hosted session
      # +url+ to send the person to. It sends an +Idempotency-Key+ (a fresh UUID unless
      # +idempotency_key:+ is given), so the call is retried on a 5xx, a timeout or a dropped
      # connection without creating a second verification. Pass your own key to make a call you
      # repeat yourself (after a crash, from a queue) create at most one resource: the same key
      # and request within 24 hours returns the first response.
      #
      # A refusal raises an {APIError}: +402+ {PaymentRequiredError}, +422+ {ValidationError},
      # and, only when +reference_verification_id+ is sent, +404+
      # REFERENCE_VERIFICATION_NOT_FOUND, +422+ REFERENCE_NOT_APPROVED, REFERENCE_NOT_SUPPORTED or
      # REFERENCE_UNAVAILABLE, and +429+ REAUTH_RATE_LIMITED.
      #
      # @param callback_url [String, nil] where the person is sent after the verification (at most 2048 characters)
      # @param external_id [String, nil] your own reference (at most 255 characters); {#list} can filter on it
      # @param external_metadata [Hash, nil] returned on the verification and in webhooks
      # @param metadata [Hash, nil] free-form data kept with the verification
      # @param reference_verification_id [String, nil] makes the session a face re-verification:
      #   the ID of an approved, document-based verification of the same workspace. The person
      #   takes a selfie only, it is compared with the face of that verification and decided on
      #   the spot. Not billed, and taken in the hosted page the returned URL opens. The response
      #   and the webhooks carry a +reauth+ object.
      # @param expected_details [Hash, nil] the name and date of birth you expect, compared with the
      #   ID document: +first_name+ with +last_name+, or +full_name+; +date_of_birth+ (YYYY-MM-DD)
      #   alone or with either. Identity (KYC) workspaces only. A refusal raises 401
      #   MISSING_SIGNATURE (the SDK always signs) or a {ValidationError}.
      # @param idempotency_key [String, nil] 1 to 255 printable ASCII characters (0x21 to 0x7E)
      # @return [CreatedVerification]
      def create(callback_url: nil, external_id: nil, external_metadata: nil, metadata: nil,
        reference_verification_id: nil, expected_details: nil, idempotency_key: nil)
        body = {
          callback_url: callback_url, external_id: external_id, external_metadata: external_metadata,
          metadata: metadata, reference_verification_id: reference_verification_id,
          expected_details: expected_details
        }
        call = @transport.json_call("POST", "verifications", body: body,
          idempotency_key: idempotency_key || SecureRandom.uuid)
        CreatedVerification.new(@transport.run(call))
      end

      # Returns a page of the workspace's verifications, newest first (GET /v1/verifications),
      # each in the shape {#get} returns. Page with +next_cursor+ of the previous page, which is
      # nil on the last page, and send the same filters with the cursor.
      #
      # @param status [String, Array<String>, nil] one or more statuses, sent comma-separated.
      #   Use the {VerificationStatus} constants other than +DOCUMENTS_REQUIRED+.
      # @param external_id [String, nil] an exact, case-sensitive match (at most 255 characters)
      # @param limit [Integer, nil] 1 to 100; the API defaults to 20
      # @param cursor [String, nil] the +next_cursor+ of the previous page
      # @return [VerificationList]
      def list(status: nil, external_id: nil, limit: nil, cursor: nil)
        statuses = status.nil? ? nil : Array(status).join(",")
        query = {status: statuses, external_id: external_id, limit: limit, cursor: cursor}
        VerificationList.new(@transport.run(@transport.json_call("GET", "verifications", query: query)))
      end

      # Walks every verification the filters match, following +next_cursor+ until it is nil (or
      # empty). A page is fetched only when the previous one is used up, and an API error is
      # raised from the iteration. A +next_cursor+ the walk has already seen, the starting
      # +cursor+ included, raises a {Error} instead of looping for ever. Every iteration of the
      # returned Enumerator starts again from the first page (or from +cursor+). Takes the
      # keywords of {#list}; +limit+ is the page size, not a total.
      #
      #   client.verifications.each(status: "approved") { |verification| ... }
      #   client.verifications.each.first(3)        # an Enumerator without a block
      #
      # @yieldparam verification [Verification]
      # @return [nil, Enumerator<Verification>] nil with a block, else an Enumerator
      def each(status: nil, external_id: nil, limit: nil, cursor: nil)
        return enum_for(:each, status: status, external_id: external_id, limit: limit, cursor: cursor) unless block_given?

        seen = Set.new
        seen << cursor unless cursor.nil?
        loop do
          page = list(status: status, external_id: external_id, limit: limit, cursor: cursor)
          page.data.to_a.each { |verification| yield verification }
          cursor = page.next_cursor
          break if cursor.nil? || cursor.to_s.empty?
          raise Error, "proofage: the API returned the next_cursor #{cursor.inspect} a second time; stopping the walk" if seen.include?(cursor)
          seen << cursor
        end
        nil
      end

      # Returns one verification (GET /v1/verifications/{id}).
      #
      # @return [Verification]
      def get(id)
        Verification.new(@transport.run(@transport.json_call("GET", "verifications/#{verification_id(id)}")))
      end

      # Records that the person accepted the consent text (POST /v1/verifications/{id}/consent).
      # +consent_version_id+ and +text_sha256+ come from {Workspace#consent} (+id+ and
      # +text_sha256+). Consent must be accepted before media is uploaded. Custom capture flows
      # only.
      #
      # @param consent_version_id [Integer]
      # @param text_sha256 [String] 64 hex characters
      # @return [AcceptConsentResult]
      def accept_consent(id, consent_version_id:, text_sha256:)
        body = {consent_version_id: consent_version_id, text_sha256: text_sha256}
        call = @transport.json_call("POST", "verifications/#{verification_id(id)}/consent", body: body)
        AcceptConsentResult.new(@transport.run(call))
      end

      # Uploads one image (POST /v1/verifications/{id}/media, multipart). Consent must be
      # accepted first. A document upload needs +side+ and +document+.
      #
      # The API answers 200 with an empty body, so this returns nil. A rejected image raises a
      # {ValidationError} whose +code+ says why, such as +FACE_NOT_FOUND+ (which also proves the
      # multipart signature was accepted).
      #
      # **A String is bytes, never a path.** +file:+ takes an IO (anything with +read+: File,
      # StringIO, Tempfile, ActionDispatch::Http::UploadedFile), a +Pathname+ (read with
      # +File.binread+), or a String of the file's bytes. An IO is rewound when it can be,
      # switched to binmode and read once, fully, into memory: the file has to be hashed for
      # the signature and may be sent more than once.
      #
      # @param file [IO, Pathname, String] the image bytes (10 MB at most; documents need at
      #   least 200 px on each edge)
      # @param type [String] a {MediaType} value: selfie or document
      # @param side [String, nil] a {DocumentSide} value; required for a document
      # @param document [String, nil] a {DocumentType} value; required for a document
      # @param filename [String, nil] sent with the multipart part; default the File or Pathname
      #   basename, the UploadedFile's +original_filename+, else +upload.bin+
      # @param content_type [String, nil] of the part; default the UploadedFile's, else detected
      #   from the first bytes (JPEG, PNG, WebP, HEIC, PDF), else +application/octet-stream+
      # @return [nil]
      def upload_media(id, file:, type:, side: nil, document: nil, filename: nil, content_type: nil)
        segment = verification_id(id)
        fields = {}
        {"type" => type, "side" => side, "document" => document}.each do |name, value|
          next if value.nil?
          unless value.is_a?(String)
            raise ArgumentError, "#{name}: must be a String (use the ProofAge constants), got #{value.class}"
          end
          fields[name] = value unless value.empty?
        end
        raise ArgumentError, "type: is required (ProofAge::MediaType::SELFIE or DOCUMENT)" unless fields.key?("type")

        bytes = Multipart.read_file(file)
        name = filename || Multipart.default_filename(file)
        mime = content_type || Multipart.default_content_type(file) || Multipart.sniff_content_type(bytes)
        body, form_type = Multipart.build(fields, name, mime, bytes)
        call = Transport::Call.new(
          method: "POST", endpoint: "verifications/#{segment}/media", query: "", body: body,
          content_type: form_type, multipart: true, fields: fields, file_hashes: [Signing.sha256_hex(bytes)],
          accept: "application/json"
        )
        @transport.run(call, expect: :none)
        nil
      end

      # Submits the uploaded media for processing (POST /v1/verifications/{id}/submit). The API
      # answers 200 with an empty body, so this returns nil; missing media raises a
      # {ValidationError} with code +MISSING_REQUIRED_MEDIA+.
      #
      # @return [nil]
      def submit(id)
        @transport.run(@transport.json_call("POST", "verifications/#{verification_id(id)}/submit"), expect: :none)
        nil
      end

      # Returns the data read from the document and the verification's media
      # (GET /v1/verifications/{id}/document). After an erasure its fields are nil and its
      # media have no URL.
      #
      # @return [VerificationDocument]
      def document(id)
        call = @transport.json_call("GET", "verifications/#{verification_id(id)}/document")
        VerificationDocument.new(@transport.run(call))
      end

      # Downloads one media file belonging to the verification
      # (GET /v1/verifications/{id}/media/{media}), under the same key and signature as every
      # other call. +media_id+ is +MediaItem#id+ from {#document}; check that the item's +url+
      # is not nil first, because nil means the media has been purged or is past its retention
      # window. Media that does not belong to the verification, or is no longer available,
      # raises a {NotFoundError} with code +MEDIA_NOT_FOUND+.
      #
      # Without a block the whole body is returned as a binary String. With a block the chunks
      # are yielded as they arrive, nothing is buffered, and the method returns nil; if the
      # block raises (or +break+s out), the connection is closed, never reused. An HTTP status
      # is never retried (a download usually runs from a queue whose own backoff owns the wait).
      # +timeout+ bounds each wait for a chunk.
      #
      # @yieldparam chunk [String] a binary String
      # @return [String, nil]
      def download_media(id, media_id, &block)
        @transport.download(media_endpoint(id, media_id), &block)
      end

      # Downloads one media file to +path+ without holding it in memory. It writes a temporary
      # file in the same directory and renames it into place after a complete 2xx download, so
      # a failure never leaves a partial file at +path+.
      #
      # @return [String] +path+
      def download_media_to(id, media_id, path)
        endpoint = media_endpoint(id, media_id)
        target = path.to_s
        directory = File.dirname(target)
        temp = File.join(directory, ".proofage-download-#{SecureRandom.hex(8)}")
        done = false
        begin
          File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o600) do |file|
            @transport.download(endpoint) { |chunk| file.write(chunk) }
          end
          File.rename(temp, target)
          done = true
        ensure
          File.delete(temp) if !done && File.exist?(temp)
        end
        target
      end

      # Returns the age estimation of the verification (GET /v1/verifications/{id}/estimation).
      #
      # @return [AgeEstimation]
      def estimation(id)
        AgeEstimation.new(@transport.run(@transport.json_call("GET", "verifications/#{verification_id(id)}/estimation")))
      end

      # Blocks the verification's face for future duplicate (AML) checks
      # (POST /v1/verifications/{id}/blocked-face; the API answers 204 No Content, so this
      # returns nil).
      #
      # Pass +reason_code+ whenever a person made the decision: it is what blocklist reporting
      # counts, and the ProofAge consoles require it.
      #
      # @param reason_code [String, nil] a {BlockFaceReasonCode} value
      # @param reason [String, nil] free-text detail, truncated to 1000 characters rather than rejected
      # @return [nil]
      def block_face(id, reason_code: nil, reason: nil)
        call = @transport.json_call("POST", "verifications/#{verification_id(id)}/blocked-face",
          body: {reason_code: reason_code, reason: reason})
        @transport.run(call, expect: :none)
        nil
      end

      # Irreversibly erases the verification's personal data
      # (DELETE /v1/verifications/{id}/personal-data): images, recordings, document fields,
      # analysis results and device data. The status, reason, dates and the fact of the erasure
      # stay; the returned verification carries an +erasure+ block, and {#document} then reads
      # nil fields and media without a URL. No webhook is sent.
      #
      # Only approved, declined, abandoned, expired and live review verifications can be erased: any other
      # status raises a {ValidationError} with code +VERIFICATION_NOT_FINAL+, and a missing or
      # unknown reason code, or +other+ without a +reason+, one with +VALIDATION_ERROR+. Calling
      # it again on an erased verification returns the verification again.
      #
      # A {ConflictError} means try again in about 3 seconds: +VERIFICATION_PROCESSING+ (the
      # decision was made a moment ago and the pipeline is finishing) or +ERASURE_IN_PROGRESS+
      # (another erasure of it is running). The SDK does not retry it. The limit is 60 calls a
      # minute per workspace; a 429 is retried.
      #
      # @param reason_code [String] an {ErasureReasonCode} value
      # @param reason [String, nil] free-text detail, at most 1000 characters; required when
      #   +reason_code+ is +other+
      # @return [Verification]
      def erase_personal_data(id, reason_code:, reason: nil)
        call = @transport.json_call("DELETE", "verifications/#{verification_id(id)}/personal-data",
          body: {reason_code: reason_code, reason: reason})
        Verification.new(@transport.run(call))
      end

      # Finishes the verification with +status+ without a person going through the widget
      # (POST /v1/verifications/{id}/test-outcome), so the integration's handling of each
      # outcome can be tested end to end. Test workspaces only. The decision webhooks are sent
      # as for a real decision.
      #
      # Nobody reads a document in a test workspace, so in a document check +approved+,
      # +declined+ and +resubmission_requested+ fill it with made-up values, which {#document}
      # and the webhooks then carry. +review+ leaves it empty. Pass +document:+ to choose values
      # yourself; the keys you leave out stay made up.
      #
      # A live workspace raises a {PermissionDeniedError} with code +TEST_WORKSPACE_ONLY+; a
      # verification already in a final status, a {ValidationError} with code +INVALID_STATUS+.
      # It is never retried on a 5xx: the outcome may already be set.
      #
      # @param status [String] a {TestOutcome} value
      # @param reason [String, nil] a note kept with a +resubmission_requested+ outcome in the
      #   verification's history (at most 1000 characters). It is not the decision reason code.
      # @param document [Hash, nil] document values to carry, as one flat Hash (there is no
      #   +fields+ level, unlike in the {#document} answer). All keys are optional Strings:
      #   +type+ (a {DocumentType} value), +issuing_country+ and +nationality+ (ISO 3166-1
      #   alpha-2), +issuing_subdivision+ (a bare code such as +FL+), +first_name+,
      #   +middle_name+, +last_name+, +date_of_birth+, +issue_date+ and +expiry_date+
      #   (YYYY-MM-DD), +gender+ (a {DocumentGender} value), +place_of_birth+, +address+ and
      #   +document_number+. An age workspace takes only +type+, +issuing_country+,
      #   +issuing_subdivision+, +first_name+, +last_name+, +date_of_birth+ and
      #   +document_number+. Not allowed in a check that reads no document,
      #   and with +review+ only when the verification has expected details and the document would
      #   send it to review (a rehearsed mismatch).
      # @return [Verification]
      def set_test_outcome(id, status:, reason: nil, document: nil)
        call = @transport.json_call("POST", "verifications/#{verification_id(id)}/test-outcome",
          body: {status: status, reason: reason, document: document})
        Verification.new(@transport.run(call))
      end

      private

      def verification_id(id)
        Paths.id(id, "verification ID")
      end

      def media_endpoint(id, media_id)
        "verifications/#{verification_id(id)}/media/#{Paths.id(media_id, "media ID")}"
      end
    end
  end
end
