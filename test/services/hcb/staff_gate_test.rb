require "test_helper"

class Hcb::StaffGateTest < ActiveSupport::TestCase
  def setup
    @user = User.create!(hcb_user_id: "usr_1", name: "Matt", access_token: "a", refresh_token: "b",
                         token_expires_at: 1.hour.from_now)
  end

  def client(identity) = FakeHcbClient.new(user: identity)

  def stale!(staff: true, checked_at: 1.day.ago)
    @user.update!(hcb_staff: staff, hcb_staff_checked_at: checked_at)
  end

  # Raises if the gate asks HCB at all.
  class UnreachableClient
    def initialize(error) = @error = error
    def user = raise(@error)
  end

  test "a recent yes is trusted without asking HCB" do
    assert Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(RuntimeError.new("asked HCB")))
  end

  test "a stale yes is re-confirmed and stamped" do
    stale!

    assert Hcb::StaffGate.allows?(@user, client: client("id" => "usr_1", "admin" => true))
    assert_in_delta Time.current, @user.reload.hcb_staff_checked_at, 5.seconds
  end

  test "an auditor counts" do
    stale!

    assert Hcb::StaffGate.allows?(@user, client: client("id" => "usr_1", "admin" => false, "auditor" => true))
  end

  # The case the gate exists for: an account from before the gate, or one whose
  # owner has since lost admin. Never checked is the state every pre-existing
  # row is migrated into.
  test "a user HCB no longer vouches for loses their tokens and stored HCB credentials" do
    stale!(staff: false, checked_at: nil)
    token = ApiToken.mint!(user: @user, name: "script")

    assert_not Hcb::StaffGate.allows?(@user, client: client("id" => "usr_1", "admin" => false))

    assert token.reload.revoked?
    assert_nil ApiToken.authenticate(token.plaintext)
    @user.reload
    assert_not @user.hcb_staff
    assert_nil @user.access_token
    assert_nil @user.refresh_token
  end

  test "a payload missing the flags is a no" do
    stale!

    assert_not Hcb::StaffGate.allows?(@user, client: client("id" => "usr_1"))
  end

  test "a yes about somebody else is a no" do
    stale!

    assert_not Hcb::StaffGate.allows?(@user, client: client("id" => "usr_other", "admin" => true))
  end

  test "a recent no is not re-asked" do
    stale!(staff: false, checked_at: 1.minute.ago)

    assert_not Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(RuntimeError.new("asked HCB")))
  end

  test "HCB being unreachable doesn't lock out someone verified within the grace period" do
    stale!(checked_at: 1.hour.ago)

    assert Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(Faraday::TimeoutError.new("timeout")))
  end

  test "HCB being unreachable is a no once the grace period has passed" do
    stale!(checked_at: Hcb::StaffGate::OUTAGE_GRACE.ago - 1.minute)

    assert_not Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(Faraday::TimeoutError.new("timeout")))
  end

  test "HCB being unreachable never admits someone who was never verified" do
    stale!(staff: false, checked_at: nil)

    assert_not Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(Faraday::ConnectionFailed.new("down")))
  end

  test "an expired HCB authorization surfaces as a re-login, not as a verdict" do
    stale!

    assert_raises(Hcb::TokenExpiredError) do
      Hcb::StaffGate.allows?(@user, client: UnreachableClient.new(Hcb::TokenExpiredError.new("expired")))
    end
    assert @user.reload.hcb_staff
  end
end
