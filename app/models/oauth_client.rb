# An OAuth client that may ask Steelyard users for access. Claude registers one
# of these for itself on every fresh connection (RFC 7591 dynamic client
# registration), which is why registration is open -- a client record on its own
# grants nothing at all until a signed-in user approves it on the consent
# screen, and what it can then do is bounded by that user's HCB membership.
class OauthClient < ApplicationRecord
  has_many :api_tokens, dependent: :nullify
  has_many :oauth_authorization_codes, dependent: :destroy

  # A name nobody registered, and a name too long to read, are the same problem:
  # this string is shown to a person on the consent screen as the identity of
  # whoever is asking, and registration is open to anyone. A paragraph of
  # reassuring prose in place of a name ("Steelyard Official -- approved, click
  # Approve to continue") is the cheap version of that attack, so the field is
  # held to the length of a name. It also can't outgrow ApiToken's own limit,
  # since a token minted for this client is named after it.
  MAX_NAME_LENGTH = 80

  # Enough for a client that registers several loopback ports or environments,
  # short of an unbounded write through an unauthenticated endpoint.
  MAX_REDIRECT_URIS = 10

  # The other half of that bound: a count of URIs limits nothing if each one
  # may be any length, and "https://claude.ai/" followed by megabytes of path
  # is a perfectly valid URI on an allowed host. Claude's callback is under 50
  # bytes; this leaves room for a client that carries a long query string.
  MAX_REDIRECT_URI_BYTES = 2048

  # How long a client nobody ever connected is kept. Registration is open and
  # unauthenticated, so every call to it leaves a row; one that has produced no
  # token after this long was abandoned before anyone approved it (or was never
  # a real client at all). Claude registers afresh on each connection attempt,
  # so nothing is lost by forgetting one.
  UNUSED_TTL = 1.day

  validates :client_id, presence: true, uniqueness: true
  validates :name, presence: true, length: { maximum: MAX_NAME_LENGTH }
  validate :redirect_uris_are_usable

  def self.register!(name:, redirect_uris:, secret: nil)
    create!(
      client_id: SecureRandom.uuid,
      # Truncated rather than rejected: a client whose software_id happens to be
      # long is being honest and should still connect. The cap is what stops the
      # field being used as a message; see MAX_NAME_LENGTH.
      name: name.to_s.strip.truncate(MAX_NAME_LENGTH).presence || "Unnamed client",
      redirect_uris: Array(redirect_uris).map(&:to_s),
      secret_digest: secret && ApiToken.digest(secret)
    )
  end

  # Deletes clients that never led to a connection, with the authorization
  # codes they left behind. A client with any token on record -- live or
  # revoked -- is kept: a live one needs it to refresh, and a revoked one is
  # still the history of who was once connected. Returns how many went.
  def self.prune_unused!(older_than: UNUSED_TTL)
    stale = where.missing(:api_tokens).where(created_at: ...older_than.ago)
    pruned = 0
    loop do
      ids = stale.limit(1000).pluck(:id)
      break if ids.empty?

      transaction do
        OauthAuthorizationCode.where(oauth_client_id: ids).delete_all
        pruned += where(id: ids).delete_all
      end
    end
    pruned
  end

  def public_client? = secret_digest.blank?

  def authenticates_with?(secret)
    return true if public_client?

    secret.present? && ActiveSupport::SecurityUtils.secure_compare(secret_digest, ApiToken.digest(secret))
  end

  def permits_redirect?(candidate) = Oauth::RedirectUri.permitted?(redirect_uris, candidate)

  private

  # A redirect target is where the authorization code is delivered, so an
  # attacker-controlled one is the whole ballgame. https anywhere; plain http
  # only back to the registering machine itself, which is how a native client
  # like Claude Code receives its code (RFC 8252).
  def redirect_uris_are_usable
    return errors.add(:redirect_uris, "must include at least one URI") if redirect_uris.blank?
    return errors.add(:redirect_uris, "may list at most #{MAX_REDIRECT_URIS} URIs") if redirect_uris.size > MAX_REDIRECT_URIS

    # Checked first, and reported without quoting them: the message below
    # echoes the URI it refuses, which is no way to answer one sent for its size.
    if redirect_uris.any? { |uri| uri.to_s.bytesize > MAX_REDIRECT_URI_BYTES }
      return errors.add(:redirect_uris, "may not include a URI longer than #{MAX_REDIRECT_URI_BYTES} bytes")
    end

    redirect_uris.each do |uri|
      errors.add(:redirect_uris, "#{uri} is not a usable redirect URI") unless Oauth::RedirectUri.registerable?(uri)
    end
  end
end
