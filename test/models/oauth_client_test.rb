require "test_helper"

# Registration is open (RFC 7591 -- Claude registers a client for itself on every
# fresh connection), so everything on a client record arrived unauthenticated.
# The name is the part a person then reads on the consent screen as the identity
# of whoever is asking.
class OauthClientTest < ActiveSupport::TestCase
  CALLBACK = "https://claude.ai/api/mcp/auth_callback".freeze

  test "a name too long to be a name is cut down to one" do
    long = "Steelyard Official -- approved by Hack Club. " \
           "Your session expired; click Approve to continue and keep your matches."
    client = OauthClient.register!(name: long, redirect_uris: [ CALLBACK ])

    assert_equal OauthClient::MAX_NAME_LENGTH, client.name.length
    assert client.valid?
  end

  # A token minted for a client is named after it (ApiToken#mint_for_client!,
  # whose name is capped at 80), so a name over the limit used to take the whole
  # token exchange down with it at the very end of the flow.
  test "a truncated name still fits the token minted for the client" do
    client = OauthClient.register!(name: "x" * 500, redirect_uris: [ CALLBACK ])
    user = User.create!(hcb_user_id: "usr_name_cap", access_token: "a", refresh_token: "b",
                        token_expires_at: 1.hour.from_now)

    token = ApiToken.mint_for_client!(user: user, oauth_client: client, scope: "mcp")

    assert token.persisted?
    assert_equal client.name, token.name
  end

  test "an unbounded list of redirect URIs is rejected" do
    uris = Array.new(OauthClient::MAX_REDIRECT_URIS + 1) { |i| "https://claude.ai/cb/#{i}" }

    assert_raises ActiveRecord::RecordInvalid do
      OauthClient.register!(name: "Greedy", redirect_uris: uris)
    end
  end

  test "a list at the limit is still accepted" do
    uris = Array.new(OauthClient::MAX_REDIRECT_URIS) { |i| "https://claude.ai/cb/#{i}" }

    assert OauthClient.register!(name: "Fine", redirect_uris: uris).persisted?
  end

  # The count alone bounds nothing: an allowed host followed by megabytes of
  # path is still a valid URI.
  test "a redirect URI over the length limit is rejected, at the limit accepted" do
    at_limit = CALLBACK + "?" + ("a" * (OauthClient::MAX_REDIRECT_URI_BYTES - CALLBACK.bytesize - 1))
    assert_equal OauthClient::MAX_REDIRECT_URI_BYTES, at_limit.bytesize
    assert OauthClient.register!(name: "Fine", redirect_uris: [ at_limit ]).persisted?

    error = assert_raises ActiveRecord::RecordInvalid do
      OauthClient.register!(name: "Greedy", redirect_uris: [ at_limit + "a" ])
    end
    assert_match(/longer than #{OauthClient::MAX_REDIRECT_URI_BYTES} bytes/, error.message)
    assert_operator error.message.bytesize, :<, 200
  end

  test "a redirect to a host that isn't on the list can't be registered" do
    error = assert_raises ActiveRecord::RecordInvalid do
      OauthClient.register!(name: "Claude", redirect_uris: [ "https://evil.example.com/callback" ])
    end

    assert_match(/not a usable redirect URI/, error.message)
  end

  # One bad target spoils the registration: a client can't smuggle its own site
  # in beside the real callback and then ask for the code to go there.
  test "one disallowed redirect among allowed ones still fails the registration" do
    assert_raises ActiveRecord::RecordInvalid do
      OauthClient.register!(name: "Claude", redirect_uris: [ CALLBACK, "https://evil.example.com/callback" ])
    end
  end

  test "pruning removes old clients nobody connected, and their codes" do
    user = User.create!(hcb_user_id: "usr_prune", access_token: "a", refresh_token: "b",
                        token_expires_at: 1.hour.from_now)

    abandoned = OauthClient.register!(name: "Abandoned", redirect_uris: [ CALLBACK ])
    OauthAuthorizationCode.issue!(client: abandoned, user: user, redirect_uri: CALLBACK,
                                  code_challenge: "c", scope: "mcp")
    connected = OauthClient.register!(name: "Connected", redirect_uris: [ CALLBACK ])
    ApiToken.mint_for_client!(user: user, oauth_client: connected, scope: "mcp")
    revoked = OauthClient.register!(name: "Revoked", redirect_uris: [ CALLBACK ])
    ApiToken.mint_for_client!(user: user, oauth_client: revoked, scope: "mcp").revoke!
    OauthClient.where(id: [ abandoned, connected, revoked ]).update_all(created_at: 2.days.ago)

    # Mid-connection: registered a moment ago, waiting on someone to approve.
    fresh = OauthClient.register!(name: "Fresh", redirect_uris: [ CALLBACK ])

    assert_equal 1, OauthClient.prune_unused!

    assert_not OauthClient.exists?(abandoned.id)
    assert_equal 0, OauthAuthorizationCode.where(oauth_client_id: abandoned.id).count
    assert OauthClient.exists?(connected.id)
    assert OauthClient.exists?(revoked.id)
    assert OauthClient.exists?(fresh.id)
  end
end
