# frozen_string_literal: true

module ProofAge
  # Enums are open: modules of String constants with an +ALL+ list. A value the SDK does not
  # know yet arrives as is, so compare with the constants and always handle the default case.
  # {VerificationStatus} and {Reason} are generated (see facts.rb).

  # Status helpers and the reason lookup, shared by {Verification} and {WebhookEvent}. Each is
  # false or nil for a value this SDK version does not know, and for none.
  #
  # @api private
  module StatusReading
    # Whether the status is final (+approved+, +declined+, +abandoned+, +expired+).
    def final?
      VerificationStatus.final?(status)
    end

    def approved?
      VerificationStatus.approved?(status)
    end

    def needs_resubmission?
      VerificationStatus.needs_resubmission?(status)
    end

    # What the API says about {#reason} (its outcome and scope), or nil when the reason is absent
    # or a code this SDK version does not know. {#reason} itself is always the String received.
    #
    # @return [Reason::Info, nil]
    def reason_info
      Reason.lookup(reason)
    end
  end

  # The kind of image an upload carries.
  module MediaType
    SELFIE = "selfie"
    # Needs +side+ and +document+.
    DOCUMENT = "document"
    ALL = [SELFIE, DOCUMENT].freeze
  end

  # The side of a document photographed.
  module DocumentSide
    FRONT = "front"
    BACK = "back"
    ALL = [FRONT, BACK].freeze
  end

  # The kind of identity document. In a result, +OTHER+ is a readable document that is not an
  # identity card, passport, driving licence or residence permit, such as a health insurance
  # card; it is never sent in an upload.
  module DocumentType
    ID = "id"
    DRIVER_LICENSE = "driver_license"
    PASSPORT = "passport"
    RESIDENCE_PERMIT = "residence_permit"
    OTHER = "other"
    ALL = [ID, DRIVER_LICENSE, PASSPORT, RESIDENCE_PERMIT, OTHER].freeze
  end

  # The sex a document states. +X+ means the document states that the sex is unspecified.
  module DocumentGender
    FEMALE = "F"
    MALE = "M"
    UNSPECIFIED = "X"
    ALL = [FEMALE, MALE, UNSPECIFIED].freeze
  end

  # Why a face is being blocked. Optional over the API and mandatory in the ProofAge
  # consoles, so a block sent without one cannot be told apart from an automated block when
  # the blocklist is reported on: send it whenever a person made the decision.
  module BlockFaceReasonCode
    # The selfie or document was photographed from a screen, a print, or a mask.
    PRESENTATION_ATTACK = "presentation_attack"
    # The document is forged, edited, or not a real identity document.
    FRAUDULENT_DOCUMENT = "fraudulent_document"
    # The identity may be genuine; the person is blocked for what they did on your platform.
    SCAM_OR_ABUSE = "scam_or_abuse"
    # The person is below the age the workspace verifies for.
    UNDERAGE = "underage"
    # Anything the codes above do not cover; explain it in +reason+.
    OTHER = "other"
    ALL = [PRESENTATION_ATTACK, FRAUDULENT_DOCUMENT, SCAM_OR_ABUSE, UNDERAGE, OTHER].freeze
  end

  # Why +erase_personal_data+ is asked for.
  module ErasureReasonCode
    # The verified person exercised their right to erasure.
    DATA_SUBJECT_REQUEST = "data_subject_request"
    # You are erasing it on your own initiative, not the person's.
    CUSTOMER_REQUEST = "customer_request"
    # Your retention window elapsed.
    RETENTION_POLICY = "retention_policy"
    # The session was a test or a synthetic run, not a real person.
    TEST_DATA = "test_data"
    # Anything else; explain it in +reason+, which +other+ requires.
    OTHER = "other"
    ALL = [DATA_SUBJECT_REQUEST, CUSTOMER_REQUEST, RETENTION_POLICY, TEST_DATA, OTHER].freeze
  end

  # An outcome +set_test_outcome+ can set.
  module TestOutcome
    APPROVED = "approved"
    DECLINED = "declined"
    REVIEW = "review"
    RESUBMISSION_REQUESTED = "resubmission_requested"
    ALL = [APPROVED, DECLINED, REVIEW, RESUBMISSION_REQUESTED].freeze
  end

  # The webhook event kinds.
  module WebhookEventKind
    # The verification moved to +status+.
    STATUS_UPDATED = "status.updated"
    # Someone corrected document fields the reader got wrong; +status+ is the current one,
    # unchanged.
    DATA_UPDATED = "data.updated"
    ALL = [STATUS_UPDATED, DATA_UPDATED].freeze
  end

  # The answer of +workspace.get+ (GET /v1/workspace).
  class WorkspaceInfo < Model
    field :id
    field :name
    field :flow_type
    field :mode
    field :age_mode
    field :age_threshold
    field :verification_type
    field :redirect_url
    field :webhook_url
    # Whether webhooks to +webhook_url+ carry +document+, +fingerprint_signals+ and
    # +manual_moderation.performed_by+. When false, +data.updated+ is not sent there either.
    field :webhook_include_document_data
    field :allow_expired_documents
    field :allow_duplicate_accounts
    # "private" or "protected": how new verifications handle personal data. It is changed in the
    # console or through the MCP server, not through the API.
    field :privacy_mode
    # Whether Private mode deletes photos, video and document data right after the decision; nil
    # in Protected mode.
    field :private_discard_media
    # True when no device fingerprint, IP address or device data is collected; nil in Protected mode.
    field :private_skip_device_signals
  end

  # The answer of +workspace.consent+ (GET /v1/consent). +id+ and +text_sha256+ are what
  # +verifications.accept_consent+ takes.
  class ConsentInfo < Model
    field :id
    # The consent version number; informational.
    field :version
    field :text_sha256
    field :url
  end

  # One earlier verification of the same face.
  class Duplicate < Model
    field :verification_id
    field :external_id
    field :similarity_score
    field :verified_at, :time
  end

  # The duplicate-face check on the verification's latest attempt.
  class DuplicateCheck < Model
    field :checked
    field :duplicate_count
    field :duplicates, [Duplicate]
  end

  # Set once the verification's personal data has been erased.
  class Erasure < Model
    field :erased_at, :time
    # Currently always "personal_data".
    field :scope
    # The erasure reason code, such as data_subject_request; nil if unrecorded.
    field :reason
    # Who asked: "customer", "proofage" or "retention"; nil if unrecorded.
    field :requested_via
  end

  # The reauth object of a face re-verification, in the API response and in the webhook.
  # Ordinary verifications have none. Nothing of the reference's document is in it.
  class Reauth < Model
    # The earlier approved document verification the face was compared with; nil once that
    # verification is deleted.
    field :reference_verification_id
    # When the reference verification was approved.
    field :reference_verified_at, :time
  end

  # How an expected value compares with the document. +PARTIAL+ is approved: one of two
  # surnames, or an initial.
  module ExpectedDetailsResult
    MATCH = "match"
    PARTIAL = "partial"
    MISMATCH = "mismatch"
    NOT_COMPARED = "not_compared"
    ALL = [MATCH, PARTIAL, MISMATCH, NOT_COMPARED].freeze
  end

  # One compared field of {ExpectedDetails}.
  class ExpectedDetailsField < Model
    # An ExpectedDetailsResult value; nil until a document has been compared.
    field :result
    # The value you sent; nil after erasure and in a webhook without document data.
    field :expected
    # What the document says; nil until compared, after erasure and without document data.
    field :document
  end

  # One entry for each field you sent; the others are nil.
  class ExpectedDetailsFields < Model
    field :first_name, ExpectedDetailsField
    field :last_name, ExpectedDetailsField
    field :full_name, ExpectedDetailsField
    field :date_of_birth, ExpectedDetailsField
  end

  # The comparison of the expected details with the document.
  class ExpectedDetails < Model
    # The worst of the fields, an ExpectedDetailsResult value; nil until a document is compared.
    field :result
    field :fields, ExpectedDetailsFields
  end

  # The answer of +verifications.get+ (GET /v1/verifications/{id}).
  class Verification < Model
    include StatusReading

    field :id
    field :external_id
    # What you sent as +external_metadata+, passed through raw: usually a Hash, but the API
    # also returns an empty or list value as an Array, or nil.
    field :external_metadata
    field :redirect_url
    # A VerificationStatus value.
    field :status
    # A reason code, only on resubmission_requested, declined and a review caused by expected
    # details; the String received, whether or not this SDK knows it (see {#reason_info}).
    field :reason
    field :duplicate_check, DuplicateCheck
    # nil until the verification's personal data is erased.
    field :erasure, Erasure
    # The workspace's privacy mode when the verification was created: "private" or "protected".
    field :privacy_mode
    # Whether Private mode deletes the photos, video and document data right after the decision;
    # nil in Protected mode.
    field :private_discard_media
    # True when no device fingerprint, IP address or device data is collected; nil in Protected mode.
    field :private_skip_device_signals
    # When Private mode finished deleting the photos, video and document data, normally within a
    # minute of the final status. nil until then, and always nil in Protected mode and when
    # +private_discard_media+ is false.
    field :private_data_deleted_at, :time
    field :consent_accepted_at, :time
    field :created_at, :time
    field :updated_at, :time
    # Only on a face re-verification (created with +reference_verification_id+).
    field :reauth, Reauth
    # Only on a verification created with +expected_details+. +get+ and +set_test_outcome+
    # carry it; +create+, +list+, +each+ and +erase_personal_data+ leave it nil.
    field :expected_details, ExpectedDetails
  end

  # The answer of +verifications.create+ (POST /v1/verifications): the verification and the
  # hosted session +url+ to send the person to.
  class CreatedVerification < Verification
    field :url
  end

  # A page of verifications, newest first.
  class VerificationList < Model
    # Each verification in the shape +verifications.get+ returns.
    field :data, [Verification]
    # The cursor for the next page; nil on the last page.
    field :next_cursor
  end

  # The answer of +verifications.accept_consent+.
  class AcceptConsentResult < Model
    field :consent_version_id
    field :consent_accepted_at, :time
  end

  # The fields read from the document. Identity (KYC) workspaces receive all of them; age
  # workspaces receive only +first_name+, +last_name+, +date_of_birth+ and +document_number+,
  # so the others read nil there. Dates are Strings in YYYY-MM-DD form.
  class DocumentFields < Model
    field :first_name
    field :middle_name
    field :last_name
    field :date_of_birth
    # A DocumentGender value.
    field :gender
    # ISO 3166-1 alpha-2.
    field :nationality
    field :place_of_birth
    # The printed text as read: not parsed, may contain line breaks. KYC workspaces only.
    field :address
    field :document_number
    field :issue_date
    field :expiry_date
  end

  # The +document+ block of +verifications.document+ and of webhooks. The +document:+ Hash of
  # +verifications.set_test_outcome+ uses the same names, with those of +fields+ at the top level.
  class DocumentInfo < Model
    # A DocumentType value.
    field :type
    # ISO 3166-1 alpha-2 (XK for Kosovo).
    field :issuing_country
    # The state or province of issuance as a bare code (FL with US); US licences and ID cards.
    field :issuing_subdivision
    field :fields, DocumentFields
  end

  # One media file of a verification.
  class MediaItem < Model
    field :id
    # "selfie", "document_front" or "document_back".
    field :type
    # The download endpoint of this media; nil once purged or past retention. Pass +id+ to
    # +verifications.download_media+.
    field :url
  end

  # The +meta+ block of a document answer.
  class DocumentMeta < Model
    field :attempt_id
  end

  # The answer of +verifications.document+.
  class VerificationDocument < Model
    field :document, DocumentInfo
    field :media, [MediaItem]
    field :meta, DocumentMeta
  end

  # The age check of an estimation.
  class AgeThreshold < Model
    field :minimum
    field :passed
    field :confidence
  end

  # The estimated gender: +value+ is 0 for female and 1 for male.
  class GenderEstimate < Model
    field :value
    field :confidence
  end

  # The answer of +verifications.estimation+.
  class AgeEstimation < Model
    field :verification_id
    field :attempt_id
    field :age_threshold, AgeThreshold
    field :gender, GenderEstimate
  end

  # The answer of +webhook_subscriptions.create+, and each entry of the list.
  class WebhookSubscription < Model
    field :id
    field :url
    # nil when the subscription receives every decision status.
    field :statuses
    field :include_document_data
    field :created_at, :time
  end

  # Every subscription of the workspace, newest first.
  class WebhookSubscriptionList < Model
    field :data, [WebhookSubscription]
  end
end
