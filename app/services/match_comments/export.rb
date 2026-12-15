module MatchComments
  # The comments that have to reach HCB by hand, as rows for a CSV: the HCB
  # code, the comment, and who to post it as. By default only the ones no
  # earlier export carried, each stamped as exported on the way out so the next
  # one doesn't repeat them; `all` re-sends everything still outstanding, for a
  # file that got lost.
  #
  # Not a read: the stamp changes what the next call returns, and is also what
  # tells MatchComments::Verify a comment is worth looking for on HCB.
  class Export
    def initialize(organization_id:, ledger:, all: false)
      @organization_id = organization_id
      @ledger = ledger
      @all = all
    end

    def call
      # Rebuilt first, so an export always carries the current wording and the
      # match as it stands -- not whatever it said when the row was recorded.
      Refresh.new(organization_id: @organization_id, ledger: @ledger).call
      scope = MatchComment.for_organization(@organization_id)
      scope = @all ? scope.unposted : scope.awaiting_export

      MatchComment.transaction do
        comments = scope.includes(:user).order(:match_id, :id).lock("FOR UPDATE OF match_comments").to_a
        rows = comments.map { |comment| row(comment) }
        MatchComment.where(id: comments.map(&:id), exported_at: nil).update_all(exported_at: Time.current)
        rows
      end
    end

    private

    def row(comment)
      {
        hcb_code: comment.hcb_code,
        transaction_id: comment.hcb_transaction_id,
        hcb_url: comment.hcb_transaction_url,
        content: comment.content,
        admin_only: true,
        hcb_user_id: comment.user.hcb_user_id,
        user_email: comment.user.email,
        user_name: comment.user.name,
        match_id: comment.match_id,
        reason: comment.failed? ? "Posting failed: #{comment.error}" : "Backfill",
        created_at: comment.created_at.iso8601,
        previously_exported_at: comment.exported_at&.iso8601
      }
    end
  end
end
