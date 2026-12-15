module Mcp
  # What an MCP client can do with a Steelyard token. Each tool is a thin
  # binding over PublicApi::Operations -- the same operations the v1 REST API
  # exposes, so a tool can't quietly answer differently from the endpoint
  # beside it.
  #
  # Descriptions say *when* to reach for a tool, not just what it does: that is
  # what a model reads to decide, and vague descriptions are the usual reason a
  # tool goes unused (or gets used for the wrong thing).
  module Tools
    # `effect` is what calling the tool can do, which a client reads (as the
    # annotations below) to decide what it may run without asking its user:
    #   :read    -- changes nothing anywhere
    #   :write   -- adds to or adjusts Steelyard's record; nothing is lost
    #   :rewrite -- can replace or remove something that was there
    Tool = Struct.new(:name, :title, :description, :input_schema, :handler, :effect, keyword_init: true) do
      def annotations
        return { readOnlyHint: true } if effect == :read

        { readOnlyHint: false, destructiveHint: effect == :rewrite }
      end
    end

    # Said on every tool that can end up writing to HCB, in the same words, so
    # a model weighing one of them knows the write isn't confined to Steelyard.
    COMMENTS_NOTE = "If the organization has HCB admin comments turned on (see get_match_comments)".freeze

    ORGANIZATION_ID = {
      type: "string",
      description: "HCB organization id or slug, e.g. \"org_1a2b\" or \"hq-clearinghouse\". Get one from list_organizations."
    }.freeze

    ALL = [
      Tool.new(
        name: "list_organizations",
        effect: :read,
        title: "List organizations",
        description: "List the HCB organizations this token's owner belongs to, with their ids and slugs. " \
                     "Call this first when you don't already have an organization id for the other tools.",
        input_schema: { type: "object", properties: {}, additionalProperties: false },
        handler: ->(ops, _args) { { organizations: ops.organizations } }
      ),

      Tool.new(
        name: "get_reconciliation_summary",
        effect: :read,
        title: "Reconciliation summary",
        description: "Where one organization's reconciliation stands: the zero-balance cutoff date, how many " \
                     "transactions are still unmatched on each side and for how much, and how many confirmed " \
                     "matches balance versus don't. Call this before listing anything — it's one request and it " \
                     "tells you whether there is work to do at all.",
        input_schema: {
          type: "object",
          properties: { organization_id: ORGANIZATION_ID },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.summary(args["organization_id"]) }
      ),

      Tool.new(
        name: "list_transactions",
        effect: :read,
        title: "List transactions",
        description: "Search an organization's transactions. Defaults to the working set (everything after the " \
                     "zero-balance cutoff) since that's what the reconciliation is about. Use status=\"unmatched\" " \
                     "to find work to do, and the amount and date filters to hunt for the counterpart of a " \
                     "specific transaction — an incoming transfer is usually matched by one or more outgoing ones " \
                     "of the same total, close in time.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            status: { type: "string", enum: %w[all unmatched matched], description: "Filter by whether the transaction is already part of a match. Default \"all\"." },
            direction: { type: "string", enum: %w[in out], description: "\"in\" for money received, \"out\" for money sent." },
            query: { type: "string", description: "Case-insensitive substring of the memo or the HCB code." },
            after: { type: "string", description: "Only transactions on or after this date (YYYY-MM-DD)." },
            before: { type: "string", description: "Only transactions on or before this date (YYYY-MM-DD)." },
            min_amount: { type: "number", description: "Minimum absolute amount in dollars — sign is ignored, so 250 matches both a $250 donation and a -$250 grant." },
            max_amount: { type: "number", description: "Maximum absolute amount in dollars." },
            include_before_cutoff: { type: "boolean", description: "Include settled history from before the cutoff. Default false." },
            limit: { type: "integer", description: "Maximum rows to return (default 50, max 500)." },
            offset: { type: "integer", description: "Rows to skip, for paging through `total`." }
          },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) {
          ops.transactions(
            args["organization_id"],
            status: args["status"] || "all",
            direction: args["direction"],
            query: args["query"],
            after: args["after"],
            before: args["before"],
            min_amount: args["min_amount"],
            max_amount: args["max_amount"],
            include_before_cutoff: args["include_before_cutoff"],
            limit: args["limit"],
            offset: args["offset"].to_i
          )
        }
      ),

      Tool.new(
        name: "get_transaction",
        effect: :read,
        title: "Get transaction",
        description: "Everything known about one transaction: amount, dates, memo, the reason the sender gave, " \
                     "who sent or received it, its category and status, and the match it belongs to if any. " \
                     "Call this when a row from list_transactions looks like a candidate and you need the detail " \
                     "to be sure.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            transaction_id: { type: "string", description: "HCB transaction id, e.g. \"txn_1a2b\"." }
          },
          required: [ "organization_id", "transaction_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.transaction(args["organization_id"], args["transaction_id"]) }
      ),

      Tool.new(
        name: "list_matches",
        effect: :read,
        title: "List matches",
        description: "The confirmed matches, each with its legs spelled out and its current discrepancy. " \
                     "Use status=\"unbalanced\" to review the ones that don't add up — those are the matches " \
                     "someone needs to look at, either because a leg is missing or because HCB changed an " \
                     "amount after the match was made.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            status: { type: "string", enum: %w[all balanced unbalanced], description: "Default \"all\"." },
            limit: { type: "integer", description: "Maximum matches to return (default 50, max 500)." },
            offset: { type: "integer", description: "Matches to skip, for paging through `total`." }
          },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) {
          ops.matches(args["organization_id"], status: args["status"] || "all", limit: args["limit"], offset: args["offset"].to_i)
        }
      ),

      Tool.new(
        name: "get_match",
        effect: :read,
        title: "Get match",
        description: "One match in full, with its change history: who made it, who has edited it since, what each " \
                     "of those edits did to the legs and the discrepancy, and which changes the app made on its own " \
                     "because HCB restated a transaction. Call this before undoing or re-doing somebody else's " \
                     "match — an unbalanced match that someone has already edited twice is usually a disagreement " \
                     "to read, not a mistake to correct. Works on undone matches too, which is how you find out what " \
                     "one used to pair. Also lists the admin comments the match asked for on HCB, with a link to " \
                     "each one that's there.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            match_id: { type: "integer", description: "Steelyard match id, from list_matches, create_match, or a transaction's match_id." }
          },
          required: [ "organization_id", "match_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.match(args["organization_id"], args["match_id"]) }
      ),

      Tool.new(
        name: "create_match",
        effect: :write,
        title: "Create match",
        description: "Record that these incoming transactions account for these outgoing ones — the same action " \
                     "as confirming a match in the Steelyard UI, attributed to this token's owner and visible to " \
                     "everyone else working on the organization. A match whose sides don't sum to zero is saved " \
                     "as a discrepancy rather than rejected, so check the totals before calling unless you mean " \
                     "to flag one. Requires the member or manager role; it can be reversed with undo_match. " \
                     "#{COMMENTS_NOTE}, this also posts an admin-only comment on each of the match's " \
                     "transactions on HCB, as this token's owner.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            incoming_ids: { type: "array", items: { type: "string" }, description: "Ids of the money-in transactions. May be empty, but not together with outgoing_ids." },
            outgoing_ids: { type: "array", items: { type: "string" }, description: "Ids of the money-out transactions." },
            note: { type: "string", description: "Optional note explaining the match, shown alongside it in the UI." }
          },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) {
          ops.create_match(
            args["organization_id"],
            incoming_ids: args["incoming_ids"],
            outgoing_ids: args["outgoing_ids"],
            note: args["note"]
          )
        }
      ),

      Tool.new(
        name: "update_match",
        effect: :rewrite,
        title: "Update match",
        description: "Change a match that already exists: add or remove legs, or write a note explaining it. " \
                     "Prefer this over undo_match plus create_match when the match is broadly right — filling in " \
                     "the outgoing leg an unbalanced match is missing keeps one match with its history intact, " \
                     "where undoing and re-creating leaves the original as an undone stub and loses the thread. " \
                     "Only what you send changes: omit a field and it stays as it is, so a note can be added " \
                     "without restating the legs. Sending a side REPLACES that whole side — to add one " \
                     "transaction, send the ids the match already has plus the new one, from get_match. Sending " \
                     "[] empties that side. `hidden` takes the match out of the matcher's lists without " \
                     "changing what it pairs — for a discrepancy that's understood and isn't money anyone has to " \
                     "find. Requires the member or manager role. #{COMMENTS_NOTE}, the comments the match already " \
                     "has there are rewritten to say what it is now, a transaction you add gets one, and one you " \
                     "remove has its comment deleted.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            match_id: { type: "integer", description: "Steelyard match id, from list_matches or create_match." },
            incoming_ids: { type: "array", items: { type: "string" }, description: "The complete new set of money-in transaction ids. Omit to leave the incoming side untouched." },
            outgoing_ids: { type: "array", items: { type: "string" }, description: "The complete new set of money-out transaction ids. Omit to leave the outgoing side untouched." },
            note: { type: "string", description: "Replaces the existing note. Omit to leave it alone; send \"\" to clear it." },
            hidden: { type: "boolean", description: "true hides the match from the matcher's lists, false puts it back. Omit to leave it as it is. It still counts in every total either way." }
          },
          required: [ "organization_id", "match_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) {
          ops.update_match(
            args["organization_id"], args["match_id"],
            incoming_ids: args["incoming_ids"],
            outgoing_ids: args["outgoing_ids"],
            note: args["note"],
            hidden: args["hidden"]
          )
        }
      ),

      Tool.new(
        name: "undo_match",
        effect: :rewrite,
        title: "Undo match",
        description: "Undo a match, freeing its transactions to be matched again. Use it when the match pairs the " \
                     "wrong things altogether — if it's merely incomplete or mislabelled, update_match fixes it " \
                     "in place and keeps the history. Requires the member or manager role. Any admin comments " \
                     "the match left on its transactions on HCB are deleted along with it.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            match_id: { type: "integer", description: "Steelyard match id, from list_matches or create_match." }
          },
          required: [ "organization_id", "match_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.undo_match(args["organization_id"], args["match_id"]) }
      ),

      Tool.new(
        name: "get_match_comments",
        effect: :read,
        title: "HCB comment status",
        description: "Whether this organization leaves an admin-only comment on HCB for every match made, and where " \
                     "those comments stand: how many are posted, how many are still being posted, how many are " \
                     "waiting on a list for HCB engineering to upload by hand, and how many earlier matches have no " \
                     "comment yet (`backfill`). Call this before create_match if it matters whether the match will " \
                     "write to HCB, and before changing any of it with the tools below.",
        input_schema: {
          type: "object",
          properties: { organization_id: ORGANIZATION_ID },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.match_comments(args["organization_id"]) }
      ),

      Tool.new(
        name: "set_match_comments",
        effect: :write,
        title: "Turn HCB comments on or off",
        description: "Turn HCB admin comments on or off for a whole organization. While on, every match anyone " \
                     "confirms there — in the UI or through these tools — posts an admin-only comment on each of " \
                     "its transactions on HCB, as the person who made it. This is a standing setting for everyone " \
                     "working on the organization, not a choice about one match: only change it when the person " \
                     "you're working for has asked for exactly that. Turning it on comments on nothing by itself; " \
                     "matches made earlier are backfill_match_comments. Turning it off stops new comments, and " \
                     "the ones already on HCB still follow their matches. Requires the manager role.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            enabled: { type: "boolean", description: "true to turn commenting on, false to turn it off." }
          },
          required: [ "organization_id", "enabled" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.set_match_comments(args["organization_id"], enabled: args["enabled"]) }
      ),

      Tool.new(
        name: "backfill_match_comments",
        effect: :write,
        title: "Comment on earlier matches",
        description: "Comment on the matches made before HCB commenting was turned on — the `backfill` figure from " \
                     "get_match_comments. mode=\"post\" posts them through HCB's API as this token's owner, one " \
                     "at a time in the background; past #{MatchComments::BACKFILL_LIMIT} matches it's refused unless " \
                     "confirm is true, because that many posts lean on a rate limit all of Steelyard shares. " \
                     "mode=\"manual\" posts nothing: it puts them on a list for HCB engineering to upload in bulk " \
                     "(export_match_comments), which is the better choice for a large backfill. Say how many " \
                     "comments it will be and ask before running either. Requires the manager role, and commenting " \
                     "has to be on.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            mode: { type: "string", enum: MatchComments::Backfill::MODES, description: "\"post\" to post through HCB's API now; \"manual\" to put them on the list for HCB engineering." },
            confirm: { type: "boolean", description: "Only for mode=\"post\" past #{MatchComments::BACKFILL_LIMIT} matches: true to post them all anyway. Default false." }
          },
          required: [ "organization_id", "mode" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.backfill_match_comments(args["organization_id"], mode: args["mode"], confirm: args["confirm"]) }
      ),

      Tool.new(
        name: "export_match_comments",
        effect: :write,
        title: "List comments for HCB engineering",
        description: "The comments that have to reach HCB by hand — a manual backfill, plus any HCB refused — as " \
                     "rows to give HCB engineering: the HCB code each goes on, its text, and the HCB user to post " \
                     "it as. `csv` is that list as a file, and `script` is the fixed Ruby script that reads it on " \
                     "HCB's production Rails console: hand both over unchanged (save `csv` as a .csv file), and give " \
                     "the contents of the results file the script saves to record_uploaded_match_comments. Each comment is handed out once: calling this marks what it returns as handed over, " \
                     "so the next call returns only newer ones, and check_match_comments starts looking for " \
                     "them on HCB. Pass all=true to get everything still outstanding again, for a list that got " \
                     "lost. Don't call it just to look — get_match_comments has the counts. Requires the member " \
                     "or manager role.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            all: { type: "boolean", description: "Include comments an earlier export already carried. Default false." }
          },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.export_match_comments(args["organization_id"], all: args["all"]) }
      ),

      Tool.new(
        name: "record_uploaded_match_comments",
        effect: :write,
        title: "Record uploaded comments",
        description: "Record that comments from the engineering list are now on HCB, from the results file the " \
                     "export_match_comments script saved when HCB engineering ran it (a small CSV, one row per " \
                     "comment). Pass that file's contents as they are; only the rows the script wrote are read. Each " \
                     "comment it names is marked posted with a link to it. Answers with how many were newly " \
                     "recorded, how many already were, and anything the script reported it couldn't add. Requires " \
                     "the member or manager role.",
        input_schema: {
          type: "object",
          properties: {
            organization_id: ORGANIZATION_ID,
            text: { type: "string", description: "The contents of the results file the script saved, as they are." }
          },
          required: [ "organization_id", "text" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.record_uploaded_match_comments(args["organization_id"], text: args["text"]) }
      ),

      Tool.new(
        name: "check_match_comments",
        effect: :write,
        title: "Check HCB for uploaded comments",
        description: "Look on HCB for comments from the engineering list that have since been uploaded, and mark " \
                     "the ones found as posted. Checks up to #{MatchComments::Verify::DEFAULT_LIMIT} transactions a " \
                     "call, least recently checked first, so a long list takes several calls — keep going while " \
                     "`awaiting_upload` is above zero and `found` is too. Changes nothing on HCB.",
        input_schema: {
          type: "object",
          properties: { organization_id: ORGANIZATION_ID },
          required: [ "organization_id" ],
          additionalProperties: false
        },
        handler: ->(ops, args) { ops.verify_match_comments(args["organization_id"]) }
      )
    ].freeze

    BY_NAME = ALL.index_by(&:name).freeze

    # The wire shape of tools/list. `title` is a display name for clients that
    # show one; `name` stays the identifier a call is dispatched on.
    def self.definitions
      ALL.map do |tool|
        {
          name: tool.name, title: tool.title, description: tool.description, inputSchema: tool.input_schema,
          # The display name again, where clients written against the older
          # revision look for it.
          annotations: tool.annotations.merge(title: tool.title)
        }
      end
    end

    def self.find(name) = BY_NAME[name.to_s]
  end
end
