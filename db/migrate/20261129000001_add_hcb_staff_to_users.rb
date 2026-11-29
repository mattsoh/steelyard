class AddHcbStaffToUsers < ActiveRecord::Migration[8.1]
  def change
    # Whether HCB last said this person is an admin or auditor, and when it was
    # asked (see Hcb::StaffGate). The login callback used to be the only place
    # that was checked, which left every session and API token minted before
    # the check existed -- and every one belonging to someone who has since
    # lost admin -- working indefinitely.
    #
    # Existing rows deliberately start out unverified (false, never checked)
    # rather than being backfilled as staff: the first request each of them
    # makes, by session or by token, asks HCB before it is served.
    add_column :users, :hcb_staff, :boolean, null: false, default: false
    add_column :users, :hcb_staff_checked_at, :datetime
  end
end
