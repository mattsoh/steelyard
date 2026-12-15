module MatchComments
  # Looks on HCB for comments that were handed over to be added by hand -- the
  # backfill list, plus anything HCB refused when Steelyard tried -- and marks
  # each one posted once it's there, recording where.
  #
  # Recognised by the footer every comment carries and the match its first
  # line names (MatchComments.match_id_in). Only comments that have actually gone out in a
  # download are looked for: nobody can have added one before then.
  #
  # Each run reads at most `limit` transactions' comments, those looked at
  # longest ago first, since every one is a request against the HCB rate limit
  # all of Steelyard shares. Run on every "Check for new", that works through
  # even a long list in a few presses without making any one of them slow.
  class Verify
    DEFAULT_LIMIT = 25

    Result = Struct.new(:checked, :found, keyword_init: true)

    def initialize(client:, organization_id:, limit: DEFAULT_LIMIT)
      @client = client
      @organization_id = organization_id
      @limit = limit
    end

    def call
      outstanding = MatchComment.for_organization(@organization_id).unposted.where.not(exported_at: nil)
      transaction_ids = outstanding
        .group(:hcb_transaction_id)
        .order(Arel.sql("MAX(match_comments.checked_at) ASC NULLS FIRST"), Arel.sql("MIN(match_comments.id)"))
        .limit(@limit)
        .pluck(:hcb_transaction_id)

      found = 0
      transaction_ids.each do |transaction_id|
        rows = outstanding.where(hcb_transaction_id: transaction_id).to_a
        on_hcb = comments_on(transaction_id)

        rows.each do |row|
          comment = on_hcb.find { |c| MatchComments.match_id_in(c["content"]) == row.match_id }
          if comment
            row.update!(
              status: :posted,
              hcb_comment_id: comment["id"],
              hcb_comment_url: MatchComments.hcb_comment_url(transaction_id, comment["id"]),
              posted_at: parse_time(comment["created_at"]) || Time.current,
              error: nil,
              checked_at: Time.current
            )
            found += 1
          else
            row.update!(checked_at: Time.current)
          end
        end
      end

      Result.new(checked: transaction_ids.size, found: found)
    end

    private

    # A transaction HCB no longer shows us is just not found this time; the
    # comment stays outstanding. An expired token is left to raise, since
    # logging in again is the only fix for that.
    def comments_on(transaction_id)
      Array(@client.comments(transaction_id))
    rescue OAuth2::Error => e
      raise unless e.response&.status.in?([ 403, 404 ])

      []
    end

    def parse_time(value)
      value && Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end
  end
end
