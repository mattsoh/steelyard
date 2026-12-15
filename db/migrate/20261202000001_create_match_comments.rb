class CreateMatchComments < ActiveRecord::Migration[8.1]
  def change
    # Off unless a manager turns it on for the organization: commenting writes
    # to HCB, which nothing else in this app does.
    add_column :organization_settings, :match_comments_enabled, :boolean, null: false, default: false

    # One row per admin comment a match asks for on HCB -- whether it was
    # posted through the API (and if so, where it ended up), or held back for
    # the CSV export because the match was too large to post one by one. See
    # MatchComments.
    create_table :match_comments do |t|
      t.references :match, null: false, foreign_key: true
      t.string :hcb_organization_id, null: false
      t.string :hcb_transaction_id, null: false
      # Who the comment is attributed to: the person who made the match.
      t.references :user, null: false, foreign_key: true
      t.text :content, null: false
      t.integer :status, null: false, default: 0
      # Where the comment lives on HCB once posted.
      t.string :hcb_comment_id
      t.string :hcb_comment_url
      t.datetime :posted_at
      t.text :error
      # When this row last went out in a CSV download.
      t.datetime :exported_at
      t.timestamps
    end

    add_index :match_comments, [ :hcb_organization_id, :status ]
  end
end
