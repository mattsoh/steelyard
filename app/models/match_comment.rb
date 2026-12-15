# An admin comment a match asks for on one of its HCB transactions, and what
# became of it. See MatchComments.
class MatchComment < ApplicationRecord
  belongs_to :match, inverse_of: :match_comments
  belongs_to :user

  # queued: waiting on SyncMatchCommentsJob to post it through HCB's API.
  # posted: on HCB; hcb_comment_id / hcb_comment_url say where. Either posted
  #         by Steelyard, or found there by MatchComments::Verify.
  # held:   part of a backfill someone chose to hand to HCB engineering, and on
  #         the list for them to upload.
  # failed: HCB refused it (see `error`). On the same list as the held ones, so
  #         a refusal still ends with the comment reaching HCB.
  # outdated: on HCB, but the match has been edited since and the comment
  #         there says what it used to be. `content` is what it should say;
  #         waiting on SyncMatchCommentsJob to rewrite it.
  # removing: on HCB, and shouldn't be -- its match was undone, or an edit
  #         took its transaction out of the match. Waiting on
  #         SyncMatchCommentsJob to delete it, after which the row goes too.
  enum :status, { queued: 0, posted: 1, held: 2, failed: 3, outdated: 4, removing: 5 }

  validates :hcb_organization_id, :hcb_transaction_id, :content, presence: true

  scope :for_organization, ->(org_id) { where(hcb_organization_id: org_id) }
  # Everything SyncMatchCommentsJob has something to do about.
  scope :pending, -> { where(status: [ :queued, :outdated, :removing ]) }
  # Everything that has to reach HCB by hand. A comment whose match has since
  # been undone is no longer true, so it drops out rather than being listed.
  scope :unposted, -> { where(status: [ :held, :failed ]).joins(:match).merge(Match.active) }
  scope :awaiting_export, -> { unposted.where(exported_at: nil) }
  # Downloaded, and not yet seen on HCB.
  scope :awaiting_upload, -> { unposted.where.not(exported_at: nil) }

  # HCB's own site resolves a transaction's public id ("txn_<hashid>") at
  # /hcb/<hashid> -- the same rule app.js's hcbCode uses.
  def hcb_code
    hcb_transaction_id.to_s.start_with?("txn_") ? hcb_transaction_id.delete_prefix("txn_") : nil
  end

  def hcb_transaction_url = MatchComments.hcb_transaction_url(hcb_transaction_id)

  # There is a comment on HCB for this row, whatever state it's in.
  def on_hcb? = posted? || outdated? || removing?

  def as_json(*)
    {
      transaction_id: hcb_transaction_id,
      status: status,
      hcb_comment_id: hcb_comment_id,
      url: hcb_comment_url,
      posted_at: posted_at&.iso8601,
      exported_at: exported_at&.iso8601,
      error: error
    }
  end
end
