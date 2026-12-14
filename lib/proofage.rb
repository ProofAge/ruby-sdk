# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "securerandom"
require "time"
require "uri"

# The official Ruby SDK for the ProofAge identity and age verification API.
#
#   require "proofage"
#
#   client = ProofAge::Client.new            # PROOFAGE_API_KEY / PROOFAGE_SECRET_KEY
#   created = client.verifications.create(external_id: "order-42")
#   created.url                              # send the person to this hosted page
#
# In a Rails initializer, configure once and share one client:
#
#   ProofAge.configure do |c|
#     c.api_key = Rails.application.credentials.dig(:proofage, :api_key)
#     c.secret_key = Rails.application.credentials.dig(:proofage, :secret_key)
#   end
#   ProofAge.client.verifications.create(external_id: order.id.to_s)
module ProofAge
end

require_relative "proofage/version"
require_relative "proofage/errors"
require_relative "proofage/http"
require_relative "proofage/http/net_http_adapter"
require_relative "proofage/signing"
require_relative "proofage/canonical_json"
require_relative "proofage/multipart"
require_relative "proofage/identification"
require_relative "proofage/model"
require_relative "proofage/facts"
require_relative "proofage/types"
require_relative "proofage/configuration"
require_relative "proofage/transport"
require_relative "proofage/resources/workspace"
require_relative "proofage/resources/verifications"
require_relative "proofage/resources/webhook_subscriptions"
require_relative "proofage/client"
require_relative "proofage/webhook"
require_relative "proofage/webhook_app"

module ProofAge
  @lock = Mutex.new
  @configuration = Configuration.new
  @client = nil

  class << self
    # The global settings: the source of {.client} and the default keys of the webhook helpers.
    #
    # @return [Configuration]
    attr_reader :configuration

    # Stores the settings and drops the memoised {.client}.
    #
    #   ProofAge.configure do |c|
    #     c.api_key = "pk_live_..."
    #     c.secret_key = "sk_live_..."
    #   end
    #
    # @yieldparam configuration [Configuration]
    # @return [Configuration]
    def configure
      @lock.synchronize do
        yield @configuration
        @client = nil
        @configuration
      end
    end

    # One {Client} built from {.configuration}, memoised under a Mutex and shared by every
    # thread. A change through {.configure} builds a new one.
    #
    # @return [Client]
    def client
      @lock.synchronize { @client ||= Client.new(**@configuration.client_options) }
    end

    # Forgets the configuration and the memoised client. For tests.
    def reset!
      @lock.synchronize do
        @configuration = Configuration.new
        @client = nil
      end
      nil
    end

    # The first 8 characters of an API key, for inspect output.
    #
    # @api private
    def describe_api_key(api_key)
      return "nil" if api_key.nil?
      text = api_key.to_s
      (text.length > 8) ? "#{text[0, 8]}..." : text
    end
  end
end
