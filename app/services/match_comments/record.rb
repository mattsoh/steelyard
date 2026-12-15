module MatchComments
  # Writes the MatchComment rows for one match: one per leg, attributed to
  # `user`. `queued` rows are for SyncMatchCommentsJob to post; `held` rows
  # are a backfill someone chose to hand to HCB engineering instead.
  #
  # Only records -- posting is SyncMatchCommentsJob's, so confirming a match
  # never waits on HCB. Returns the rows (none when the organization has
  # commenting off).
  class Record
    # How many transactions per side a comment's table spells out before
    # trailing off; a comment is a pointer to the match, not a copy of it.
    MAX_LISTED = 15

    def initialize(match:, user:, transactions_by_id:, status: :queued)
      @match = match
      @user = user
      @transactions_by_id = transactions_by_id
      @status = status
    end

    def call
      return [] unless MatchComments.enabled?(@match.hcb_organization_id)

      incoming = @match.incoming_transaction_ids
      outgoing = @match.outgoing_transaction_ids
      (incoming + outgoing).map { |id| create(id) }
    end

    def create(transaction_id)
      @match.match_comments.create!(
        hcb_organization_id: @match.hcb_organization_id,
        hcb_transaction_id: transaction_id,
        user: @user,
        content: content(transaction_id),
        status: @status
      )
    end

    # The comment for one of the match's transactions, as it reads now. Public
    # so MatchComments::Refresh can rebuild comments that haven't reached HCB.
    #
    # Markdown -- HCB renders comments with Redcarpet, tables on. One table,
    # incoming against outgoing, each transaction a link to itself on HCB and
    # the one this comment sits on in bold, totals underneath, then the
    # difference. Plain enough to read in the notification email too, which
    # renders the same markdown.
    def content(transaction_id)
      incoming = @match.incoming_transaction_ids
      outgoing = @match.outgoing_transaction_ids
      this_side, other_side = incoming.include?(transaction_id) ? [ "incoming", "outgoing" ] : [ "outgoing", "incoming" ]
      other_total = sum(this_side == "incoming" ? outgoing : incoming)

      lines = []
      lines << "**Matched in Steelyard** by #{md_text(matcher_name)} · #{match_link} · #{balance_text}"
      lines << ""
      lines << "This #{this_side} transaction (#{money(amount_of(transaction_id))}) was matched against " \
               "**#{money(other_total.abs)}** of #{other_side}."
      lines << ""
      lines << "| Incoming | Outgoing |"
      lines << "| --- | --- |"
      left = cells(incoming, transaction_id)
      right = cells(outgoing, transaction_id)
      [ left.size, right.size ].max.times { |i| lines << "| #{left[i]} | #{right[i]} |" }
      lines << "| **Total: #{money(sum(incoming))}** | **Total: #{money(sum(outgoing))}** |"
      lines << ""
      lines << "_#{MatchComments::FOOTER}_"
      # Last, and labelled: the person's own words about the match, where a
      # reader finishing the comment lands. (The upload check finds the footer
      # anywhere in the text, so it needn't be the final line.) Line breaks in
      # the note survive -- HCB renders comments with hard_wrap.
      if @match.note.present?
        lines << ""
        lines << "**Note:** #{@match.note.strip.lines.map { |line| md_text(line.chomp) }.join("\n")}"
      end
      # Below everything, the note included: in development none of the above
      # is to be taken at its word.
      if (disclaimer = MatchComments.test_disclaimer)
        lines << ""
        lines << disclaimer
      end
      lines.join("\n")
    end

    private

    # One side's cells. Long sides trail off rather than turning the comment
    # into the whole ledger; an empty side says so rather than leaving a blank
    # column that reads like something failed to load.
    def cells(ids, current_id)
      return [ "_none_" ] if ids.empty?

      cells = ids.first(MAX_LISTED).map { |id| transaction_cell(id, bold: id == current_id) }
      cells << "_and #{ids.size - MAX_LISTED} more_" if ids.size > MAX_LISTED
      cells
    end

    # "Memo ($12.34)", linking to the transaction on HCB. Dated in the link's
    # title, so it's a hover away without widening the table.
    def transaction_cell(id, bold:)
      t = @transactions_by_id[id]
      name = t&.memo.presence || MatchComments.hcb_code_label(id)
      text = "#{md_text(name)} (#{t ? money(t.amount) : 'amount unknown'})"
      url = MatchComments.hcb_transaction_url(id)
      title = t&.date.present? ? %( "#{t.date}") : ""
      cell = url ? "[#{text}](#{url}#{title})" : text
      bold ? "**#{cell}**" : cell
    end

    def match_link
      url = MatchComments.match_url(@match)
      url ? "[match #{@match.id}](#{url})" : "match #{@match.id}"
    end

    def matcher_name
      creator = @match.created_by
      creator.name.presence || creator.email.presence || "someone"
    end

    def balance_text
      return "✅ balanced" if @match.discrepancy_cents.zero?

      "⚠️ off by #{money((@match.discrepancy_cents / 100.0).abs)}"
    end

    def amount_of(id) = @transactions_by_id[id]&.amount || 0
    def sum(ids) = ids.sum { |id| amount_of(id) }

    # Text from HCB or a person (memos, names, the note) set down as literal
    # text: markdown's own characters escaped, a pipe swapped for a lookalike
    # so it can't split a table cell, and a # before digits split with a
    # zero-width space so HCB doesn't turn "Invoice #12" into a link: its
    # markdown renderer makes any #<digits> an in-page link
    # (MarkdownService#preprocess, there for expense report line items), which
    # here would point nowhere. Same reason the header says "match 42", not
    # "match #42".
    def md_text(value)
      value.to_s
        .gsub(/[\\`*_{}\[\]()<>!~]/) { |c| "\\#{c}" }
        .tr("|", "¦")
        .gsub(/#(?=\d)/, "#\u200B")
    end

    def money(amount) = ActiveSupport::NumberHelper.number_to_currency(amount)
  end
end
