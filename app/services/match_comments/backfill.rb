module MatchComments
  # Comments for the matches made before commenting was turned on.
  #
  #   mode: "post"   -- queue them all for posting through the API, as `user`
  #                     (the person who asked: it's their token, and their
  #                     decision). Past BACKFILL_LIMIT matches this needs
  #                     `confirm`, which is the "post them all anyway" choice.
  #   mode: "manual" -- record them for the list HCB engineering uploads, each
  #                     attributed to whoever made the match. Picked up again by
  #                     MatchComments::Verify once they appear on HCB.
  class Backfill
    MODES = %w[post manual].freeze

    Result = Struct.new(:success?, :error, :status, :matches, :comments, keyword_init: true)

    def initialize(organization_id:, user:, ledger:, mode:, confirm: false)
      @organization_id = organization_id
      @user = user
      @ledger = ledger
      @mode = mode.to_s
      @confirm = confirm
    end

    def call
      return failure("mode must be one of #{MODES.join(', ')}", :unprocessable_entity) unless MODES.include?(@mode)
      return failure("Turn on HCB admin comments first.", :unprocessable_entity) unless MatchComments.enabled?(@organization_id)

      created = []
      too_many = false
      ActiveRecord::Base.transaction do
        # Serializes two people pressing the button at once: whoever is second
        # waits here and then finds nothing left to backfill, rather than both
        # recording a comment for every match.
        OrganizationSetting.lock.find_by!(hcb_organization_id: @organization_id)
        matches = MatchComments.backfill_candidates(@organization_id)

        if @mode == "post" && matches.size > BACKFILL_LIMIT && !@confirm
          too_many = matches.size
          raise ActiveRecord::Rollback
        end

        by_id = transactions_by_id(matches)
        matches.each do |match|
          created << [ match, Record.new(
            match: match,
            user: @mode == "post" ? @user : match.created_by,
            transactions_by_id: by_id,
            status: @mode == "post" ? :queued : :held
          ).call ]
        end
      end

      if too_many
        return Result.new(success?: false, status: :conflict, matches: too_many,
                          error: "#{too_many} matches is more than #{BACKFILL_LIMIT}. Confirm to post them all anyway, or download the list instead.")
      end

      created.each { |match, _| SyncMatchCommentsJob.perform_later(match.id) } if @mode == "post"
      Result.new(success?: true, matches: created.size, comments: created.sum { |_, rows| rows.size })
    end

    private

    # Spelled out in each comment as the other side of the match. Only from the
    # drain -- a backfill of hundreds shouldn't cost an HCB request per leg; a
    # leg the drain doesn't know is named by its link alone.
    def transactions_by_id(matches)
      ids = matches.flat_map { |m| m.incoming_transaction_ids + m.outgoing_transaction_ids }.uniq
      ids.index_with { |id| @ledger.transaction_by_id(id, remote: false) }.compact
    end

    def failure(error, status) = Result.new(success?: false, error: error, status: status)
  end
end
