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
    # The file HCB engineering is handed, column by column. The script that
    # reads it on HCB's console (MatchComments::ConsoleScript) goes by these
    # header names, so renaming one means changing it there too -- a test holds
    # the two together.
    COLUMNS = {
      "HCB code" => :hcb_code,
      "Comment" => :content,
      "Admin only" => ->(row) { row[:admin_only] ? "yes" : "no" },
      "HCB user ID" => :hcb_user_id,
      "User email" => :user_email,
      "User name" => ->(row) { spreadsheet_safe(row[:user_name]) },
      "Transaction ID" => :transaction_id,
      "HCB URL" => :hcb_url,
      "Match ID" => :match_id,
      "Why" => ->(row) { spreadsheet_safe(row[:reason]) },
      "Created at" => :created_at,
      "Previously exported at" => :previously_exported_at,
      "Steelyard comment ID" => :id,
      "Checksum" => :checksum
    }.freeze

    # The rows as that file: every field quoted and its quotes doubled, since a
    # comment is full of commas, quotes and line breaks. Written by hand
    # because csv is no longer part of Ruby's standard library and this is all
    # of it that is needed. With a byte-order mark, for Excel on Windows, which
    # otherwise reads the emoji in every comment as mojibake.
    def self.csv(rows)
      lines = [ COLUMNS.keys ] + rows.map do |row|
        COLUMNS.values.map { |read| read.is_a?(Symbol) ? row[read] : read.call(row) }
      end
      "\uFEFF" + lines.map { |cells| cells.map { |cell| %("#{cell.to_s.gsub('"', '""')}") }.join(",") + "\r\n" }.join
    end

    # A spreadsheet reads a leading =, +, - or @ as a formula. Only for the
    # columns people type into and nothing reads back: the comment itself
    # always opens with "**", and changing it would break its checksum.
    def self.spreadsheet_safe(value)
      value.to_s.match?(/\A[=+\-@\t\r]/) ? "'#{value}" : value
    end

    # What the console script checks a comment against before posting it, so
    # one that lost or changed characters on the way (a paste, a re-save from
    # a spreadsheet) is refused rather than posted wrong.
    def self.checksum(content) = Digest::SHA256.hexdigest(content.to_s)[0, 12]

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
        # What the console script's output names each comment by on the way
        # back (MatchComments::RecordUploads).
        id: comment.id,
        hcb_code: comment.hcb_code,
        transaction_id: comment.hcb_transaction_id,
        hcb_url: comment.hcb_transaction_url,
        content: comment.content,
        checksum: self.class.checksum(comment.content),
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
