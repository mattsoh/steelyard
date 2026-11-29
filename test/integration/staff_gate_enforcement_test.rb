require "test_helper"

# Hcb::StaffGate decides; this is about it being *asked* on every way in. The
# login callback used to be the only place the admin/auditor check ran, so a
# session or a token from before the check (or from before a demotion) kept
# working for as long as anyone held it.
class StaffGateEnforcementTest < ActionDispatch::IntegrationTest
  def setup
    @user = User.create!(hcb_user_id: "usr_1", name: "Matt", email: "matt@example.com",
                         access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
  end

  def no_longer_staff!
    @user.update!(hcb_staff_checked_at: 1.day.ago)
  end

  def with_hcb_identity(identity, &block)
    Hcb::Client.stub(:new, FakeHcbClient.new(user: identity), &block)
  end

  test "a session is ended once HCB stops vouching for its owner" do
    sign_in_via_hcb!(@user)
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "admin" => false) do
      get organizations_path
    end

    assert_response :forbidden
    assert_includes response.body, "HCB admins"
    assert_nil session[:user_id]
    assert_equal '"storage"', response.headers["Clear-Site-Data"]
    assert_nil @user.reload.access_token
  end

  test "the browser's own API answers 403 JSON rather than a page" do
    sign_in_via_hcb!(@user)
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "admin" => false) do
      get "/organizations/org_1/api/matches"
    end

    assert_response :forbidden
    assert_equal Hcb::StaffGate::DENIED_MESSAGE, response.parsed_body["error"]
  end

  test "a session carries on when HCB still vouches for its owner" do
    sign_in_via_hcb!(@user)
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "admin" => true) do
      get api_tokens_path
    end

    assert_response :success
  end

  # The route in that the Orchard password wall doesn't cover, and the one a
  # token minted before the gate existed would have kept using.
  test "an API token stops working, and is revoked, once its owner isn't staff" do
    token = ApiToken.mint!(user: @user, name: "script")
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "admin" => false) do
      get "/api/v1/me", headers: { "Authorization" => "Bearer #{token.plaintext}" }
    end

    assert_response :forbidden
    assert token.reload.revoked?

    # Revoked, not just refused: it's an unknown token from here on.
    get "/api/v1/me", headers: { "Authorization" => "Bearer #{token.plaintext}" }
    assert_response :unauthorized
  end

  test "the MCP endpoint refuses a token whose owner isn't staff" do
    token = ApiToken.mint!(user: @user, name: "claude")
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "admin" => false) do
      post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "ping" }.to_json,
        headers: { "Authorization" => "Bearer #{token.plaintext}", "Content-Type" => "application/json" }
    end

    assert_response :forbidden
    assert token.reload.revoked?
  end

  test "an API token keeps working for someone HCB still vouches for" do
    token = ApiToken.mint!(user: @user, name: "script")
    no_longer_staff!

    with_hcb_identity("id" => "usr_1", "auditor" => true) do
      get "/api/v1/me", headers: { "Authorization" => "Bearer #{token.plaintext}" }
    end

    assert_response :success
  end

  test "logging in records the verification the callback just did" do
    @user.update!(hcb_staff: false, hcb_staff_checked_at: 1.day.ago)

    sign_in_via_hcb!(@user)

    @user.reload
    assert @user.hcb_staff
    assert_in_delta Time.current, @user.hcb_staff_checked_at, 5.seconds
  end

  # Cached transaction rows live in the browser (legacy/streaming.js); logging
  # out has to take them with it.
  test "logging out tells the browser to clear its storage" do
    sign_in_via_hcb!(@user)

    delete logout_path

    assert_equal '"storage"', response.headers["Clear-Site-Data"]
  end

  test "the legacy pages say whose browser storage it is, before anything reads it" do
    sign_in_via_hcb!(@user)

    stub_membership("member") do
      get organization_matcher_path(organization_id: "org_1")
    end

    assert_response :success
    assert_includes response.body, "window.STEELYARD_USER_ID = #{@user.id};"
    owner = response.body.index("storage_owner")
    assert owner, "expected legacy/storage_owner to be loaded"
    assert_operator owner, :<, response.body.index("legacy/streaming")
  end
end
