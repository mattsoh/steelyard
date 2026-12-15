require "test_helper"

# The script runs on HCB, not here, so it's run against stand-ins for the three
# things it touches there: HcbCode, User and the comments association. What's
# under test is the whole errand two people do by hand: the CSV Steelyard
# writes, read by the script on HCB's console, and the results file that saves
# read back in through MatchComments::RecordUploads.
class MatchComments::ConsoleScriptTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  class FakeComment
    attr_reader :content, :user, :admin_only, :public_id

    def initialize(list, content:, user:, admin_only:)
      @list = list
      @content = content
      @user = user
      @admin_only = admin_only
    end

    def save!
      raise "Validation failed: Content can't be blank" if content.blank?

      @public_id = "cmt_#{@list.registry.size + 1}x"
      @list << self
      @list.registry << self
      @list.whodunnits << PaperTrail.request.whodunnit
      send_notification_email
    end

    def send_notification_email = @list.emails << public_id
  end

  class FakeComments < Array
    attr_reader :registry, :whodunnits, :emails

    def initialize(registry, whodunnits, emails)
      super()
      @registry = registry
      @whodunnits = whodunnits
      @emails = emails
    end

    def build(**attributes) = FakeComment.new(self, **attributes)
  end

  FakeHcbCode = Struct.new(:comments)
  FakeUser = Struct.new(:id, :public_id)

  # A stand-in for HCB's console: the constants the script names, resolved
  # here instead of to Steelyard's own models.
  def hcb(transactions:, users:)
    @created = []
    @whodunnits = []
    @emails = []
    codes = transactions.index_with { FakeHcbCode.new(FakeComments.new(@created, @whodunnits, @emails)) }
    people = users.each_with_index.to_h { |id, i| [ id, FakeUser.new(100 + i, id) ] }

    sandbox = Module.new
    sandbox.const_set(:HcbCode, Class.new { define_singleton_method(:find_by_public_id) { |id| codes[id] } })
    sandbox.const_set(:User, Class.new { define_singleton_method(:find_by_public_id) { |id| people[id] } })
    # HCB's app folder, which is where the results file goes (in its tmp/).
    root = Pathname.new(Dir.mktmpdir("hcb"))
    root.join("tmp").mkpath
    (@roots ||= []) << root
    sandbox.const_set(:Rails, Struct.new(:root).new(root))
    sandbox
  end

  def teardown
    @roots&.each(&:rmtree)
  end

  # The results file the script said it saved, as HCB engineering sends it back.
  def results_file(output)
    path = output[/^Results saved to: (.+)$/, 1]
    assert path, "the script should name the file it saved:\n#{output}"
    File.read(path)
  end

  # Pastes the script into that console, then `typed` at its prompt -- by
  # default the CSV and then the end of the input (Ctrl-D), the way the script
  # asks for it.
  def run_script(sandbox, csv, typed: "#{csv}\n", script: MatchComments::ConsoleScript.source)
    stdin = $stdin
    $stdin = StringIO.new(typed)
    # A console defines the script's method on everything; here it lands on the
    # sandbox, which is extended with itself so the script's last line finds it.
    sandbox.extend(sandbox)
    capture_io { sandbox.module_eval(script) }.first
  ensure
    $stdin = stdin
  end

  def setup
    @user = User.create!(hcb_user_id: "usr_ada", name: "=Ada", email: "ada@example.com", access_token: "a", refresh_token: "b", token_expires_at: 1.hour.from_now)
    OrganizationSetting.create!(hcb_organization_id: "org_1", match_comments_enabled: true, updated_by: @user)
    by_id = {
      "txn_in" => Hcb::TransactionPresenter.new({ "id" => "txn_in", "date" => "2026-01-01", "memo" => "Donation — it's \"big\", \#{x}", "amount_cents" => 10_000 }),
      "txn_out" => Hcb::TransactionPresenter.new({ "id" => "txn_out", "date" => "2026-01-02", "memo" => "Grant", "amount_cents" => -10_000 })
    }
    @match = Matches::Create.new(
      organization_id: "org_1", user: @user, incoming_ids: [ "txn_in" ], outgoing_ids: [ "txn_out" ],
      note: "Two lines\nEND\nof note, with a \"quote\"", transactions_by_id: by_id
    ).call.match
    @match.match_comments.update_all(status: MatchComment.statuses[:held])
    clear_enqueued_jobs
  end

  class NoLedger
    def transaction_by_id(_id, remote: true) = nil
  end

  # The CSV exactly as the browser saves it.
  def export(all: false)
    rows = MatchComments::Export.new(organization_id: "org_1", ledger: NoLedger.new, all: all).call
    [ rows, MatchComments::Export.csv(rows) ]
  end

  test "the script is valid Ruby that names every column it reads the way the CSV writes it" do
    script = MatchComments::ConsoleScript.source
    assert_nothing_raised { RubyVM::InstructionSequence.compile(script) }

    script.scan(/row\["([^"]+)"\]/).flatten.uniq.each do |column|
      assert_includes MatchComments::Export::COLUMNS.keys, column, "the script reads a column the CSV doesn't have"
    end
  end

  test "the CSV is one quoted row per comment, with the columns HCB engineering was promised" do
    rows, csv = export
    header = csv.delete_prefix("﻿").lines.first.chomp

    assert csv.start_with?("﻿"), "Excel needs the byte-order mark to read the emoji"
    assert_equal MatchComments::Export::COLUMNS.keys.map { |name| %("#{name}") }.join(","), header
    assert_includes csv, %(\r\n"in","#{rows.first[:content].gsub('"', '""')}","yes","usr_ada","ada@example.com","'=Ada","txn_in",)
    assert_includes csv, %(\r\n"out",")
    assert_includes csv, %("#{rows.first[:id]}","#{rows.first[:checksum]}"\r\n)
    assert_equal 3, csv.scan(/"\r\n/).size, "a header and two rows"
  end

  test "given the CSV on HCB's console, it adds each comment as its author, admin-only, exactly as written" do
    rows, csv = export
    output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv)

    assert_equal 2, @created.size
    @created.zip(rows).each do |comment, row|
      assert_equal row[:content], comment.content, "the comment has to survive the trip character for character"
      assert_equal "usr_ada", comment.user.public_id
      assert_equal true, comment.admin_only
    end
    assert_equal [ 100, 100 ], @whodunnits, "HCB's own history should name the author, not nobody"
    assert_empty @emails, "a bulk upload sends no notification emails"
    assert_match(/2 added, 0 already there, 0 failed/, output)
  end

  # A terminal hands the file's CRLF row endings over as doubled newlines.
  test "it reads the CSV the way a terminal pastes it" do
    _rows, csv = export
    pasted = csv.gsub("\r\n", "\n\n")

    output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), pasted)

    assert_match(/2 added, 0 already there, 0 failed/, output)
  end

  test "it reads the CSV from a file on the server just the same" do
    _rows, csv = export
    sandbox = hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada])

    Tempfile.create([ "comments", ".csv" ]) do |file|
      file.write(csv)
      file.flush
      script = MatchComments::ConsoleScript.source.sub(/^steelyard_comments$/, "steelyard_comments #{file.path.inspect}")
      assert_match(/2 added/, run_script(sandbox, csv, typed: "", script: script))
    end
    assert_equal 2, @created.size
  end

  test "it saves a results file in HCB's tmp folder: a row per comment, with the HCB comment it became" do
    rows, csv = export
    sandbox = hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada])
    output = run_script(sandbox, csv)
    path = output[/^Results saved to: (.+)$/, 1]

    assert_equal sandbox::Rails.root.join("tmp").to_s, File.dirname(path)
    assert_match(/\Asteelyard-comments-results-\d{8}-\d{6}\.csv\z/, File.basename(path))
    assert_includes output, %(puts File.read(#{path.inspect})), "for a server no file can be copied off"
    assert_equal <<~CSV, File.read(path)
      #{MatchComments::ConsoleScript::RESULT_COLUMNS.map { |name| %("#{name}") }.join(",")}
      "#{rows.first[:id]}","txn_in","cmt_1x","created",""
      "#{rows.second[:id]}","txn_out","cmt_2x","created",""
    CSV
    assert_no_match(/cmt_/, output.sub(/^Results saved.*/m, ""), "the rows go in the file, not on the screen")
  end

  test "the results file, uploaded, marks every comment posted with where it is" do
    _rows, csv = export
    results = results_file(run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv))

    result = MatchComments::RecordUploads.new(organization_id: "org_1", text: results).call

    assert_equal 2, result.recorded
    assert_equal 0, result.unknown
    assert_empty result.errors
    comments = @match.match_comments.reload.order(:id)
    assert comments.all?(&:posted?)
    assert_equal %w[cmt_1x cmt_2x], comments.map(&:hcb_comment_id)
    assert_equal "https://hcb.hackclub.com/hcb/in#comment-1x", comments.first.hcb_comment_url
    assert_empty MatchComment.for_organization("org_1").awaiting_upload

    again = MatchComments::RecordUploads.new(organization_id: "org_1", text: results).call
    assert_equal 0, again.recorded
    assert_equal 2, again.already
  end

  # However it comes back: printed on the console and pasted into a chat, or
  # opened in a spreadsheet and saved again, which drops the quotes.
  test "the results are read the same pasted from a console or re-saved from a spreadsheet" do
    _rows, csv = export
    results = results_file(run_script(hcb(transactions: %w[txn_in], users: %w[usr_ada]), csv))
    pasted = "irb(main):002> puts File.read(\"/app/tmp/results.csv\")\n#{results.gsub(/^/, "> ")}=> nil\nhere you go!"
    resaved = results.delete('"').gsub("\n", "\r\n")

    [ pasted, resaved ].each do |text|
      @match.match_comments.update_all(status: MatchComment.statuses[:held], hcb_comment_id: nil)
      result = MatchComments::RecordUploads.new(organization_id: "org_1", text: text).call

      assert_equal 1, result.recorded
      assert_equal [ [ "txn_out", "no such transaction" ] ], result.errors.map { |e| [ e[:transaction_id], e[:message] ] }
    end
  end

  test "it takes a place to save the results, and prints them when it can't save at all" do
    _rows, csv = export
    Dir.mktmpdir do |dir|
      chosen = File.join(dir, "results.csv")
      script = MatchComments::ConsoleScript.source.sub(/^steelyard_comments$/, "steelyard_comments out: #{chosen.inspect}")
      output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv, script: script)
      assert_equal chosen, output[/^Results saved to: (.+)$/, 1]
      assert_equal 3, File.readlines(chosen).size

      nowhere = File.join(dir, "missing", "results.csv")
      script = MatchComments::ConsoleScript.source.sub(/^steelyard_comments$/, "steelyard_comments out: #{nowhere.inspect}")
      output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv, script: script)
      assert_match(/Couldn't save the results file/, output)
      assert_equal 2, MatchComments::RecordUploads.new(organization_id: "org_1", text: output).call.recorded
    end
  end

  test "running it twice adds nothing twice, and still reports where the comments are" do
    _rows, csv = export
    sandbox = hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada])
    run_script(sandbox, csv)
    output = run_script(sandbox, csv)

    assert_equal 2, @created.size
    assert_match(/0 added, 2 already there, 0 failed/, output)
    assert_includes results_file(output), %("txn_in","cmt_1x","existing")
    assert_equal 2, MatchComments::RecordUploads.new(organization_id: "org_1", text: results_file(output)).call.recorded
  end

  test "a transaction or user HCB doesn't have is reported, and the rest still go in" do
    _rows, csv = export
    output = run_script(hcb(transactions: %w[txn_in], users: %w[usr_ada]), csv)

    assert_equal 1, @created.size
    assert_match(/1 added, 0 already there, 1 failed/, output)

    assert_match(/failed: \d+ txn_out no such transaction/, output, "whoever ran it sees what didn't go in")

    result = MatchComments::RecordUploads.new(organization_id: "org_1", text: results_file(output)).call
    assert_equal 1, result.recorded
    assert_equal [ "txn_out" ], result.errors.map { |e| e[:transaction_id] }
    assert_match(/no such transaction/, result.errors.first[:message])
    assert @match.match_comments.find_by(hcb_transaction_id: "txn_out").held?
  end

  # A paste that dropped or changed characters must not become a wrong comment.
  test "a comment that changed on the way is refused, not posted" do
    _rows, csv = export
    damaged = csv.sub("Matched in Steelyard", "Matched in Steelyrd")

    output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), damaged)

    assert_equal 1, @created.size
    assert_match(/checksum mismatch/, output)
    assert_match(/1 added, 0 already there, 1 failed/, output)
  end

  test "something that isn't the CSV adds nothing and says so" do
    output = run_script(hcb(transactions: %w[txn_in], users: %w[usr_ada]), "hello,there\n1,2")

    assert_empty @created
    assert_match(/isn't a Steelyard comments CSV/, output)
  end

  test "Ctrl-D with nothing pasted adds nothing and says how to give it the CSV" do
    output = run_script(hcb(transactions: %w[txn_in], users: %w[usr_ada]), "", typed: "")

    assert_empty @created
    assert_match(/No CSV yet/, output)
    assert_no_match(/Results saved/, output)
  end

  test "asked to, it sends HCB's notification emails as usual" do
    _rows, csv = export
    script = MatchComments::ConsoleScript.source.sub(/^steelyard_comments$/, "steelyard_comments notify: true")
    run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv, script: script)

    assert_equal 2, @emails.size
  end

  test "a row is only believed for a comment this organization has, on that transaction" do
    row = @match.match_comments.find_by!(hcb_transaction_id: "txn_in")
    other = Match.create!(hcb_organization_id: "org_2", created_by: @user).match_comments.create!(
      hcb_organization_id: "org_2", hcb_transaction_id: "txn_else", user: @user, content: "x", status: :held
    )
    text = <<~TEXT
      "#{row.id}","txn_out","cmt_wrongtxn","created",""
      "#{other.id}","txn_else","cmt_otherorg","created",""
      "999999","txn_in","cmt_nosuchrow","created",""
    TEXT

    result = MatchComments::RecordUploads.new(organization_id: "org_1", text: text).call

    assert_equal 0, result.recorded
    assert_equal 3, result.unknown
    assert row.reload.held?
    assert other.reload.held?
  end

  test "a comment uploaded for a match undone in the meantime is recorded and marked for deletion" do
    _rows, csv = export
    output = run_script(hcb(transactions: %w[txn_in txn_out], users: %w[usr_ada]), csv)
    Matches::Undo.new(match: @match, user: @user).call

    assert_enqueued_with(job: SyncMatchCommentsJob) do
      MatchComments::RecordUploads.new(organization_id: "org_1", text: results_file(output)).call
    end

    assert @match.match_comments.reload.all?(&:removing?)
    assert_equal %w[cmt_1x cmt_2x], @match.match_comments.order(:id).map(&:hcb_comment_id)
  end
end
