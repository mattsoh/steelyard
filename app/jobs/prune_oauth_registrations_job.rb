# Clears out what open client registration leaves behind: clients nobody ever
# connected (see OauthClient.prune_unused!). Scheduled in config/recurring.yml.
#
# /oauth/register has to answer callers this app knows nothing about, so the
# rate limit on it bounds how fast rows arrive and this bounds how long they
# stay -- between them the table can't be grown without limit from outside.
class PruneOauthRegistrationsJob < ApplicationJob
  queue_as :default

  def perform
    pruned = OauthClient.prune_unused!
    Rails.logger.info("[oauth] pruned #{pruned} unused client registration(s)") if pruned.positive?
  end
end
