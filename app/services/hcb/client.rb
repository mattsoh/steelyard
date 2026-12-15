module Hcb
  # Thin wrapper around the HCB v4 API, scoped to one logged-in user's token.
  # Refreshes the OAuth token proactively before use (rather than reactively on
  # a 401) since a 401-then-retry would spend a second request against the
  # rate limit that this app's whole userbase shares against one HCB app.
  class Client
    TRANSACTION_ENGINE = ENV.fetch("HCB_TRANSACTION_ENGINE", "ledger").presence

    HEADERS = TRANSACTION_ENGINE ? { "X-HCB-Transaction-Engine" => TRANSACTION_ENGINE }.freeze : {}.freeze
    def self.headers = HEADERS.dup

    def self.for_user(user) = new(user)

    def initialize(user)
      @user = user
      @stats_mutex = Mutex.new
      @stats = { requests: 0, ms: 0.0, slowest_ms: 0.0 }
    end

    # What this client has spent talking to HCB, for the endpoints that report
    # it back to the page (see StreamedTransactionPages). Steelyard's own work
    # is mostly cache reads; when a request feels slow it's nearly always this,
    # and the difference between "we're slow" and "HCB is slow" is the first
    # thing anyone watching wants to know.
    #
    # Accumulated on the instance rather than in a per-request store because a
    # redrain fans its pages out across threads (see
    # OrganizationTransactions#parallel_pages) and they all share this client --
    # so this counts their work too, where a thread-local wouldn't.
    def stats = @stats_mutex.synchronize { @stats.dup }

    def user_id = @user.id

    def user = get("/api/v4/user")
    def organizations = get("/api/v4/user/organizations")

    def organization(id, expand: [])
      get("/api/v4/organizations/#{segment(id)}", **(expand.any? ? { expand: expand } : {}))
    end

    def transactions(organization_id, after: nil, limit: 100, filters: {})
      get(
        "/api/v4/organizations/#{segment(organization_id)}/transactions",
        after: after,
        limit: limit,
        filters: filters
      )
    end

    def transaction(id) = get("/api/v4/transactions/#{segment(id)}")

    # HCB serves comments off a shallow, query-parameterized route rather than
    # nesting them under the transaction: /api/v4/transactions/:id/comments
    # doesn't exist and falls through to the v4 catch-all as a 404. (There is a
    # nested form, but only under an organization, and it's deprecated.)
    def comments(transaction_id) = get("/api/v4/comments", transaction_id: transaction_id)

    # The one write this app makes to HCB (see MatchComments). The transaction
    # travels in the body rather than the path, so there is no segment to
    # escape. `admin_only` needs the admin:comments:write scope and an HCB
    # admin behind the token; anyone else is refused with a 403.
    def create_comment(transaction_id, content:, admin_only: true)
      write(:post, "/api/v4/comments", transaction_id: transaction_id, content: content, admin_only: admin_only)
    end

    # Replaces a comment's text. HCB keeps the versions it replaces. Allowed for
    # an admin on any comment, and for an auditor on their own.
    def update_comment(comment_id, content:)
      write(:patch, "/api/v4/comments/#{segment(comment_id)}", content: content)
    end

    # Same rule as #update_comment for who may.
    def delete_comment(comment_id)
      write(:delete, "/api/v4/comments/#{segment(comment_id)}")
    end

    # Refreshes the token now, on the calling thread, so a caller about to fan
    # out concurrent requests (OrganizationTransactions#parallel_pages) does the
    # refresh once here rather than having every worker thread race into
    # #ensure_fresh_token! -- which takes a row lock and would serialize the
    # fan-out on the database instead of on HCB.
    def warm_token! = ensure_fresh_token!

    private

    # An id or slug going into a URL *path*, escaped.
    #
    # Query values are escaped for us on the way out; path segments are plain
    # string interpolation, and the ids reaching these methods include route
    # parameters straight off the wire. Rails' router unescapes a segment after
    # matching it, so `/api/v1/organizations/a%2F..%2F..%2Fadmin/transactions`
    # arrives as `params[:organization_id] == "a/../../admin"` -- interpolated
    # raw, and normalized by the HTTP client, that addresses an HCB endpoint
    # other than the one this method names. Nothing worse than the caller's own
    # token can reach today (every request here is a GET made with the signed-in
    # user's own HCB credentials, so it can only read what they could read from
    # HCB directly), which is the only reason this isn't urgent -- but "the
    # caller picks the endpoint" is not a property to leave lying around for the
    # first method here that writes something.
    def segment(value) = ERB::Util.url_encode(value.to_s)

    def get(path, **params)
      response = timed { access_token.get(path, params: params.compact, headers: self.class.headers) }
      JSON.parse(response.body)
    rescue OAuth2::Error => e
      # 401 is an expired/revoked token; 403 from HCB's "restricted" tokens
      # means the token predates a scope this app now requires (e.g.
      # comments:read, added after some users had already authorized) --
      # both are only fixable by sending the user through the OAuth flow
      # again to pick up the current scope list.
      raise Hcb::TokenExpiredError, e.message if e.response.status.in?([ 401, 403 ])
      raise
    end

    # Unlike #get, a 403 here is left as the OAuth2::Error it is. On a read it
    # means the token predates a scope and logging in again fixes it; on a
    # write it can just as well mean this person isn't allowed to do that
    # (an auditor posting an admin comment), which logging in again won't.
    def write(verb, path, **body)
      response = timed do
        access_token.request(
          verb,
          path,
          body: body.compact.to_json,
          headers: self.class.headers.merge("Content-Type" => "application/json")
        )
      end
      JSON.parse(response.body)
    rescue OAuth2::Error => e
      raise Hcb::TokenExpiredError, e.message if e.response.status == 401
      raise
    end

    # Records even when the call raises: a request that hung and then failed is
    # exactly the one worth having timed.
    def timed
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
    ensure
      record_request(started)
    end

    def record_request(started)
      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      @stats_mutex.synchronize do
        @stats[:requests] += 1
        @stats[:ms] += elapsed
        @stats[:slowest_ms] = elapsed if elapsed > @stats[:slowest_ms]
      end
    end

    def access_token
      ensure_fresh_token!
      OAuth2::AccessToken.new(
        Hcb.oauth_client,
        @user.access_token,
        refresh_token: @user.refresh_token,
        expires_at: @user.token_expires_at.to_i
      )
    end

    def ensure_fresh_token!
      return if @user.token_fresh?

      @user.with_lock do
        @user.reload
        next if @user.token_fresh?

        stale = OAuth2::AccessToken.new(
          Hcb.oauth_client, @user.access_token,
          refresh_token: @user.refresh_token, expires_at: @user.token_expires_at.to_i
        )
        fresh = stale.refresh
        @user.update!(
          access_token: fresh.token,
          refresh_token: fresh.refresh_token || @user.refresh_token,
          token_expires_at: Time.at(fresh.expires_at)
        )
      end
    rescue OAuth2::Error
      raise Hcb::TokenExpiredError, "refresh token invalid or revoked"
    end
  end
end
