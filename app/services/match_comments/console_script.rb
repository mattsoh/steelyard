module MatchComments
  # The other half of the list for HCB engineering: the script that turns the
  # CSV into comments. One fixed script (script/hcb_console_steelyard_comments.rb)
  # rather than one written per list -- HCB engineering reads it once, and from
  # then on every hand-over is the same two things: this, and a CSV.
  #
  # It runs on HCB's production Rails console, takes the CSV pasted in (or a
  # path to it), and saves a results file: a small CSV with one row per comment
  # saying which HCB comment it became. That file is what comes back here; see
  # MatchComments::RecordUploads.
  module ConsoleScript
    PATH = Rails.root.join("script/hcb_console_steelyard_comments.rb")

    # The results file's columns, in order. Result is "created", "existing"
    # (it was already there) or "error", with the reason under Detail.
    RESULT_COLUMNS = [ "Steelyard comment ID", "Transaction ID", "HCB comment ID", "Result", "Detail" ].freeze

    def self.source = PATH.read
  end
end
