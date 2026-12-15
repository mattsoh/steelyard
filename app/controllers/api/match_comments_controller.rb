# The matcher's controls for commenting on HCB when a match is made: whether
# it's on for this organization, the backfill of matches made before it was,
# the list for HCB engineering, and checking HCB for what's been uploaded from
# it. See MatchComments.
class Api::MatchCommentsController < ApplicationController
  include OrganizationScoped

  # Turning it on, or backfilling, makes Steelyard write to HCB on everyone's
  # behalf, so it's a manager's call -- same bar as moving the cutoff.
  before_action :require_manager_role!, only: [ :update, :backfill ]
  before_action :require_matcher_role!, only: [ :export, :uploaded ]
  # Turning it on starts a backfill, and a backfill counts and describes
  # transactions from the organization's synced history -- mid-sync that
  # history is partial. The matcher locks its switch until the sync lands;
  # this is the same rule for anything that calls the endpoint directly.
  # Turning it off reads nothing, so it's always allowed. One declaration on
  # purpose: Rails keeps only the last of two callbacks with the same name.
  before_action :require_synced!, if: :needs_synced_history?

  def show
    render json: status_json
  end

  def update
    enabled = ActiveModel::Type::Boolean.new.cast(params[:enabled])
    return render json: { error: "enabled must be true or false" }, status: :unprocessable_entity if enabled.nil?

    setting = OrganizationSetting.find_or_initialize_by(hcb_organization_id: organization_id)
    setting.match_comments_enabled = enabled
    setting.updated_by = current_user
    setting.save!

    render json: status_json
  rescue ActiveRecord::RecordNotUnique
    render json: { error: "Someone else just changed this setting. Refresh and try again." }, status: :conflict
  end

  def backfill
    result = MatchComments::Backfill.new(
      organization_id: organization_id,
      user: current_user,
      ledger: OrganizationLedger.new(hcb_client, organization_id),
      mode: params[:mode],
      confirm: ActiveModel::Type::Boolean.new.cast(params[:confirm])
    ).call

    if result.success?
      render json: { backfilled: { matches: result.matches, comments: result.comments }, **status_json }
    else
      render json: { error: result.error, **status_json }, status: result.status
    end
  end

  # The comments that have to reach HCB by hand, as rows for the page to turn
  # into a CSV (see csv.js -- every export here is built in the browser). By
  # default only the ones no earlier download carried, each stamped as exported
  # on the way out so the next download doesn't repeat them; `all` re-sends
  # everything still outstanding, for a file that got lost.
  #
  # A POST because of that stamp: it changes what the next call returns.
  def export
    rows = MatchComments::Export.new(
      organization_id: organization_id,
      ledger: OrganizationLedger.new(hcb_client, organization_id),
      all: ActiveModel::Type::Boolean.new.cast(params[:all])
    ).call

    render json: { comments: rows, csv: (MatchComments::Export.csv(rows) if rows.any?), **status_json }
  end

  # The results file MatchComments::ConsoleScript saved on HCB, as text: marks each comment
  # it names as posted. See MatchComments::RecordUploads.
  def uploaded
    result = MatchComments::RecordUploads.new(organization_id: organization_id, text: params[:text]).call
    render json: { **result.to_h, **status_json }
  end

  # Looks on HCB for comments from the list that have since been uploaded. The
  # matcher calls this alongside every "Check for new"; it reads, and only
  # marks rows in this app as found, so any member of the organization can.
  def verify
    result = MatchComments::Verify.new(client: hcb_client, organization_id: organization_id).call
    render json: { checked: result.checked, found: result.found, **status_json }
  end

  private

  def needs_synced_history?
    action_name == "backfill" || (action_name == "update" && ActiveModel::Type::Boolean.new.cast(params[:enabled]))
  end

  def require_synced!
    return unless OrganizationLedger.new(hcb_client, organization_id).draining?

    render json: { error: "This organization's transactions are still syncing from HCB. Try again once they've finished.", **status_json },
           status: :conflict
  end

  # `can_change` so the page can say why the switch won't move, rather than
  # leaving a control that silently does nothing.
  def status_json
    MatchComments.status(organization_id).merge(can_change: @current_role == "manager")
  end
end
