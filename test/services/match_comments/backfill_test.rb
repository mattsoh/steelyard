require "test_helper"

class MatchComments::BackfillTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  # Stands in for OrganizationLedger: the backfill only asks it to describe legs.
  class FakeLedger
    def transaction_by_id(id, remote: true) = nil
  end

  def setup
    @creator = User.create!(hcb_user_id: "usr_creator", name: "Ada", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @manager = User.create!(hcb_user_id: "usr_manager", name: "Grace", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @setting = OrganizationSetting.create!(hcb_organization_id: "org_1", updated_by: @manager)
  end

  def make_matches(count)
    Array.new(count) do |i|
      Match.create!(hcb_organization_id: "org_1", created_by: @creator).tap do |m|
        m.match_transactions.create!(hcb_organization_id: "org_1", hcb_transaction_id: "txn_in#{i}", direction: :incoming)
        m.match_transactions.create!(hcb_organization_id: "org_1", hcb_transaction_id: "txn_out#{i}", direction: :outgoing)
      end
    end
  end

  def backfill(mode, confirm: false)
    MatchComments::Backfill.new(organization_id: "org_1", user: @manager, ledger: FakeLedger.new, mode: mode, confirm: confirm).call
  end

  test "refuses while commenting is off" do
    make_matches(1)
    result = backfill("post")
    assert_not result.success?
    assert_equal :unprocessable_entity, result.status
  end

  test "posts up to the limit as whoever asked" do
    @setting.update!(match_comments_enabled: true)
    make_matches(25)

    result = nil
    assert_enqueued_jobs(25, only: SyncMatchCommentsJob) { result = backfill("post") }
    assert result.success?
    assert_equal 25, result.matches
    assert_equal 50, result.comments
    assert MatchComment.all.all?(&:queued?)
    assert_equal [ @manager ], MatchComment.all.map(&:user).uniq
    assert_empty MatchComments.backfill_candidates("org_1")
  end

  test "past the limit, posting needs confirming and records nothing until it is" do
    @setting.update!(match_comments_enabled: true)
    make_matches(26)

    result = backfill("post")
    assert_not result.success?
    assert_equal :conflict, result.status
    assert_equal 26, result.matches
    assert_equal 0, MatchComment.count

    assert_enqueued_jobs(26, only: SyncMatchCommentsJob) { assert backfill("post", confirm: true).success? }
  end

  test "the manual list holds every comment, attributed to the match's creator, and posts nothing" do
    @setting.update!(match_comments_enabled: true)
    make_matches(30)

    assert_no_enqueued_jobs { assert backfill("manual").success? }
    assert_equal 60, MatchComment.held.count
    assert_equal [ @creator ], MatchComment.all.map(&:user).uniq
  end

  test "matches that already have comments, or are undone, are not backfilled" do
    @setting.update!(match_comments_enabled: true)
    commented, undone, fresh = make_matches(3)
    commented.match_comments.create!(hcb_organization_id: "org_1", hcb_transaction_id: "txn_in0", user: @creator, content: "x", status: :posted)
    undone.update!(undone_at: Time.current, undone_by: @creator)

    assert_equal [ fresh ], MatchComments.backfill_candidates("org_1")
  end
end
