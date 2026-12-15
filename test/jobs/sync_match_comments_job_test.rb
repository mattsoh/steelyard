require "test_helper"

class SyncMatchCommentsJobTest < ActiveJob::TestCase
  def setup
    @user = User.create!(hcb_user_id: "usr_1", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @match = Match.create!(hcb_organization_id: "org_1", created_by: @user)
    @comment = @match.match_comments.create!(
      hcb_organization_id: "org_1", hcb_transaction_id: "txn_abc", user: @user, content: "Matched", status: :queued
    )
    @fake_client = FakeHcbClient.new
  end

  test "posts each queued comment as an admin comment and records where it landed" do
    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert_equal [ { transaction_id: "txn_abc", content: "Matched", admin_only: true } ], @fake_client.created_comments
    @comment.reload
    assert @comment.posted?
    assert_equal "cmt_1", @comment.hcb_comment_id
    assert_equal "https://hcb.hackclub.com/hcb/abc#comment-1", @comment.hcb_comment_url
    assert @comment.posted_at
  end

  test "running twice does not post twice" do
    Hcb::Client.stub(:new, @fake_client) do
      SyncMatchCommentsJob.perform_now(@match.id)
      SyncMatchCommentsJob.perform_now(@match.id)
    end
    assert_equal 1, @fake_client.created_comments.size
  end

  test "a refusal from HCB marks the comment failed, with the reason, and carries on" do
    second = @match.match_comments.create!(
      hcb_organization_id: "org_1", hcb_transaction_id: "txn_def", user: @user, content: "Matched", status: :queued
    )
    calls = 0
    @fake_client.define_singleton_method(:create_comment) do |transaction_id, **options|
      calls += 1
      raise Hcb::TokenExpiredError, "token revoked" if calls == 1
      super(transaction_id, **options)
    end

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert @comment.reload.failed?
    assert_equal "token revoked", @comment.error
    assert second.reload.posted?
  end

  test "comments for a match undone before they were posted are dropped, not posted" do
    @match.update!(undone_at: Time.current, undone_by: @user)

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert_empty @fake_client.created_comments
    assert_empty @match.match_comments.reload
  end

  # ---- comments already on HCB, following a match that changed ----

  ErrorResponse = Struct.new(:status, :body, :parsed, keyword_init: true)

  def refusal(status) = OAuth2::Error.new(ErrorResponse.new(status: status, body: "{}", parsed: {}))

  def on_hcb!(status, content: "Matched, as it is now")
    @comment.update!(status: status, content: content, hcb_comment_id: "cmt_abc", hcb_comment_url: "https://hcb.hackclub.com/hcb/abc#comment-abc", posted_at: 1.day.ago)
  end

  test "rewrites an outdated comment on HCB with what it says now" do
    on_hcb!(:outdated)

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id, @user.id) }

    assert_equal [ { id: "cmt_abc", content: "Matched, as it is now" } ], @fake_client.updated_comments
    assert_empty @fake_client.created_comments
    assert @comment.reload.posted?
    assert_equal "cmt_abc", @comment.hcb_comment_id
  end

  test "deletes a comment marked for removal from HCB and forgets it" do
    on_hcb!(:removing)

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id, @user.id) }

    assert_equal [ "cmt_abc" ], @fake_client.deleted_comments
    assert_empty @match.match_comments.reload
  end

  test "a comment already gone from HCB counts as deleted" do
    on_hcb!(:removing)
    error = refusal(404)
    @fake_client.define_singleton_method(:delete_comment) { |_id| raise error }

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert_empty @match.match_comments.reload
  end

  test "an outdated comment someone deleted on HCB is posted again" do
    on_hcb!(:outdated)
    error = refusal(404)
    @fake_client.define_singleton_method(:update_comment) { |_id, **| raise error }

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert_equal [ "Matched, as it is now" ], @fake_client.created_comments.map { |c| c[:content] }
    @comment.reload
    assert @comment.posted?
    assert_equal "cmt_1", @comment.hcb_comment_id
  end

  # HCB lets an admin change any comment but an auditor only their own, so the
  # person who changed the match may be refused where the author wouldn't be.
  test "falls back to the comment's author when whoever changed the match is refused" do
    on_hcb!(:outdated)
    editor = User.create!(hcb_user_id: "usr_2", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    refused = FakeHcbClient.new
    error = refusal(403)
    refused.define_singleton_method(:update_comment) { |_id, **| raise error }
    asked = []
    clients = { editor.id => refused, @user.id => @fake_client }

    Hcb::Client.stub(:new, ->(user) { asked << user.id; clients.fetch(user.id) }) do
      SyncMatchCommentsJob.perform_now(@match.id, editor.id)
    end

    assert_equal [ editor.id, @user.id ], asked
    assert_equal 1, @fake_client.updated_comments.size
    assert @comment.reload.posted?
  end

  test "an edit HCB refuses leaves the comment outdated, with the reason, to be tried again" do
    on_hcb!(:outdated)
    @fake_client.define_singleton_method(:update_comment) { |_id, **| raise Hcb::TokenExpiredError, "token revoked" }

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id, @user.id) }

    @comment.reload
    assert @comment.outdated?
    assert_equal "Could not be updated on HCB: token revoked", @comment.error
    assert_equal "cmt_abc", @comment.hcb_comment_id
  end

  test "a deletion HCB refuses keeps the row, so it isn't forgotten" do
    on_hcb!(:removing)
    @fake_client.define_singleton_method(:delete_comment) { |_id| raise Hcb::TokenExpiredError, "token revoked" }

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id, @user.id) }

    @comment.reload
    assert @comment.removing?
    assert_equal "Could not be deleted from HCB: token revoked", @comment.error
  end

  test "an outdated comment on a match undone since is deleted rather than rewritten" do
    on_hcb!(:outdated)
    @match.update!(undone_at: Time.current, undone_by: @user)

    Hcb::Client.stub(:new, @fake_client) { SyncMatchCommentsJob.perform_now(@match.id) }

    assert_empty @fake_client.updated_comments
    assert_equal [ "cmt_abc" ], @fake_client.deleted_comments
    assert_empty @match.match_comments.reload
  end
end
