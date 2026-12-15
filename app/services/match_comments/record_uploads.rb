module MatchComments
  # Reads back the results file MatchComments::ConsoleScript saved on HCB and
  # marks each comment it names as posted, with where it is.
  #
  # Takes the file's text however it arrives: uploaded as it is, re-saved from
  # a spreadsheet (which drops the quotes), or pasted with a console's prompts
  # and a chat client's quoting around it, rows out of order or twice. Only
  # rows shaped like the script's are read, wherever they are in it -- its
  # columns are ConsoleScript::RESULT_COLUMNS, and none of the ones read here
  # can hold a comma or a line break, so they're read a line at a time.
  #
  # A row is taken at its word only as far as it agrees with what's recorded
  # here: the comment has to be one of this organization's, on the transaction
  # the row names. Anything else is reported back rather than recorded.
  class RecordUploads
    ROW = /^[\s>]*"?(\d+)"?,"?(txn_[A-Za-z0-9]+)"?,"?(cmt_[A-Za-z0-9]+)"?,"?(?:created|existing)"?/
    FAILED = /^[\s>]*"?(\d+)"?,"?([^",\r\n]*)"?,(?:"")?,"?error"?,(.*)$/

    # recorded: newly marked as on HCB.   already: were marked before this.
    # unknown:  rows naming a comment this organization doesn't have (any
    #           more) -- e.g. its transaction was since taken out of the match.
    # errors:   what the script itself couldn't add, in its own words.
    Result = Struct.new(:recorded, :already, :unknown, :errors, keyword_init: true)

    def initialize(organization_id:, text:)
      @organization_id = organization_id
      @text = text.to_s
    end

    def call
      found = @text.scan(ROW).uniq
      rows = MatchComment.for_organization(@organization_id).where(id: found.map(&:first)).includes(:match).index_by(&:id)

      result = Result.new(recorded: 0, already: 0, unknown: 0, errors: errors)
      removals = []
      found.each do |id, transaction_id, comment_id|
        row = rows[id.to_i]
        if row.nil? || row.hcb_transaction_id != transaction_id
          result.unknown += 1
        elsif row.on_hcb?
          result.already += 1
        else
          record(row, comment_id)
          removals << row.match if row.removing?
          result.recorded += 1
        end
      end

      removals.uniq.each { |match| MatchComments.sync_later(match) }
      result
    end

    private

    # A comment for a match that was undone while the list was out is on HCB
    # now and shouldn't be: recorded as there, and marked to be deleted.
    def record(row, comment_id)
      row.update!(
        status: row.match.undone? ? :removing : :posted,
        hcb_comment_id: comment_id,
        hcb_comment_url: MatchComments.hcb_comment_url(row.hcb_transaction_id, comment_id),
        posted_at: Time.current,
        checked_at: Time.current,
        error: nil
      )
    end

    def errors
      @text.scan(FAILED).uniq.map do |id, transaction_id, detail|
        message = detail.strip.sub(/\A"(.*)"\z/m, '\1').gsub('""', '"')
        { id: id.to_i, transaction_id: transaction_id, message: message }
      end
    end
  end
end
