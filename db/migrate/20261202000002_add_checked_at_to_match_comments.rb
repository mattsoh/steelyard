class AddCheckedAtToMatchComments < ActiveRecord::Migration[8.1]
  def change
    # When Steelyard last looked on HCB for a comment someone was meant to add
    # by hand (see MatchComments::Verify), so each look starts with the ones
    # looked at longest ago rather than the same handful every time.
    add_column :match_comments, :checked_at, :datetime
  end
end
