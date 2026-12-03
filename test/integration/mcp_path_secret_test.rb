require "test_helper"

# With MCP_PATH_SECRET set, the endpoint and the document that names it live
# only under the secret prefix, and nothing reachable without the secret
# gives it away. Routes are drawn at boot, so each test redraws them.
class McpPathSecretTest < ActionDispatch::IntegrationTest
  SECRET = "s3cret-path-abcdefghijklmnop".freeze
  BASE = "http://www.example.com".freeze

  def setup
    @previous = ENV["MCP_PATH_SECRET"]
    ENV["MCP_PATH_SECRET"] = SECRET
    Rails.application.reload_routes!

    @user = User.create!(hcb_user_id: "usr_1", name: "Matt", email: "matt@example.com",
                         access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @token = ApiToken.mint!(user: @user, name: "assistant")
  end

  def teardown
    ENV["MCP_PATH_SECRET"] = @previous
    Rails.application.reload_routes!
  end

  def list_tools(path, headers = {})
    post path, params: { jsonrpc: "2.0", id: 1, method: "tools/list" }.to_json,
               headers: { "Content-Type" => "application/json" }.merge(headers)
  end

  test "the endpoint answers under the secret path" do
    list_tools("/mcp/#{SECRET}", "Authorization" => "Bearer #{@token.plaintext}")
    assert_response :success
    assert JSON.parse(response.body)["result"]["tools"].any?
  end

  test "plain /mcp is gone" do
    list_tools("/mcp", "Authorization" => "Bearer #{@token.plaintext}")
    assert_response :not_found
  end

  test "the 401 points at metadata under the secret path, which names the secret URL" do
    list_tools("/mcp/#{SECRET}")
    assert_response :unauthorized
    assert_includes response.headers["WWW-Authenticate"],
                    %(resource_metadata="#{BASE}/mcp/#{SECRET}/oauth-protected-resource")

    get "/mcp/#{SECRET}/oauth-protected-resource"
    assert_response :success
    assert_equal "#{BASE}/mcp/#{SECRET}", JSON.parse(response.body)["resource"]
  end

  test "nothing public reveals the secret" do
    [ "/.well-known/oauth-protected-resource", "/.well-known/oauth-protected-resource/mcp" ].each do |path|
      # Only the status: in tests a routing miss renders Rails' debug page,
      # which lists every route. Production renders the static 404.
      get path
      assert_response :not_found
    end

    get "/.well-known/oauth-authorization-server"
    assert_response :success
    refute_includes response.body, SECRET

    list_tools("/mcp")
    assert_response :not_found
    refute_includes response.headers["WWW-Authenticate"].to_s, SECRET
  end

  test "a malformed secret is refused rather than half-applied" do
    ENV["MCP_PATH_SECRET"] = "short"
    assert_raises(ArgumentError) { Mcp::Endpoint.path }
  end
end
