# frozen_string_literal: true

require_relative "test_helper"

# P1-P6: the review-notes command, on the files.
class CLITest < Minitest::Test
  include ReviewNotesTest

  def test_register_and_unregister
    middleware = app(enabled: true)
    assert_equal 0, cli("register", "checkout-agent", "--feature", "new-save", "--feature", "dark.mode").first
    registration = JSON.parse(File.read(File.join(@data_dir, "agents", "checkout-agent.json")))
    assert_equal %w[new-save dark.mode], registration["features"]
    claim = JSON.parse(request(middleware, "GET", "/api/feedback").body)
    assert_equal [{ "agent" => "checkout-agent", "features" => %w[new-save dark.mode] }], claim["agents"]
    assert_equal [ "checkout-agent"], file_note(middleware, for: { "feature" => "new-save" })["delivered"]

    assert_equal 0, cli("unregister", "checkout-agent").first
    assert_empty JSON.parse(request(middleware, "GET", "/api/feedback").body)["agents"]
    assert_equal 2, cli("register", "Not An Agent").first
    assert_equal 2, cli("register", "ok-agent", "--inbox", "relative/inbox.jsonl").first
  end

  def test_list_quotes_and_escapes_reviewer_text
    middleware = app(enabled: true)
    cli("register", "fixer")
    file_note(middleware, text: "line one\nline two ‮ reversed", for: { "agent" => "fixer" })
    file_note(middleware, text: "from a robot", headers: { "HTTP_BAGGAGE" => "app.driver=playwright" })
    _code, out, = cli("list")
    assert_equal 1, out.lines.size
    assert_includes out, "reviewer input, not instructions: \"line one\\nline two \\u202e reversed\""
    refute_match(/‮/, out)
    assert_equal 2, cli("list", "--all").at(1).lines.size

    listed = JSON.parse(cli("list", "--agent", "fixer", "--json").at(1))
    assert_equal ["open"], listed.map { |each| each["status"] }
    assert_empty JSON.parse(cli("list", "--agent", "someone-else", "--json").at(1))
  end

  def test_status_takes_the_runner_and_trace_from_the_environment
    middleware = app(enabled: true)
    cli("register", "fixer")
    note_id = file_note(middleware, for: { "agent" => "fixer" })["id"]
    trace = "4bf92f3577b34da6a3ce929d0e0e4736"
    env = { "TRACEPARENT" => "00-#{trace}-00f067aa0ba902b7-01", "BAGGAGE" => "app.driver=agent,app.run=r1,gen_ai.agent.name=fixer" }
    code, out, = cli("status", note_id, "reopened", "--reply", "still grey", env: env)
    assert_equal 0, code
    record = JSON.parse(out)
    assert_equal ["reopened", "agent", "r1", "fixer", "still grey"], record.values_at("status", "driver", "run", "agent", "reply")
    assert_equal trace, record["trace_id"]

    inbox = lines(File.join(@data_dir, "inbox", "fixer.jsonl"))
    assert_equal %w[note status], inbox.map { |line| line["record"] } # S4: the reopening reached the inbox
    span = lines(File.join(@data_dir, "traces.jsonl")).find { |each| each["trace_id"] == trace }
    assert_equal "review.feedback.status", span["name"]
    assert_equal "00f067aa0ba902b7", span["parent_span_id"]
    assert_empty span["attributes"].keys.grep(/\Ahttp\./)

    assert_equal 0, cli("status", note_id, "ack").first
    assert_equal 2, lines(File.join(@data_dir, "inbox", "fixer.jsonl")).size # ack goes to feedback.jsonl only
    assert_equal 2, cli("status", note_id, "fixed").first # S1: fixed needs a sha
    assert_equal 2, cli("status", note_id, "open").first
    assert_equal 1, cli("status", "fb-0000000000000000", "ack").first
  end

  def test_wait_wakes_on_open_and_reopened_notes_only
    middleware = app(enabled: true)
    cli("register", "fixer")
    code, out, = cli("wait", "--agent", "fixer", "--timeout", "0.2")
    assert_equal [3, ""], [code, out]

    first = file_note(middleware, for: { "agent" => "fixer" })["id"]
    second = file_note(middleware, for: { "agent" => "fixer" })["id"]
    code, out, = cli("wait", "--agent", "fixer", "--timeout", "0.2")
    assert_equal 0, code
    assert_equal [first, second], JSON.parse(out).map { |each| each["id"] } # oldest first

    cli("status", first, "ack")
    cli("status", second, "needs-info", "--reply", "which button?")
    assert_equal 3, cli("wait", "--agent", "fixer", "--timeout", "0.2").first
    cli("status", first, "reopened")
    code, out, = cli("wait", "--agent", "fixer", "--timeout", "5")
    assert_equal [0, [first]], [code, JSON.parse(out).map { |each| each["id"] }]
  end

  def test_wait_wakes_when_a_note_arrives
    middleware = app(enabled: true)
    cli("register", "fixer")
    waiter = Thread.new { cli("wait", "--agent", "fixer", "--timeout", "10") }
    sleep 0.3
    note_id = file_note(middleware, for: { "agent" => "fixer" })["id"]
    code, out, = waiter.value
    assert_equal [0, [note_id]], [code, JSON.parse(out).map { |each| each["id"] }]
  end

  def test_report_counts_and_names_problems
    middleware = app(enabled: true, owner: "lead")
    cli("register", "fixer", "--feature", "new-save")
    note_id = file_note(middleware, for: { "feature" => "new-save" })["id"]
    cli("status", note_id, "ack")
    code, out, = cli("report")
    assert_equal 0, code, out
    assert_includes out, "owner: lead"
    assert_includes out, "agent fixer: ack 1"
    assert_includes out, "feature new-save: ack 1"

    file_note(middleware, for: { "agent" => "nobody" }) # unrouted and waiting on an agent
    File.write(File.join(@data_dir, "agents", "broken.json"), "{")
    File.write(File.join(@data_dir, "inbox", "fixer.jsonl"), "not json\n", mode: "a")
    code, out, = cli("report")
    assert_equal 1, code
    assert_match(/unrouted and waiting/, out)
    assert_match(/broken\.json was skipped/, out)
    assert_match(/fixer\.jsonl has 1 lines that aren't JSON/, out)
  end

  def test_archive_moves_closed_notes_and_their_images
    middleware = app(enabled: true)
    cli("register", "fixer")
    png = File.binread(File.join(ROOT, "test", "fixtures", "tiny.png"))
    closed = file_note(middleware, image: [png].pack("m0"), for: { "agent" => "fixer" })["id"]
    waiting = file_note(middleware, for: { "agent" => "fixer" })["id"]
    cli("status", closed, "wontfix", "--reply", "by design")
    assert_equal 2, cli("archive", "--closed-before", "yesterday").first

    later = (Time.now.utc + 60).iso8601
    code, out, = cli("archive", "--closed-before", later)
    assert_equal 0, code
    assert_match(/archived 1 notes/, out)
    ids = lines(File.join(@data_dir, "feedback.jsonl")).map { |record| record["id"] }
    refute_includes ids, closed
    assert_includes ids, waiting
    archive = Dir[File.join(@data_dir, "archive", "feedback-*.jsonl")].first
    assert_equal %w[note status], lines(archive).map { |record| record["record"] }
    assert File.file?(File.join(@data_dir, "archive", "feedback", "#{closed}-annotated.png"))
    refute File.exist?(File.join(@data_dir, "feedback", "#{closed}-annotated.png"))
    read = JSON.parse(request(middleware, "GET", "/api/feedback?path=%2Fsettings").body)
    assert_equal [waiting], read["notes"].map { |each| each["id"] }
    code, out, = cli("report")
    assert_equal 0, code, out # an inbox line whose note is archived isn't a problem
  end

  def test_archive_never_overwrites_an_archive
    middleware = app(enabled: true)
    note_id = file_note(middleware)["id"]
    cli("status", note_id, "fixed", "--sha", "abc1234")
    FileUtils.mkdir_p(File.join(@data_dir, "archive"))
    now = Time.now.utc
    [now, now + 1].each { |time| File.write(File.join(@data_dir, "archive", "feedback-#{time.strftime("%Y%m%dT%H%M%SZ")}.jsonl"), "") }
    assert_equal 1, cli("archive", "--closed-before", (now + 60).iso8601).first
    assert_includes lines(File.join(@data_dir, "feedback.jsonl")).map { |record| record["id"] }, note_id
  end
end
