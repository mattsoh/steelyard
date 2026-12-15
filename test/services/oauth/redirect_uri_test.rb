require "test_helper"

# Where an authorization code is allowed to be delivered. Worth its own test:
# every other check in the flow is moot if a code can be sent somewhere the
# client never registered.
class Oauth::RedirectUriTest < ActiveSupport::TestCase
  test "https only to an allowed host, http only back to the machine that registered it" do
    assert Oauth::RedirectUri.registerable?("https://claude.ai/api/mcp/auth_callback")
    assert Oauth::RedirectUri.registerable?("https://claude.com/api/mcp/auth_callback")
    assert Oauth::RedirectUri.registerable?("https://CLAUDE.AI/api/mcp/auth_callback")
    assert Oauth::RedirectUri.registerable?("http://127.0.0.1/callback")
    assert Oauth::RedirectUri.registerable?("http://localhost:3000/callback")

    assert_not Oauth::RedirectUri.registerable?("http://evil.example.com/callback")
    assert_not Oauth::RedirectUri.registerable?("ftp://example.com/callback")
    assert_not Oauth::RedirectUri.registerable?("not a uri at all")
    assert_not Oauth::RedirectUri.registerable?("")
    # A fragment can carry a token past the server that issued it.
    assert_not Oauth::RedirectUri.registerable?("https://claude.ai/cb#fragment")
  end

  # Registration is open and the client names itself, so the destination is the
  # only thing that tells the real Claude from anyone calling themselves that.
  test "https to a host that isn't on the list is refused, however it's dressed up" do
    assert_not Oauth::RedirectUri.registerable?("https://evil.example.com/callback")
    assert_not Oauth::RedirectUri.registerable?("https://claude.ai.evil.example.com/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.registerable?("https://evil.example.com/claude.ai/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.registerable?("https://notclaude.ai/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.registerable?("https://claude.ai@evil.example.com/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.registerable?("https://user@claude.ai/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.registerable?("https://claude.ai./api/mcp/auth_callback")
    # The allowlist is for https; it doesn't make plain http to those hosts fine.
    assert_not Oauth::RedirectUri.registerable?("http://claude.ai/api/mcp/auth_callback")
    # Nor does it open https to this machine: loopback is http-only, as before.
    assert_not Oauth::RedirectUri.registerable?("https://127.0.0.1/callback")
  end

  test "OAUTH_REDIRECT_HOSTS replaces the default list" do
    with_redirect_hosts("connect.example.org, Other.Example.org") do
      assert Oauth::RedirectUri.registerable?("https://connect.example.org/cb")
      assert Oauth::RedirectUri.registerable?("https://other.example.org/cb")
      assert_not Oauth::RedirectUri.registerable?("https://claude.ai/api/mcp/auth_callback")
      assert Oauth::RedirectUri.registerable?("http://localhost:3000/callback")
    end

    # Blank is "not set", not "allow nothing" -- and certainly not "allow all".
    with_redirect_hosts(" , ") do
      assert Oauth::RedirectUri.registerable?("https://claude.ai/api/mcp/auth_callback")
      assert_not Oauth::RedirectUri.registerable?("https://evil.example.com/callback")
    end
  end

  # A client registered before the allowlist existed still has its old target
  # on record. Matching what's on record isn't enough any more.
  test "a registered URI on a host that is no longer allowed is not permitted" do
    registered = [ "https://evil.example.com/callback" ]

    assert_not Oauth::RedirectUri.permitted?(registered, "https://evil.example.com/callback")
  end

  test "a registered URI matches only itself" do
    registered = [ "https://claude.ai/api/mcp/auth_callback" ]

    assert Oauth::RedirectUri.permitted?(registered, "https://claude.ai/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.permitted?(registered, "https://claude.ai/api/mcp/auth_callback/../elsewhere")
    assert_not Oauth::RedirectUri.permitted?(registered, "https://claude.ai.evil.com/api/mcp/auth_callback")
    assert_not Oauth::RedirectUri.permitted?(registered, "https://claude.ai/api/mcp/auth_callback?extra=1")
    assert_not Oauth::RedirectUri.permitted?(registered, nil)
  end

  # RFC 8252 §7.3: a native client can't know which port it will get, so the
  # port is ignored for loopback -- and only for loopback.
  test "a loopback URI matches on any port, but nothing else moves" do
    registered = [ "http://127.0.0.1/callback", "http://localhost/callback" ]

    assert Oauth::RedirectUri.permitted?(registered, "http://127.0.0.1:53119/callback")
    assert Oauth::RedirectUri.permitted?(registered, "http://localhost:8080/callback")

    assert_not Oauth::RedirectUri.permitted?(registered, "http://127.0.0.1:53119/somewhere-else")
    assert_not Oauth::RedirectUri.permitted?(registered, "https://127.0.0.1:53119/callback")
    assert_not Oauth::RedirectUri.permitted?(registered, "http://127.0.0.2:53119/callback")
    assert_not Oauth::RedirectUri.permitted?(registered, "http://evil.example.com:53119/callback")
    # The port carve-out must not become a free pass for a different host that
    # merely registered a loopback URI.
    assert_not Oauth::RedirectUri.permitted?([ "https://claude.ai/cb" ], "http://127.0.0.1:9/cb")
  end

  private

  def with_redirect_hosts(value)
    previous = ENV["OAUTH_REDIRECT_HOSTS"]
    ENV["OAUTH_REDIRECT_HOSTS"] = value
    yield
  ensure
    ENV["OAUTH_REDIRECT_HOSTS"] = previous
  end
end
