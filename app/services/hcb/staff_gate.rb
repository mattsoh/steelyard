module Hcb
  # Steelyard is for HCB staff only: admins and auditors (HCB's read-only
  # admins). This is the one place that decides whether a user still is one.
  #
  # The login callback asks HCB once, but a login is not the only way in: a
  # session cookie, a hand-minted API token and an OAuth connection all outlive
  # it, some of them indefinitely. So every authenticated request -- browser or
  # token -- comes through here, and HCB is asked again whenever the last answer
  # is older than RECHECK_AFTER. Someone who loses admin on HCB loses Steelyard
  # within that window, on every surface at once, and their tokens are revoked
  # rather than merely refused so they stay dead if the flag ever comes back.
  class StaffGate
    # How long an answer from HCB is trusted before it's asked again. One extra
    # HCB request per active user per window, against the shared rate limit.
    RECHECK_AFTER = ENV.fetch("HCB_STAFF_RECHECK_INTERVAL", 15.minutes).to_i.seconds

    # How long the last *yes* survives HCB being unreachable. Without it an HCB
    # outage would lock out everyone whose answer happened to expire during it;
    # with it unbounded, an outage (or a blocked request) would be a way to
    # keep access HCB has since taken away.
    OUTAGE_GRACE = ENV.fetch("HCB_STAFF_OUTAGE_GRACE", 6.hours).to_i.seconds

    DENIED_MESSAGE = "Steelyard is only available to HCB admins and auditors.".freeze

    # Both flags are HCB's own (`User#admin?`, `User#auditor?`) and have to be
    # strictly `true`; a payload missing them is a no.
    def self.staff?(identity)
      identity.is_a?(Hash) && (identity["admin"] == true || identity["auditor"] == true)
    end

    def self.allows?(user, client: Hcb::Client.new(user))
      new(user, client).allows?
    end

    # Recorded by the login callback, which has just asked HCB itself.
    def self.confirm!(user)
      user.update!(hcb_staff: true, hcb_staff_checked_at: Time.current)
    end

    def initialize(user, client)
      @user = user
      @client = client
    end

    # Raises Hcb::TokenExpiredError when HCB can't be asked because the user's
    # own authorization has lapsed -- callers already turn that into "log in
    # again", and the login callback runs this same check.
    def allows?
      return @user.hcb_staff if fresh?

      recheck!
    rescue OAuth2::Error, Faraday::Error => e
      Rails.logger.warn("[staff-gate] could not reach HCB for user #{@user.id}: #{e.class}")
      @user.hcb_staff && within_outage_grace?
    end

    private

    def fresh?
      @user.hcb_staff_checked_at.present? && @user.hcb_staff_checked_at > RECHECK_AFTER.ago
    end

    def within_outage_grace?
      @user.hcb_staff_checked_at.present? && @user.hcb_staff_checked_at > OUTAGE_GRACE.ago
    end

    def recheck!
      identity = @client.user
      # The answer has to be about this user. It always is -- the request is
      # made with their own token -- but a yes for somebody else is not a yes.
      if self.class.staff?(identity) && identity["id"] == @user.hcb_user_id
        self.class.confirm!(@user)
        true
      else
        revoke!
        false
      end
    end

    # Everything that could act as this person stops: their API tokens and
    # OAuth connections are revoked, and the HCB credentials held for them are
    # dropped so no background job can go on using them either. Their matches
    # and the audit trail are left exactly as they are.
    def revoke!
      User.transaction do
        @user.api_tokens.active.update_all(revoked_at: Time.current)
        @user.update!(
          hcb_staff: false, hcb_staff_checked_at: Time.current,
          access_token: nil, refresh_token: nil, token_expires_at: nil
        )
      end
      Rails.logger.warn("[staff-gate] user #{@user.id} is no longer an HCB admin or auditor; access revoked")
    end
  end
end
