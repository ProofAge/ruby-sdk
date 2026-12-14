# frozen_string_literal: true

require "test_helper"
require_relative "../scripts/generate_facts"

# lib/proofage/facts.rb is generated from the bundled spec's x-proofage; these tests keep the
# file current and pin how the SDK reads reasons and statuses it knows, does not know, or lacks.
class FactsTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def spec
    @spec ||= JSON.parse(File.binread(File.join(ROOT, "openapi.json")).force_encoding("UTF-8"))
  end

  def facts
    spec["x-proofage"]
  end

  def test_the_generated_file_is_current
    assert_equal ProofAgeFacts.render(spec), File.binread(File.join(ROOT, "lib/proofage/facts.rb")).force_encoding("UTF-8")
  end

  def test_every_published_reason_has_its_outcome_and_scope
    assert_equal facts["reasons"].map { |r| r["code"] }, ProofAge::Reason::ALL.keys
    facts["reasons"].each do |entry|
      info = ProofAge::Reason.lookup(entry["code"])
      assert_equal ProofAge::Reason::Info.new(code: entry["code"], outcome: entry["outcome"], scope: entry["scope"]), info
      assert_same info, ProofAge::Reason::ALL[entry["code"]]
      assert_equal entry["code"], ProofAge::Reason.const_get(entry["code"].upcase.tr(".", "_"))
    end
    assert_equal "document.face.mismatch", ProofAge::Reason::DOCUMENT_FACE_MISMATCH
    assert_equal facts["reasons"].map { |r| r["outcome"] }.uniq.sort, ProofAge::ReasonOutcome::ALL.sort
    assert_equal facts["reasons"].map { |r| r["scope"] }.uniq.sort, ProofAge::ReasonScope::ALL.sort
    assert ProofAge::Reason::ALL.frozen?
  end

  def test_every_status_has_its_flags
    statuses = facts["statuses"]
    assert_equal statuses.map { |s| s["value"] }, ProofAge::VerificationStatus::ALL
    assert_equal statuses.select { |s| s["final"] }.map { |s| s["value"] }, ProofAge::VerificationStatus::FINAL
    assert_equal statuses.select { |s| s["filterable"] }.map { |s| s["value"] }, ProofAge::VerificationStatus::FILTERABLE
    assert_equal statuses.select { |s| s["subscribable"] }.map { |s| s["value"] }, ProofAge::VerificationStatus::SUBSCRIBABLE
    statuses.each { |s| assert_equal s["value"], ProofAge::VerificationStatus.const_get(s["value"].upcase) }
    [:ALL, :FINAL, :FILTERABLE, :SUBSCRIBABLE].each { |name| assert ProofAge::VerificationStatus.const_get(name).frozen? }
  end

  def test_status_helpers_on_known_unknown_and_nil_values
    status = ProofAge::VerificationStatus
    assert status.final?("approved")
    assert status.approved?("approved")
    refute status.needs_resubmission?("approved")
    assert status.needs_resubmission?("resubmission_requested")
    refute status.final?("resubmission_requested")
    ["documents_required", "held_for_something_new", nil].each do |value|
      refute status.final?(value), value.inspect
      refute status.approved?(value), value.inspect
      refute status.needs_resubmission?(value), value.inspect
    end
    verification = ProofAge::Verification.new("status" => "declined")
    assert verification.final?
    refute verification.approved?
    event = ProofAge::WebhookEvent.new({"status" => "held_for_something_new"})
    refute event.final?
    refute event.approved?
    refute event.needs_resubmission?
  end

  def test_reason_info_on_known_unknown_and_absent_reasons
    known = ProofAge::Verification.new("reason" => "document.face.mismatch")
    assert_equal ProofAge::Reason::Info.new(code: "document.face.mismatch", outcome: "declined", scope: "document"), known.reason_info
    ["document.quality.poor", "future.check.not_invented_yet"].each do |code|
      [ProofAge::Verification.new("reason" => code), ProofAge::WebhookEvent.new({"reason" => code})].each do |object|
        assert_equal code, object.reason
        assert_nil object.reason_info
      end
    end
    absent = ProofAge::Verification.new("status" => "resubmission_requested", "reason" => nil)
    assert_nil absent.reason
    assert_nil absent.reason_info
    assert absent.needs_resubmission?
    assert_nil ProofAge::Reason.lookup(nil)
    assert_nil ProofAge::Reason.lookup("")
  end

  def test_render_refuses_a_name_collision_and_a_bad_character
    base = {"statuses" => [], "reasons" => []}
    colliding = base.merge("reasons" => [
      {"code" => "a.b", "outcome" => "declined", "scope" => "a"}, {"code" => "a_b", "outcome" => "declined", "scope" => "a"}
    ])
    assert_raises(ArgumentError) { ProofAgeFacts.render("x-proofage" => colliding) }
    bad = base.merge("reasons" => [{"code" => "A-b", "outcome" => "declined", "scope" => "a"}])
    assert_raises(ArgumentError) { ProofAgeFacts.render("x-proofage" => bad) }
    bad_status = base.merge("statuses" => [{"value" => "x y", "final" => false, "filterable" => false, "subscribable" => false}])
    assert_raises(ArgumentError) { ProofAgeFacts.render("x-proofage" => bad_status) }
  end

  def test_render_refuses_a_value_that_would_replace_a_list_constant
    base = {"statuses" => [], "reasons" => []}
    %w[all final filterable subscribable].each do |value|
      status = {"value" => value, "final" => false, "filterable" => false, "subscribable" => false}
      assert_raises(ArgumentError, value) { ProofAgeFacts.render("x-proofage" => base.merge("statuses" => [status])) }
    end
    {"code" => "all", "scope" => "all", "outcome" => "all"}.each_key do |key|
      reason = {"code" => "a.b", "outcome" => "declined", "scope" => "a"}.merge(key => "all")
      assert_raises(ArgumentError, key) { ProofAgeFacts.render("x-proofage" => base.merge("reasons" => [reason])) }
    end
    assert_raises(ArgumentError) { ProofAgeFacts.render("x-proofage" => base.merge("reasons" => [{"code" => "info", "outcome" => "declined", "scope" => "a"}])) }
  end

  def test_filters_pass_an_unknown_status_through
    adapter = FakeAdapter.new(response(200, {"data" => [], "next_cursor" => nil}), response(201, {"id" => "s1"}))
    client = build_client(adapter)
    client.verifications.list(status: "held_for_something_new")
    assert_includes adapter.requests[0].url, "status=held_for_something_new"
    client.webhook_subscriptions.create(url: "https://example.com/hook", statuses: ["held_for_something_new"])
    assert_equal ["held_for_something_new"], JSON.parse(adapter.requests[1].body)["statuses"]
  end
end
