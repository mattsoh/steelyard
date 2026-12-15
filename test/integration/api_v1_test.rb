require "test_helper"

class ApiV1Test < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  def setup
    @user = User.create!(hcb_user_id: "usr_1", name: "Matt", email: "matt@example.com",
                         access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    @token = ApiToken.mint!(user: @user, name: "test token")

    # Newest-first, the order HCB returns them in.
    @outgoing = { "id" => "txn_out", "date" => "2026-01-02", "memo" => "Grant to Bar", "amount_cents" => -10_000 }
    @incoming = { "id" => "txn_in", "date" => "2026-01-01", "memo" => "Donation from Foo", "amount_cents" => 10_000 }
    @client = FakeHcbClient.new(
      transactions: [ @outgoing, @incoming ],
      organizations: [ { "id" => "org_1", "slug" => "clearinghouse", "name" => "Test Org" } ]
    )

    # These two balance each other, so the newest zero crossing lands on the
    # last of them and the working set would be empty. Pinning the cutoff to
    # the beginning of history puts both back in view, which is what these
    # tests are about.
    OrganizationSetting.create!(hcb_organization_id: "org_1", zero_balance_transaction_id: OrganizationLedger::BEGINNING_ID, updated_by: @user)
  end

  def auth_headers(token = @token.plaintext) = { "Authorization" => "Bearer #{token}" }

  def with_hcb(role = "member", &block)
    Hcb::Client.stub(:new, @client) { stub_membership(role, &block) }
  end

  def body = JSON.parse(response.body)

  # An edit by somebody else, as the web app performs one. Wrapped in a
  # request the way a real one would be, since that's what ties the versions
  # it writes together into a single entry (see Matches::History).
  def edit_match(id, editor:)
    user = User.create!(hcb_user_id: "usr_#{editor}", name: editor, access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    by_id = [ @incoming, @outgoing ].to_h { |raw| [ raw["id"], Hcb::TransactionPresenter.new(raw) ] }

    PaperTrail.request(whodunnit: user.id.to_s, controller_info: { request_id: "req-edit-#{id}" }) do
      Matches::Update.new(
        match: Match.find(id), user: user,
        incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ], note: "", transactions_by_id: by_id
      ).call
    end
  end

  test "a request without a usable token is refused and told how to authenticate" do
    get "/api/v1/organizations"
    assert_response :unauthorized
    assert_match(/Bearer/, response.headers["WWW-Authenticate"])
    assert_match(/Authorization: Bearer/, body["error"])

    get "/api/v1/organizations", headers: auth_headers("sy_wrong")
    assert_response :unauthorized

    @token.revoke!
    get "/api/v1/organizations", headers: auth_headers
    assert_response :unauthorized
  end

  test "me identifies the token and its owner" do
    get "/api/v1/me", headers: auth_headers
    assert_response :success
    assert_equal "usr_1", body["user"]["hcb_user_id"]
    assert_equal "test token", body["token"]["name"]
  end

  test "using a token records that it was used" do
    assert_nil @token.last_used_at
    get "/api/v1/me", headers: auth_headers
    assert @token.reload.last_used_at.present?
  end

  test "organizations lists what the token owner can reach on HCB" do
    with_hcb do
      get "/api/v1/organizations", headers: auth_headers
    end
    assert_response :success
    assert_equal [ "org_1" ], body["organizations"].map { |o| o["id"] }
  end

  test "the api root redirects to the v1 surface" do
    get "/api"
    assert_redirected_to "/api/v1"
  end

  test "unknown api routes return a json not-found error" do
    get "/api/v1/does-not-exist"
    assert_response :not_found
    assert_equal "Not found.", body["error"]
  end

  test "a non-member gets the same not-found answer as a nonexistent organization" do
    with_hcb(nil) do
      get "/api/v1/organizations/org_1", headers: auth_headers
    end
    assert_response :not_found
    assert_equal "Organization not found.", body["error"]
  end

  test "the organization summary reports what is still unmatched" do
    with_hcb("reader") do
      get "/api/v1/organizations/org_1", headers: auth_headers
    end

    assert_response :success
    assert_equal "reader", body["organization"]["role"]
    assert_equal 1, body["unmatched"]["incoming_count"]
    assert_equal 1, body["unmatched"]["outgoing_count"]
    assert_in_delta 100.0, body["unmatched"]["incoming_total"], 0.001
    assert_in_delta(-100.0, body["unmatched"]["outgoing_total"], 0.001)
    assert_in_delta 0.0, body["unmatched"]["net"], 0.001
    assert_equal 0, body["matches"]["balanced"]
  end

  test "transactions can be filtered by direction, memo and amount" do
    with_hcb("reader") do
      get "/api/v1/organizations/org_1/transactions", headers: auth_headers
      assert_equal 2, body["total"]

      get "/api/v1/organizations/org_1/transactions", params: { direction: "in" }, headers: auth_headers
      assert_equal [ "txn_in" ], body["transactions"].map { |t| t["id"] }

      get "/api/v1/organizations/org_1/transactions", params: { query: "grant" }, headers: auth_headers
      assert_equal [ "txn_out" ], body["transactions"].map { |t| t["id"] }

      # Amounts are matched on magnitude, so the sign of the row doesn't matter.
      get "/api/v1/organizations/org_1/transactions", params: { min_amount: 50, max_amount: 150 }, headers: auth_headers
      assert_equal 2, body["total"]

      get "/api/v1/organizations/org_1/transactions", params: { after: "2026-01-02" }, headers: auth_headers
      assert_equal [ "txn_out" ], body["transactions"].map { |t| t["id"] }

      get "/api/v1/organizations/org_1/transactions", params: { limit: 1 }, headers: auth_headers
      assert_equal 2, body["total"]
      assert_equal 1, body["transactions"].size
    end
  end

  test "a transaction outside this organization's history is not found" do
    with_hcb("reader") do
      get "/api/v1/organizations/org_1/transactions/txn_elsewhere", headers: auth_headers
    end
    assert_response :not_found
  end

  test "a reader can read matches but not create one" do
    with_hcb("reader") do
      get "/api/v1/organizations/org_1/matches", headers: auth_headers
      assert_response :success
      assert_equal 0, body["total"]

      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      assert_response :forbidden
      assert_match(/member/, body["error"])
    end
  end

  test "a member can create a match, see it, and undo it" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ], note: "paid out in full" },
           headers: auth_headers, as: :json
      assert_response :created
      match = body
      assert_equal true, match["balanced"]
      assert_in_delta 0.0, match["discrepancy"], 0.001
      assert_equal "paid out in full", match["note"]
      assert_equal "Matt", match["created_by"]
      # The legs are spelled out, not just listed by id.
      assert_equal [ "Donation from Foo" ], match["incoming"].map { |t| t["memo"] }

      get "/api/v1/organizations/org_1/transactions", params: { status: "unmatched" }, headers: auth_headers
      assert_equal 0, body["total"]

      get "/api/v1/organizations/org_1/matches", params: { status: "balanced" }, headers: auth_headers
      assert_equal 1, body["total"]

      delete "/api/v1/organizations/org_1/matches/#{match["id"]}", headers: auth_headers
      assert_response :success
      assert Match.find(match["id"]).undone?

      get "/api/v1/organizations/org_1/transactions", params: { status: "unmatched" }, headers: auth_headers
      assert_equal 2, body["total"]
    end
  end

  test "an edit leaves alone whatever it didn't mention" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [] }, headers: auth_headers, as: :json
      id = body["id"]

      # Note only: the leg the match already had has to survive it, and the
      # discrepancy it was carrying with it.
      patch "/api/v1/organizations/org_1/matches/#{id}",
            params: { note: "still waiting on the grant" }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal "still waiting on the grant", body["note"]
      assert_equal [ "txn_in" ], body["incoming_ids"]
      assert_in_delta 100.0, body["discrepancy"], 0.001

      # The edit is recorded, and comes back with the response rather than
      # having to be fetched again.
      assert_equal true, body["edited"]
      assert_equal "Matt", body["last_edited_by"]
      assert_equal 2, body["history"].length

      # Filling in the missing side balances it, and leaves the note standing.
      patch "/api/v1/organizations/org_1/matches/#{id}",
            params: { outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal true, body["balanced"]
      assert_equal [ "txn_in" ], body["incoming_ids"]
      assert_equal "still waiting on the grant", body["note"]
    end
  end

  test "a reader cannot edit a match, and no one can edit one that is undone" do
    match = nil
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      match = body["id"]
    end

    with_hcb("reader") do
      patch "/api/v1/organizations/org_1/matches/#{match}", params: { note: "no" }, headers: auth_headers, as: :json
      assert_response :forbidden
    end

    with_hcb("member") do
      delete "/api/v1/organizations/org_1/matches/#{match}", headers: auth_headers
      patch "/api/v1/organizations/org_1/matches/#{match}", params: { note: "no" }, headers: auth_headers, as: :json
      assert_response :not_found
    end
  end

  test "one match comes back with the history behind it" do
    id = nil

    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [] }, headers: auth_headers, as: :json
      assert_response :created
      id = body["id"]
      # A match nobody has touched since it was made says so outright, rather
      # than leaving a caller to infer it by comparing timestamps.
      assert_equal false, body["edited"]

      get "/api/v1/organizations/org_1/matches", headers: auth_headers
      assert_equal false, body["matches"].sole["edited"]
    end

    # Somebody else fills in the outgoing side this match was missing. There's
    # no edit operation on the token surface, so this is the one the web app
    # runs -- which is the point: the history reads the same either way.
    edit_match(id, editor: "Grace")

    with_hcb("member") do
      get "/api/v1/organizations/org_1/matches/#{id}", headers: auth_headers
      assert_response :success

      assert_equal id, body["id"]
      assert_equal "Matt", body["created_by"]
      assert_equal true, body["edited"]
      assert_equal "Grace", body["last_edited_by"]
      assert_equal "edited", body["last_edited_action"]

      assert_equal [ "created", "edited" ], body["history"].map { |e| e["action"] }
      edit = body["history"].last
      assert_equal "Grace", edit["actor_name"]
      assert_includes edit["changes"], { "kind" => "leg", "action" => "added", "direction" => "outgoing", "transaction_id" => "txn_out" }

      # The list carries the summary too, so a caller scanning for matches
      # somebody has been arguing over doesn't have to fetch each one.
      get "/api/v1/organizations/org_1/matches", headers: auth_headers
      assert_equal "Grace", body["matches"].sole["last_edited_by"]
    end
  end

  test "a match undone is still readable, and says what it used to pair" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      id = body["id"]
      delete "/api/v1/organizations/org_1/matches/#{id}", headers: auth_headers
      assert_response :success

      # Gone from the list -- undoing frees its transactions -- but the one
      # place that can explain what happened to it still answers.
      get "/api/v1/organizations/org_1/matches", headers: auth_headers
      assert_equal 0, body["total"]

      get "/api/v1/organizations/org_1/matches/#{id}", headers: auth_headers
      assert_response :success
      assert_equal true, body["undone"]
      assert_equal "Matt", body["undone_by"]
      assert body["undone_at"].present?
      # The legs are undone alongside the match, so reporting only live ones
      # would answer "this match paired nothing".
      assert_equal [ "txn_in" ], body["incoming_ids"]
      assert_equal [ "Grant to Bar" ], body["outgoing"].map { |t| t["memo"] }
      assert_equal [ "created", "undone" ], body["history"].map { |e| e["action"] }
    end
  end

  test "a match belonging to another organization is not reachable" do
    other = Match.create!(hcb_organization_id: "org_2", discrepancy_cents: 0, created_by: @user)

    with_hcb("manager") do
      get "/api/v1/organizations/org_1/matches/#{other.id}", headers: auth_headers
    end
    assert_response :not_found
  end

  test "an unbalanced match is saved as a discrepancy and reported as one" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [] }, headers: auth_headers, as: :json
      assert_response :created
      assert_equal false, body["balanced"]

      get "/api/v1/organizations/org_1/matches", params: { status: "unbalanced" }, headers: auth_headers
      assert_equal 1, body["total"]
    end
  end

  test "matching an already-matched transaction is a conflict, not a duplicate" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches", params: { incoming_ids: [ "txn_in" ] }, headers: auth_headers, as: :json
      assert_response :created

      post "/api/v1/organizations/org_1/matches", params: { incoming_ids: [ "txn_in" ] }, headers: auth_headers, as: :json
      assert_response :conflict
    end
  end

  test "ids sent as something other than a list are rejected rather than read as empty" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches", params: { incoming_ids: "txn_in" }, headers: auth_headers, as: :json
    end
    assert_response :bad_request
    assert_match(/list of transaction ids/, body["error"])
  end

  # ---- an organization nobody has set anything up for ----

  def with_memory_cache
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    yield
  ensure
    Rails.cache = original
  end

  # No cutoff chosen, no settings row, nothing synced, never opened in the
  # browser: the first call loads the history itself and everything works.
  test "an organization nobody has opened can be read and matched with no setup" do
    OrganizationSetting.delete_all
    @client = FakeHcbClient.new(transactions: [
      { "id" => "txn_out", "date" => "2026-01-02", "memo" => "Grant to Bar", "amount_cents" => -6_000 },
      { "id" => "txn_in", "date" => "2026-01-01", "memo" => "Donation from Foo", "amount_cents" => 10_000 }
    ])

    with_memory_cache do
      with_hcb("member") do
        get "/api/v1/organizations/org_1", headers: auth_headers
        assert_response :success
        assert_equal 1, body["unmatched"]["incoming_count"]
        assert_equal 1, body["unmatched"]["outgoing_count"]

        get "/api/v1/organizations/org_1/matches", headers: auth_headers
        assert_response :success
        assert_equal 0, body["total"]

        post "/api/v1/organizations/org_1/matches",
             params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
        assert_response :created
        assert_equal 40.0, body["discrepancy"]

        get "/api/v1/organizations/org_1/matches", headers: auth_headers
        assert_equal 1, body["total"]
      end
    end
    assert_nil OrganizationSetting.find_by(hcb_organization_id: "org_1"), "nothing had to be set up along the way"
  end

  # While the history is being loaded there's nothing to read, and answering
  # anyway would describe a real organization as an empty one.
  test "a call made while the history is still loading is told to wait, not shown an empty organization" do
    with_memory_cache do
      with_hcb("member") do
        Hcb::OrganizationTransactions.new(@client, "org_1").start_task!(kind: :cold, requested_by: "someone else")

        get "/api/v1/organizations/org_1", headers: auth_headers
        assert_response :service_unavailable
        assert_equal "5", response.headers["Retry-After"]
        assert_match(/still being loaded from HCB/, body["error"])

        post "/api/v1/organizations/org_1/matches", params: { incoming_ids: [ "txn_in" ] }, headers: auth_headers, as: :json
        assert_response :service_unavailable
        assert_equal 0, Match.count
      end
    end
  end

  test "a match can be hidden and put back without touching what it pairs" do
    with_hcb("member") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      id = body["id"]

      patch "/api/v1/organizations/org_1/matches/#{id}", params: { hidden: true }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal true, body["hidden"]
      assert_equal [ "txn_in" ], body["incoming_ids"]

      patch "/api/v1/organizations/org_1/matches/#{id}", params: { hidden: false }, headers: auth_headers, as: :json
      assert_equal false, body["hidden"]

      patch "/api/v1/organizations/org_1/matches/#{id}", params: { hidden: "sure" }, headers: auth_headers, as: :json
      assert_response :bad_request
    end
  end

  # ---- HCB admin comments ----

  test "anyone in the organization can read where commenting stands" do
    with_hcb("reader") { get "/api/v1/organizations/org_1/match_comments", headers: auth_headers }

    assert_response :success
    assert_equal false, body["enabled"]
    assert_equal false, body["can_change"]
    assert_equal 0, body["backfill"]["matches"]
    assert_equal "org_1", body["organization"]["id"]
  end

  test "only a manager can turn commenting on" do
    with_hcb("member") do
      patch "/api/v1/organizations/org_1/match_comments", params: { enabled: true }, headers: auth_headers, as: :json
    end
    assert_response :forbidden
    assert_not MatchComments.enabled?("org_1")

    with_hcb("manager") do
      patch "/api/v1/organizations/org_1/match_comments", params: { enabled: "yes" }, headers: auth_headers, as: :json
      assert_response :bad_request

      patch "/api/v1/organizations/org_1/match_comments", params: { enabled: true }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal true, body["enabled"]
      assert_equal true, body["can_change"]
    end
    assert MatchComments.enabled?("org_1")
  end

  test "with commenting on, a match made through the API queues its HCB comments" do
    OrganizationSetting.find_by!(hcb_organization_id: "org_1").update!(match_comments_enabled: true)

    with_hcb("member") do
      assert_enqueued_with(job: SyncMatchCommentsJob) do
        post "/api/v1/organizations/org_1/matches",
             params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      end
      assert_response :created

      get "/api/v1/organizations/org_1/matches/#{body["id"]}", headers: auth_headers
      assert_equal %w[txn_in txn_out], body["comments"].map { |c| c["transaction_id"] }

      get "/api/v1/organizations/org_1/match_comments", headers: auth_headers
      assert_equal 2, body["queued"]
    end
  end

  test "a backfill can be handed to HCB engineering, exported once, and checked for on HCB" do
    with_hcb("manager") do
      post "/api/v1/organizations/org_1/matches",
           params: { incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ] }, headers: auth_headers, as: :json
      match_id = body["id"]

      post "/api/v1/organizations/org_1/match_comments/backfill", params: { mode: "manual" }, headers: auth_headers, as: :json
      assert_response :unprocessable_entity, "nothing to backfill onto until commenting is on"

      patch "/api/v1/organizations/org_1/match_comments", params: { enabled: true }, headers: auth_headers, as: :json
      assert_equal({ "matches" => 1, "comments" => 2, "limit" => MatchComments::BACKFILL_LIMIT }, body["backfill"])

      post "/api/v1/organizations/org_1/match_comments/backfill", params: { mode: "manual" }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal({ "matches" => 1, "comments" => 2 }, body["backfilled"])
      assert_equal 2, body["awaiting_export"]

      post "/api/v1/organizations/org_1/match_comments/export", headers: auth_headers, as: :json
      assert_response :success
      assert_equal %w[txn_in txn_out], body["comments"].map { |c| c["transaction_id"] }
      assert_includes body["comments"].first["content"], "Donation from Foo"
      assert_equal 0, body["awaiting_export"]
      assert_equal 2, body["awaiting_upload"]

      assert_includes body["script"], "HcbCode.find_by_public_id"
      assert_equal %w[txn_in txn_out], body["csv"].scan(/"(txn_\w+)","https/).flatten
      first = MatchComment.find_by!(match_id: match_id, hcb_transaction_id: "txn_out")

      post "/api/v1/organizations/org_1/match_comments/export", headers: auth_headers, as: :json
      assert_empty body["comments"], "each comment is handed out once"
      assert_nil body["script"]

      # HCB engineering runs the script and sends back the results file.
      post "/api/v1/organizations/org_1/match_comments/uploaded",
           params: { text: %("#{first.id}","txn_out","cmt_fromscript","created","") }, headers: auth_headers, as: :json
      assert_response :success
      assert_equal 1, body["recorded"]
      assert_equal 1, body["awaiting_upload"]
      assert_equal "cmt_fromscript", first.reload.hcb_comment_id

      post "/api/v1/organizations/org_1/match_comments/uploaded", params: { text: "" }, headers: auth_headers, as: :json
      assert_response :bad_request
      post "/api/v1/organizations/org_1/match_comments/export", params: { all: true }, headers: auth_headers, as: :json
      assert_equal 1, body["comments"].size, "everything still outstanding, which is no longer the one just recorded"

      # HCB engineering uploads one of them.
      uploaded = MatchComment.find_by!(match_id: match_id, hcb_transaction_id: "txn_in").content
      @client.instance_variable_get(:@comments)["txn_in"] = [ { "id" => "cmt_up", "content" => uploaded } ]

      post "/api/v1/organizations/org_1/match_comments/verify", headers: auth_headers, as: :json
      assert_response :success
      assert_equal 1, body["found"]
      assert_equal 0, body["awaiting_upload"]
      assert_equal 2, body["posted"]
    end
  end

  test "a reader cannot export the list or start a backfill" do
    OrganizationSetting.find_by!(hcb_organization_id: "org_1").update!(match_comments_enabled: true)

    with_hcb("reader") do
      post "/api/v1/organizations/org_1/match_comments/export", headers: auth_headers, as: :json
      assert_response :forbidden
      post "/api/v1/organizations/org_1/match_comments/backfill", params: { mode: "post" }, headers: auth_headers, as: :json
      assert_response :forbidden
    end
  end
end
