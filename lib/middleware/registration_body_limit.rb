module Middleware
  # Turns away an oversized client registration before anything reads it.
  #
  # /oauth/register is open to callers this app knows nothing about (see
  # Oauth::RegistrationsController), and nothing in front of it caps a request
  # body. A controller can't be the one to refuse: Rails parses a JSON body for
  # the instrumentation wrapped around every action, before any callback runs,
  # so by then megabytes of it are already in memory twice over. Here the
  # declared length is all that gets looked at.
  #
  # A real registration is a name and a few redirect URIs -- a few hundred
  # bytes. OauthClient bounds what can be stored; this bounds what is parsed.
  class RegistrationBodyLimit
    # Prefix, not equality, so the router's spellings of the same endpoint
    # (/oauth/register.json) are covered too. Nothing else lives under it.
    PATH_PREFIX = "/oauth/register".freeze
    MAX_BYTES = 16 * 1024

    def initialize(app)
      @app = app
    end

    def call(env)
      # Compared the way the router will see it. The router squeezes repeated
      # slashes before matching, so //oauth/register reaches the controller
      # too, and a check on the raw path would wave it through.
      path = ActionDispatch::Journey::Router::Utils.normalize_path(env["PATH_INFO"])
      return too_large if path.start_with?(PATH_PREFIX) && body_bytes(env) > MAX_BYTES

      @app.call(env)
    end

    private

    # The server has the whole body by the time the app is called, so its size
    # is known even when the client sent it chunked and declared no length.
    def body_bytes(env)
      declared = env["CONTENT_LENGTH"]
      return declared.to_i if declared.present?

      input = env["rack.input"]
      input.respond_to?(:size) ? input.size.to_i : 0
    end

    # The shape RFC 7591 gives a registration error, so a client that logs what
    # it got back says something more useful than "unexpected response".
    def too_large
      body = { error: "invalid_client_metadata", error_description: "Registration request is too large (limit #{MAX_BYTES} bytes)." }
      [ 413, { "content-type" => "application/json; charset=utf-8", "cache-control" => "no-store" }, [ body.to_json ] ]
    end
  end
end
