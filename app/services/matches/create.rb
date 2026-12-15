module Matches
  class Create
    Result = Struct.new(:success?, :match, :error, :status, keyword_init: true)

    # `transactions_by_id` only has to answer #amount (see
    # OrganizationLedger::Leg). `ledger` is what the match's HCB comments are
    # written from, when the organization has them on.
    def initialize(organization_id:, user:, incoming_ids:, outgoing_ids:, note:, transactions_by_id:, ledger: nil)
      @organization_id = organization_id
      @user = user
      @incoming_ids = incoming_ids
      @outgoing_ids = outgoing_ids
      @note = note
      @transactions_by_id = transactions_by_id
      @ledger = ledger
    end

    def call
      return failure("At least one of incoming_ids or outgoing_ids is required", :unprocessable_entity) if @incoming_ids.empty? && @outgoing_ids.empty?

      @incoming_ids.each do |id|
        t = @transactions_by_id[id]
        return failure("incoming_id #{id} is not a valid incoming transaction", :unprocessable_entity) unless t && !t.amount.negative?
      end
      @outgoing_ids.each do |id|
        t = @transactions_by_id[id]
        return failure("outgoing_id #{id} is not a valid outgoing transaction", :unprocessable_entity) unless t && t.amount.negative?
      end

      incoming_sum = @incoming_ids.sum { |id| @transactions_by_id[id].amount }
      outgoing_sum = @outgoing_ids.sum { |id| @transactions_by_id[id].amount }
      discrepancy = (incoming_sum + outgoing_sum).round(2)
      # Before the transaction opens, so it isn't held across a cache read.
      comment_transactions = transactions_for_comments

      match = nil
      comments = []
      ActiveRecord::Base.transaction(requires_new: true) do
        match = Match.create!(
          hcb_organization_id: @organization_id,
          note: @note,
          discrepancy_cents: (discrepancy * 100).round,
          created_by: @user
        )
        @incoming_ids.each do |id|
          match.match_transactions.create!(hcb_organization_id: @organization_id, hcb_transaction_id: id, direction: :incoming)
        end
        @outgoing_ids.each do |id|
          match.match_transactions.create!(hcb_organization_id: @organization_id, hcb_transaction_id: id, direction: :outgoing)
        end
        # Recorded with the match, so there is never a match that should have
        # comments and has no trace of them. Nothing unless the organization
        # has commenting turned on -- see MatchComments.
        comments = MatchComments::Record.new(match: match, user: @user, transactions_by_id: comment_transactions).call
      end

      post_comments(match, comments)

      Result.new(success?: true, match: match)
    rescue ActiveRecord::RecordNotUnique
      failure("One of these transactions was just matched by someone else. Refresh and try again.", :conflict)
    end

    private

    # A comment names each transaction by memo and date, which the legs this
    # was handed for validation don't carry -- they're an id and an amount.
    # Resolved from the drain only, as a backfill does, and only when
    # commenting is on: a match made with it off still never reads the
    # organization's full by-id history.
    def transactions_for_comments
      return @transactions_by_id unless @ledger && MatchComments.enabled?(@organization_id)

      (@incoming_ids + @outgoing_ids).uniq.index_with { |id| @ledger.transaction_by_id(id, remote: false) }.compact
    end

    # Posting happens in the background: the match is already saved, and
    # nobody confirming one should wait on a round trip to HCB per leg.
    def post_comments(match, comments)
      MatchComments.sync_later(match) if comments.any?(&:queued?)
    end

    def failure(error, status)
      Result.new(success?: false, error: error, status: status)
    end
  end
end
