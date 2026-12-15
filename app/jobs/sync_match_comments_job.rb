# Makes HCB agree with what a match's comments are recorded as (see
# MatchComments): posts the queued ones, rewrites the ones an edit to the match
# left out of date, and deletes the ones for a match that was undone or a
# transaction an edit took out of it.
#
# Each row is settled as soon as HCB answers for it, so a job that dies partway
# leaves an accurate record and a second run can't post the same comment twice.
#
# A comment that can't be posted is not retried: it's marked `failed` and goes
# on the list for HCB engineering, the route that doesn't depend on anyone's
# token. One that can't be rewritten or deleted has no such route -- it stays
# as it is, with the reason on the row, and is tried again whenever this next
# runs for the match.
class SyncMatchCommentsJob < ApplicationJob
  queue_as :default

  REFUSALS = [ Hcb::TokenExpiredError, OAuth2::Error, Faraday::Error, JSON::ParserError ].freeze

  # `actor_id` is whoever changed the match, when someone did: an edit or a
  # deletion on HCB is theirs, and is made with their token first.
  def perform(match_id, actor_id = nil)
    match = Match.find_by(id: match_id)
    return unless match

    actor = actor_id && User.find_by(id: actor_id)
    comments = match.match_comments.pending.includes(:user).order(:id).to_a

    comments.each do |comment|
      if comment.removing?
        remove(comment, actor)
      elsif match.undone?
        # Undone before this got to it. Nothing to announce any more, and
        # anything that did reach HCB is announcing a match that's gone.
        comment.queued? ? comment.destroy! : remove(comment, actor)
      elsif comment.outdated?
        revise(comment, actor)
      else
        post(comment)
      end
    end
  end

  private

  def post(comment)
    response = Hcb::Client.new(comment.user).create_comment(
      comment.hcb_transaction_id, content: comment.content, admin_only: true
    )
    comment_id = response["id"]
    comment.update!(
      status: :posted,
      hcb_comment_id: comment_id,
      hcb_comment_url: MatchComments.hcb_comment_url(comment.hcb_transaction_id, comment_id),
      posted_at: Time.current,
      error: nil
    )
  rescue *REFUSALS => e
    comment.update!(status: :failed, error: e.message.to_s.truncate(500))
  end

  # Overwrites the comment with what it reads now. HCB keeps every version of
  # a comment, so what it used to say is there for anyone who wants it.
  def revise(comment, actor)
    gone = comment.hcb_comment_id.blank? ||
      on_hcb(comment, actor) { |client| client.update_comment(comment.hcb_comment_id, content: comment.content) } == :gone

    if gone
      # Someone deleted it on HCB. The match still stands and has just changed,
      # so it's said again rather than left unsaid.
      comment.update!(status: :queued, hcb_comment_id: nil, hcb_comment_url: nil, posted_at: nil, error: nil)
      post(comment)
    else
      comment.update!(status: :posted, error: nil)
    end
  rescue *REFUSALS => e
    comment.update!(error: "Could not be updated on HCB: #{e.message}".truncate(500))
  end

  # Already gone from HCB is as good as deleted.
  def remove(comment, actor)
    on_hcb(comment, actor) { |client| client.delete_comment(comment.hcb_comment_id) } if comment.hcb_comment_id.present?
    comment.destroy!
  rescue *REFUSALS => e
    comment.update!(error: "Could not be deleted from HCB: #{e.message}".truncate(500))
  end

  # Runs a change to a comment that's on HCB as someone HCB will let make it:
  # whoever changed the match, and failing that the comment's own author. HCB
  # lets an admin change any comment but an auditor only their own, and either
  # person's authorization may have lapsed since. Answers :gone when HCB has no
  # such comment; raises what the last person tried was refused with.
  def on_hcb(comment, actor)
    people = [ actor, comment.user ].compact.uniq
    people.each_with_index do |person, i|
      yield Hcb::Client.new(person)
      return :done
    rescue OAuth2::Error => e
      return :gone if e.response&.status == 404
      raise if i == people.size - 1
    rescue Hcb::TokenExpiredError
      raise if i == people.size - 1
    end
  end
end
