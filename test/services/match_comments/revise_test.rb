require "test_helper"

# Exercised through Matches::Update and Matches::Undo, which are what call it.
class MatchComments::ReviseTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  # Stands in for OrganizationLedger: comments only ask it to describe legs.
  class FakeLedger
    def initialize(by_id) = @by_id = by_id
    def transaction_by_id(id, remote: true) = @by_id[id]
  end

  def setup
    @matcher = User.create!(hcb_user_id: "usr_1", name: "Ada", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @editor = User.create!(hcb_user_id: "usr_2", name: "Grace", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @setting = OrganizationSetting.create!(hcb_organization_id: "org_1", match_comments_enabled: true, updated_by: @matcher)
    @by_id = {}
    add("txn_in", 10_000, "Donation")
    add("txn_out", -10_000, "Grant")
    add("txn_out2", -2_500, "Second grant")

    @match = Matches::Create.new(
      organization_id: "org_1", user: @matcher, incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ],
      note: "", transactions_by_id: @by_id
    ).call.match
    clear_enqueued_jobs
  end

  def add(id, cents, memo)
    @by_id[id] = Hcb::TransactionPresenter.new({ "id" => id, "date" => "2026-01-01", "memo" => memo, "amount_cents" => cents })
  end

  # As though SyncMatchCommentsJob had already posted them.
  def posted!
    @match.match_comments.order(:id).each_with_index do |c, i|
      c.update!(status: :posted, hcb_comment_id: "cmt_#{i}", hcb_comment_url: "https://hcb.hackclub.com/hcb/x#comment-#{i}", posted_at: Time.current)
    end
  end

  def update(**changes)
    Matches::Update.new(match: @match, user: @editor, transactions_by_id: @by_id, ledger: FakeLedger.new(@by_id), **changes).call
  end

  def comment_on(id) = @match.match_comments.reload.find { |c| c.hcb_transaction_id == id }

  test "editing the note rewrites every posted comment and hands them to the job as the editor" do
    posted!

    assert_enqueued_with(job: SyncMatchCommentsJob, args: [ @match.id, @editor.id ]) do
      assert update(note: "Spring grant").success?
    end

    @match.match_comments.reload.each do |comment|
      assert comment.outdated?
      assert_includes comment.content, "**Note:** Spring grant"
      assert comment.hcb_comment_id.present?, "it's still the same comment on HCB"
    end
  end

  # HCB keeps each comment's history, so a rewrite says what the match is now
  # and nothing about what it was.
  test "a rewritten comment says nothing about what the match used to be" do
    posted!
    update(note: "First")
    update(note: "Second")

    content = comment_on("txn_in").content
    assert_includes content, "**Note:** Second"
    assert_not_includes content, "First"
  end

  test "a save that changes nothing a comment says leaves the comments alone" do
    posted!

    assert_no_enqueued_jobs do
      update(hidden: true)
      update(note: "")
    end

    assert @match.match_comments.reload.all?(&:posted?)
  end

  test "a transaction taken out of the match has its comment marked for deletion, and the rest rewritten" do
    posted!

    assert_enqueued_with(job: SyncMatchCommentsJob) { update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out2" ]) }

    assert comment_on("txn_out").removing?
    assert comment_on("txn_in").outdated?
    assert_includes comment_on("txn_in").content, "Second grant"
    assert_not_includes comment_on("txn_in").content, "[Grant ("
  end

  test "a transaction brought into the match gets a comment of its own, posted as the editor" do
    posted!
    update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out", "txn_out2" ])

    added = comment_on("txn_out2")
    assert added.queued?
    assert_equal @editor, added.user
    assert_includes added.content, "**[Second grant (-$25.00)]"
  end

  test "with commenting turned off an edit still corrects existing comments but adds none" do
    posted!
    @setting.update!(match_comments_enabled: false)

    update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out", "txn_out2" ])

    assert_nil comment_on("txn_out2")
    assert comment_on("txn_in").outdated?
  end

  test "a comment not yet on HCB is rewritten where it stands, and dropped with its transaction" do
    # Still queued, as Matches::Create left them.
    update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out2" ], note: "Changed my mind")

    assert_nil comment_on("txn_out")
    assert comment_on("txn_in").queued?
    assert_includes comment_on("txn_in").content, "**Note:** Changed my mind"
  end

  test "a match that was never commented on is left for a backfill" do
    @match.match_comments.destroy_all

    assert_no_enqueued_jobs { update(note: "Spring grant") }
    assert_empty @match.match_comments.reload
  end

  test "undoing a match marks its comments on HCB for deletion, as whoever undid it" do
    posted!

    assert_enqueued_with(job: SyncMatchCommentsJob, args: [ @match.id, @editor.id ]) do
      assert Matches::Undo.new(match: @match, user: @editor).call.success?
    end

    assert @match.match_comments.reload.all?(&:removing?)
  end

  test "undoing a match drops comments that never reached HCB, and keeps the ones on the list" do
    comment_on("txn_out").update!(status: :held)

    assert_no_enqueued_jobs { Matches::Undo.new(match: @match, user: @editor).call }

    assert_equal [ "txn_out" ], @match.match_comments.reload.map(&:hcb_transaction_id)
    assert_empty MatchComment.for_organization("org_1").unposted
  end

  test "a transaction put back before its comment was deleted keeps the comment, rewritten" do
    posted!
    update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out2" ])
    assert comment_on("txn_out").removing?

    update(incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ])

    assert comment_on("txn_out").outdated?
    assert_equal "cmt_1", comment_on("txn_out").hcb_comment_id
  end
end
