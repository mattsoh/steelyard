module Oauth
  # Which redirect targets a client may register, and which one a given
  # authorization request may be sent to.
  module RedirectUri
    LOOPBACK_HOSTS = %w[127.0.0.1 ::1 localhost].freeze

    # The only places an https redirect may point. Registration is open to
    # anyone who can reach it, and the client picks its own name -- so without
    # this, "Claude" asking to be connected could be anybody, with the
    # authorization code delivered to a site of their choosing. Pinning the
    # destination to the hosts real clients actually use means a registration
    # from anyone else has nowhere useful to send a code.
    #
    # Claude's connector callback lives on claude.ai; claude.com is listed so a
    # move between Anthropic's two domains doesn't break every connection.
    # OAUTH_REDIRECT_HOSTS (comma-separated) replaces the list for a deployment
    # that connects some other hosted client.
    DEFAULT_HOSTS = %w[claude.ai claude.com].freeze

    def self.allowed_hosts
      configured = ENV["OAUTH_REDIRECT_HOSTS"].to_s.split(",").map { |host| host.strip.downcase }.reject(&:blank?)
      configured.presence || DEFAULT_HOSTS
    end

    # https only to an allowed host; plain http only back to the registering
    # machine itself, which is how a native client like Claude Code receives
    # its code (RFC 8252).
    def self.registerable?(uri)
      parsed = parse(uri)
      return false if parsed.nil? || parsed.fragment.present?
      # Nothing legitimate puts credentials in a redirect target, and
      # "https://claude.ai@elsewhere/" is the classic way to make one host read
      # as another.
      return false if parsed.userinfo.present?

      (parsed.scheme == "https" && allowed_host?(parsed)) || (parsed.scheme == "http" && loopback?(parsed))
    end

    # Exact match, with one carve-out: a native client (Claude Code is one)
    # listens on whatever loopback port it could get and can't know it at
    # registration time, so RFC 8252 section 7.3 has the authorization server
    # ignore the port for loopback redirects. Everything else -- scheme, host,
    # path -- still has to match exactly.
    #
    # The candidate also has to be registerable *now*, not only when the client
    # was created: a client registered before the host allowlist existed still
    # has its old targets on record, and they must not go on working.
    def self.permitted?(registered, candidate)
      return false if candidate.blank? || !registerable?(candidate)

      Array(registered).any? do |uri|
        uri == candidate || loopback_match?(parse(uri), parse(candidate))
      end
    end

    def self.allowed_host?(parsed) = allowed_hosts.include?(parsed.host.to_s.downcase)

    def self.loopback?(parsed) = LOOPBACK_HOSTS.include?(parsed.host)

    def self.loopback_match?(registered, candidate)
      return false if registered.nil? || candidate.nil?
      return false unless loopback?(registered) && loopback?(candidate)

      registered.scheme == candidate.scheme &&
        registered.host == candidate.host &&
        registered.path.to_s == candidate.path.to_s &&
        registered.query.to_s == candidate.query.to_s
    end

    def self.parse(uri)
      URI.parse(uri.to_s)
    rescue URI::InvalidURIError
      nil
    end
  end
end
