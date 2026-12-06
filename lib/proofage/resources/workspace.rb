# frozen_string_literal: true

module ProofAge
  module Resources
    # Reads the workspace the keys belong to.
    class Workspace
      # @api private
      def initialize(transport)
        @transport = transport
      end

      # Returns the workspace (GET /v1/workspace): its flow, mode, age threshold, redirect and
      # webhook settings.
      #
      # @return [WorkspaceInfo]
      def get
        WorkspaceInfo.new(@transport.run(@transport.json_call("GET", "workspace")))
      end

      # Returns the current consent text (GET /v1/consent). Accept it for a verification with
      # {Verifications#accept_consent}, passing +id+ and +text_sha256+.
      #
      # @return [ConsentInfo]
      def consent
        ConsentInfo.new(@transport.run(@transport.json_call("GET", "consent")))
      end
    end
  end
end
