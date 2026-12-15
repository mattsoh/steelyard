module MatchComments
  # Rebuilds the text of comments that haven't reached HCB yet, so the list
  # handed to HCB engineering always reads the way Steelyard writes comments
  # now -- and says what the match is now, after any edit to its note or legs.
  # Posted comments are left exactly as they are: they're on HCB already.
  #
  # Safe for the upload check: it goes by the footer and the match's id, neither
  # of which a rebuild changes.
  class Refresh
    def initialize(organization_id:, ledger:)
      @organization_id = organization_id
      @ledger = ledger
    end

    def call
      comments = MatchComment.for_organization(@organization_id).unposted
        .includes(:user, match: [ :created_by, :match_transactions ]).to_a
      return 0 if comments.empty?

      by_id = transactions_by_id(comments.map(&:match).uniq)
      changed = 0
      comments.group_by(&:match).each do |match, rows|
        rows.each do |row|
          content = Record.new(match: match, user: row.user, transactions_by_id: by_id).content(row.hcb_transaction_id)
          next if content == row.content

          row.update!(content: content)
          changed += 1
        end
      end
      changed
    end

    private

    # From the drain only, like a backfill: a long list mustn't cost an HCB
    # request per leg.
    def transactions_by_id(matches)
      ids = matches.flat_map { |m| m.incoming_transaction_ids + m.outgoing_transaction_ids }.uniq
      ids.index_with { |id| @ledger.transaction_by_id(id, remote: false) }.compact
    end
  end
end
