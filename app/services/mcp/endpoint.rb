module Mcp
  # Where the MCP endpoint lives.
  #
  # By default that's /mcp. Set MCP_PATH_SECRET and it moves to
  # /mcp/<secret> instead, and plain /mcp stops answering. This is for running
  # the app behind host-level password protection: a Claude custom connector
  # can't send the host's bypass header, but it can carry a secret in its URL,
  # so the host is told to let that one path prefix through and the secret
  # works as the bypass. OAuth still guards the endpoint either way; the secret
  # only keeps it out of reach of anyone who doesn't know the URL.
  #
  # Nothing public may reveal the secret, so in secret mode the protected-
  # resource metadata (which has to name the endpoint's full URL) moves under
  # the secret prefix too, and the bare /.well-known copies of it go away. A
  # client finds the moved document through the WWW-Authenticate header on the
  # endpoint's own 401, which MCP clients are required to follow. The
  # authorization-server metadata names no MCP path, so it stays public.
  #
  # Read once at boot, since the routes are drawn from it: changing the secret
  # takes a restart, and every connector URL has to be updated to match.
  module Endpoint
    SECRET_FORMAT = /\A[A-Za-z0-9_-]{24,}\z/

    def self.secret
      value = ENV["MCP_PATH_SECRET"].presence
      return nil unless value
      unless value.match?(SECRET_FORMAT)
        raise ArgumentError, "MCP_PATH_SECRET must be at least 24 characters of A-Z, a-z, 0-9, _ or -"
      end
      value
    end

    def self.secret?
      secret.present?
    end

    def self.path
      secret? ? "/mcp/#{secret}" : "/mcp"
    end

    def self.resource_metadata_path
      secret? ? "#{path}/oauth-protected-resource" : "/.well-known/oauth-protected-resource"
    end

    def self.url(base_url)
      "#{base_url.to_s.chomp("/")}#{path}"
    end
  end
end
