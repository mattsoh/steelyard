module MatchComments
  # Brings a match's recorded comments in line with the match after it changes,
  # and marks what that means for HCB. Like MatchComments::Record it only
  # records -- SyncMatchCommentsJob does the talking to HCB -- so it can run
  # inside the transaction that changes the match.
  #
  # A comment is rewritten to say what the match is now, never annotated with
  # what it used to be: HCB keeps a comment's own history.
  #
  # Leaves a match with no comments at all alone. It was made with commenting
  # off, and commenting on it is a backfill's decision, not a side effect of
  # someone fixing its note.
  class Revise
    # `user` is whoever is changing the match: a comment for a transaction they
    # add to it is posted as them.
    def initialize(match:, user:, transactions_by_id:)
      @match = match
      @user = user
      @transactions_by_id = transactions_by_id
    end

    # After an edit. True when it left something for SyncMatchCommentsJob.
    def call
      rows = @match.match_comments.reload.to_a
      return false if rows.empty?

      leg_ids = @match.incoming_transaction_ids + @match.outgoing_transaction_ids
      record = Record.new(match: @match, user: @user, transactions_by_id: @transactions_by_id)

      rows.each do |row|
        if leg_ids.include?(row.hcb_transaction_id)
          rewrite(row, record.content(row.hcb_transaction_id))
        else
          self.class.retire(row)
        end
      end

      # A transaction the edit added. Only while commenting is on: off means
      # no new comments, though the ones already there are still kept true.
      if MatchComments.enabled?(@match.hcb_organization_id)
        (leg_ids - rows.map(&:hcb_transaction_id)).each { |id| record.create(id) }
      end

      @match.match_comments.pending.exists?
    end

    # After an undo: nothing the match said on HCB is true any more. True when
    # it left something for SyncMatchCommentsJob.
    #
    # Comments on the list for HCB engineering are left recorded -- an undone
    # match's drop off that list by themselves (MatchComment.unposted).
    def self.retire_all(match)
      match.match_comments.reload.each { |row| retire(row) unless row.held? || row.failed? }
      match.match_comments.pending.exists?
    end

    # A comment that should no longer exist: deleted from HCB if it's there,
    # simply forgotten if it never got that far.
    def self.retire(row)
      row.on_hcb? ? row.update!(status: :removing, error: nil) : row.destroy!
    end

    private

    def rewrite(row, content)
      if row.removing?
        # Its transaction went out of the match and came back before the
        # deletion reached HCB. What HCB has may be any earlier version.
        row.update!(content: content, status: :outdated, error: nil)
      elsif row.content != content
        row.on_hcb? ? row.update!(content: content, status: :outdated, error: nil) : row.update!(content: content)
      end
    end
  end
end
