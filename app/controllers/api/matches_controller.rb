class Api::MatchesController < ApplicationController
  include OrganizationScoped

  before_action :require_matcher_role!, only: [ :create, :update, :destroy, :prune ]

  def index
    ledger = OrganizationLedger.new(hcb_client, organization_id)
    matches = Match.active.for_organization(organization_id)
      .includes(:created_by, :hidden_by, :match_transactions, :adjustments).order(:id)

    # An HCB transaction can change value after it was matched (see
    # Matches::Resync), so the stored discrepancy -- and the balanced/unbalanced
    # bucket the frontend sorts on -- is re-derived from current amounts before
    # serializing. This is the check that covers a plain page load and the
    # reload that follows a sync; the single-transaction refresh runs its own.
    #
    # What it changed is reported alongside the matches, not just written. A
    # full reload exists precisely because someone suspects an older transaction
    # changed, and a match that quietly stopped balancing -- or lost a leg
    # entirely -- is the answer they were looking for. `match_changes` is the
    # one shape every surface reports that in; see Matches::Resync::Result.
    resync = Matches::Resync.new(ledger: ledger, matches: matches).call
    unresolved_ids = resync.unresolved_ids_by_match

    # A prune destroys leg rows and can undo a match outright, neither of which
    # the already-loaded records know about -- serializing them would report
    # legs that were just removed. Re-read instead.
    matches = matches.reload if resync.dropped.any?

    # One query for the whole page (see Matches::History.for_matches), which is
    # what lets every row say who last touched it without a query per row.
    histories = Matches::History.for_matches(matches)

    render json: {
      matches: matches.map { |m| serialize(m, ledger, history: histories[m.id], unresolved_ids: unresolved_ids[m.id]) },
      match_changes: resync.match_changes
    }
  end

  # Applies the leg drops #index declined to, when the safety valve tripped.
  #
  # A resync won't drop legs en masse on its own (see
  # Matches::Resync#safe_to_prune?): a drain that came back short looks exactly
  # like HCB having lost hundreds of transactions, and the destructive reading
  # of that is the wrong one to guess at. But when it really has happened, the
  # matches would otherwise stay flagged forever with no way to act on them --
  # so this is the "yes, I looked, apply it" button. Matcher role, because it
  # edits confirmed matches.
  def prune
    ledger = OrganizationLedger.new(hcb_client, organization_id)
    matches = Match.active.for_organization(organization_id)
      .includes(:created_by, :hidden_by, :match_transactions, :adjustments).order(:id)
    # Scoped to one match when the caller names it -- which is how the matcher
    # asks, from the flag on the row itself. Forcing the whole organization at
    # once is available but is not what a person clicking one badge meant.
    matches = matches.where(id: params[:id]) if params[:id].present?

    resync = Matches::Resync.new(ledger: ledger, matches: matches, force_prune: true).call

    render json: { match_changes: resync.match_changes }
  end

  # Everything about one match, for the detail popup: its legs as full
  # transactions (rather than bare ids the caller has to already hold), who
  # made it, who last changed it, and the whole change history behind it.
  #
  # Undone matches are readable here, unlike everywhere else, because this is
  # the one view where "what happened to it" is the question -- a link to a
  # match someone undid should explain that rather than 404.
  def show
    match = Match.for_organization(organization_id)
      .includes(:created_by, :undone_by, :hidden_by, :match_transactions, :adjustments, :match_comments)
      .find_by(id: params[:id])
    return render json: { error: "Match not found." }, status: :not_found unless match

    ledger = OrganizationLedger.new(hcb_client, organization_id)
    Matches::Resync.new(ledger: ledger, matches: [ match ]).call unless match.undone?

    history = Matches::History.for_match(match)

    render json: serialize(match, ledger, history: history).merge(
      undone_at: match.undone_at&.iso8601,
      undone_by_name: match.undone_by && display_name(match.undone_by),
      adjustments: match.adjustments.map { |a| { memo: a.memo, amount: a.amount_cents / 100.0 } },
      # The admin comments this match asked for on HCB, and where each one is
      # (see MatchComments). Empty for any match made with commenting off.
      comments: match.match_comments.sort_by(&:id).map(&:as_json),
      transactions: referenced_transactions(match, history, ledger),
      history: history.entries.map(&:as_json)
    )
  end

  def create
    incoming_ids = Array(params[:incoming_ids]).map(&:to_s)
    outgoing_ids = Array(params[:outgoing_ids]).map(&:to_s)

    # The legs being matched almost always came from the ledger the frontend
    # already rendered, so look them up there (served from the cached org
    # drain) instead of hitting HCB per id -- one HCB round trip per leg,
    # serialized, was adding seconds to a "simple" match. A leg that isn't in
    # this organization's drain is rejected rather than fetched from HCB; see
    # OrganizationLedger#write_legs_by_id.
    ledger = OrganizationLedger.new(hcb_client, organization_id)
    by_id = ledger.write_legs_by_id(incoming_ids + outgoing_ids)

    result = Matches::Create.new(
      organization_id: organization_id,
      user: current_user,
      incoming_ids: incoming_ids,
      outgoing_ids: outgoing_ids,
      note: params[:note].to_s,
      transactions_by_id: by_id,
      ledger: ledger
    ).call

    if result.success?
      # Full serialized match, not just id/discrepancy, so the frontend can
      # splice it straight into its local match list instead of re-fetching
      # (and re-rendering) everything via a full reload.
      render json: serialize(result.match, ledger), status: :created
    else
      render json: { error: result.error }, status: result.status
    end
  end

  # Partial by design: a field that wasn't sent is left as it stands. The
  # matcher's edit flow sends the legs and the note together; the match popup's
  # note editor sends only a note, and must not disturb what the match pairs.
  def update
    match = Match.active.for_organization(organization_id).find_by(id: params[:id])
    incoming_ids = params.key?(:incoming_ids) ? Array(params[:incoming_ids]).map(&:to_s) : nil
    outgoing_ids = params.key?(:outgoing_ids) ? Array(params[:outgoing_ids]).map(&:to_s) : nil
    note = params.key?(:note) ? params[:note].to_s : nil
    hidden = params.key?(:hidden) ? ActiveModel::Type::Boolean.new.cast(params[:hidden]) : nil

    ledger = OrganizationLedger.new(hcb_client, organization_id)
    # Nothing to resolve for a note-only save. Otherwise it's every leg the
    # match will have afterwards -- including the side that wasn't sent, whose
    # amounts still count toward the discrepancy.
    by_id = if match && (incoming_ids || outgoing_ids)
      ids = (incoming_ids || match.incoming_transaction_ids) + (outgoing_ids || match.outgoing_transaction_ids)
      ledger.write_legs_by_id(ids, existing: match.incoming_transaction_ids + match.outgoing_transaction_ids)
    else
      {}
    end

    result = Matches::Update.new(
      match: match,
      user: current_user,
      incoming_ids: incoming_ids,
      outgoing_ids: outgoing_ids,
      note: note,
      hidden: hidden,
      transactions_by_id: by_id,
      ledger: ledger
    ).call

    if result.success?
      # With the history, so the popup that just saved a note can redraw its
      # "last edited by" line and its change log from this response rather than
      # fetching the match again.
      history = Matches::History.for_match(result.match)
      render json: serialize(result.match, ledger, history: history).merge(
        history: history.entries.map(&:as_json)
      )
    else
      render json: { error: result.error }, status: result.status
    end
  end

  def destroy
    match = Match.active.for_organization(organization_id).find_by(id: params[:id])
    result = Matches::Undo.new(match: match, user: current_user).call

    if result.success?
      render json: { ok: true }
    else
      render json: { error: result.error }, status: result.status
    end
  end

  private

  def serialize(m, ledger, history: nil, unresolved_ids: nil)
    incoming_ids = m.incoming_transaction_ids
    outgoing_ids = m.outgoing_transaction_ids
    {
      id: m.id,
      incoming_ids: incoming_ids,
      outgoing_ids: outgoing_ids,
      note: m.note,
      discrepancy: m.discrepancy_cents / 100.0,
      created_by_name: display_name(m.created_by),
      created_at: m.created_at.iso8601,
      conflict: ledger.classify(incoming_ids + outgoing_ids) == :overlapping,
      undone: m.undone?,
      # Listed either way -- the frontend is what decides whether hidden
      # matches are on screen, and it can only offer to show them if it was
      # told they exist.
      hidden: m.hidden?,
      hidden_at: m.hidden_at&.iso8601,
      hidden_by_name: m.hidden_by && display_name(m.hidden_by),
      # Legs that don't resolve and were left in place (see
      # Matches::Resync#safe_to_prune?). Always present so the frontend can flag
      # the row without cross-referencing match_changes, and so the flag survives
      # re-renders after the sync note has gone.
      unresolved_ids: unresolved_ids || [],
      **last_edit_fields(history)
    }
  end

  # Who last touched the match and when, or nothing at all for one nobody has
  # touched since it was made -- which is most of them, and why the frontend
  # gets an explicit `edited` rather than having to infer it from timestamps.
  def last_edit_fields(history)
    edit = history&.last_edit
    return { edited: false } unless edit

    {
      edited: true,
      last_edited_at: edit.at.iso8601,
      last_edited_by_name: edit.actor_name,
      last_edited_action: edit.action.to_s
    }
  end

  # Every transaction the popup has to name: the match's own legs, plus the
  # ones its history mentions adding or removing, which by definition are no
  # longer legs and so wouldn't be resolved by anything else.
  #
  # Legs older than HCB's drained window are resolved through the ledger's
  # remote fallback, same as the matcher's own transaction list does it -- a
  # match from two years ago still has to name what it paired. Reading is the
  # permissive side on purpose: every leg had to be inside this organization's
  # drain to be stored in the first place (OrganizationLedger#write_legs_by_id),
  # so the fallback is re-resolving an id this organization already vouched
  # for, not accepting a new one. A leg it still can't resolve is reported
  # unresolved; the popup says so in place of the memo.
  def referenced_transactions(match, history, ledger)
    ids = (match.incoming_transaction_ids + match.outgoing_transaction_ids).uniq +
      history.entries.flat_map { |e| e.changes.filter_map { |c| c[:transaction_id] } }

    ids.uniq.index_with { |id| ledger.transaction_by_id(id) }
      .compact.transform_values(&:as_json)
  end

  def display_name(user) = user.name.presence || user.email
end
