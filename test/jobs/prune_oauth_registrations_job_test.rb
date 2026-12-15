require "test_helper"

class PruneOauthRegistrationsJobTest < ActiveJob::TestCase
  CALLBACK = "https://claude.ai/api/mcp/auth_callback".freeze

  test "clears out registrations nobody connected, and leaves recent ones" do
    old = OauthClient.register!(name: "Old", redirect_uris: [ CALLBACK ])
    old.update_column(:created_at, 3.days.ago)
    recent = OauthClient.register!(name: "Recent", redirect_uris: [ CALLBACK ])

    PruneOauthRegistrationsJob.perform_now

    assert_not OauthClient.exists?(old.id)
    assert OauthClient.exists?(recent.id)
  end
end
