# frozen_string_literal: true

require_relative "test_helper"
require "open3"

# S6, R4's 409 and P1's derived agent: after a route, only the route's agent or
# the reviewer writes a status. The gate doesn't check S6 yet.
class RoutedStatusTest < Minitest::Test
  include ReviewNotesTest

  GIT_ENV = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }.freeze

  def feedback = lines(File.join(@data_dir, "feedback.jsonl"))
  def inbox(agent) = lines(File.join(@data_dir, "inbox", "#{agent}.jsonl"))
  def as(agent) = { "HTTP_BAGGAGE" => "gen_ai.agent.name=#{agent}" }

  def status(middleware, note_id, body, headers: {})
    request(middleware, "POST", "/api/feedback/#{note_id}", body: body, headers: headers)
  end

  def route(middleware, note_id, agent)
    response = request(middleware, "POST", "/api/feedback/#{note_id}/route", body: { "agent" => agent })
    assert_equal 200, response.status, response.body
  end

  # A note for first, routed to second.
  def routed
    middleware = app(enabled: true)
    cli("register", "first")
    cli("register", "second")
    note_id = file_note(middleware, for: { "agent" => "first" })["id"]
    route(middleware, note_id, "second")
    [middleware, note_id]
  end

  # Everything a refusal must leave as it was.
  def written = [feedback, inbox("first"), inbox("second"), lines(File.join(@data_dir, "inbox", "_unrouted.jsonl"))]

  def test_before_any_route_every_agent_is_taken
    middleware = app(enabled: true)
    cli("register", "first")
    note_id = file_note(middleware, for: { "agent" => "first" })["id"]
    assert_equal 200, status(middleware, note_id, { "status" => "ack" }, headers: as("someone-else")).status
  end

  def test_the_routed_agent_is_taken_over_http_and_from_the_cli
    middleware, note_id = routed
    response = status(middleware, note_id, { "status" => "ack" }, headers: as("second"))
    assert_equal 200, response.status, response.body
    assert_equal "second", JSON.parse(response.body)["agent"]

    code, out, err = cli("status", note_id, "fixed", "--sha", "abc1234", env: { "BAGGAGE" => "gen_ai.agent.name=second" })
    assert_equal [0, ""], [code, err]
    assert_equal %w[fixed second], JSON.parse(out).values_at("status", "agent")
  end

  def test_another_agent_is_refused_over_http_with_409_and_nothing_written
    middleware, note_id = routed
    before = written
    %w[ack reopened].each do |sent|
      response = status(middleware, note_id, { "status" => sent }, headers: as("first"))
      assert_equal 409, response.status, response.body
      assert_equal "application/json", response.headers["content-type"]
      error = JSON.parse(response.body)
      assert_equal ["error"], error.keys
      assert_equal ["message"], error["error"].keys
      assert_includes error["error"]["message"], "second"
      assert_includes error["error"]["message"], "route"
    end
    assert_equal before, written
    assert_equal "open", ReviewNotes::Store.new(@data_dir).view(note_id).status

    spans = lines(File.join(@data_dir, "traces.jsonl")).select { |span| span["attributes"]["http.response.status_code"] == 409 }
    assert_equal [%w[routed first ERROR]] * 2,
                 spans.map { |span| [*span["attributes"].values_at("app.feedback.problem", "gen_ai.agent.name"), span["status"]["code"]] }
  end

  def test_another_agent_is_refused_by_the_cli_with_exit_1
    _middleware, note_id = routed
    before = written
    code, out, err = cli("status", note_id, "ack", env: { "BAGGAGE" => "gen_ai.agent.name=first" })
    assert_equal [1, ""], [code, out]
    assert_includes err, "second"
    assert_includes err, "route"
    assert_equal before, written

    code, = cli("status", note_id, "ack", env: { "REVIEW_NOTES_AGENT" => "first" }) # I3's override, no BAGGAGE
    assert_equal 1, code
    assert_equal before, written
  end

  # P1: no agent in BAGGAGE, no REVIEW_NOTES_AGENT: the checkout's I3 agent
  # (agent/first gives first) is named, so S6 needs no configuration.
  def test_the_cli_names_the_checkouts_derived_agent
    _middleware, note_id = routed
    checkout = File.realpath(Dir.mktmpdir("review-notes-checkout-"))
    git = ->(*args) { Open3.capture2e(GIT_ENV, "git", "-C", checkout, *args).last.success? || flunk("git #{args.first}") }
    git.("init", "-q", "-b", "agent/first")
    git.("-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "start")
    run = lambda do |dir|
      out = StringIO.new
      err = StringIO.new
      code = ReviewNotes::CLI.start(["status", note_id, "ack", "--data-dir", @data_dir], out: out, err: err,
                                                                                         env: GIT_ENV, dir: dir)
      [code, out.string, err.string]
    end
    before = written
    code, _out, err = run.(checkout)
    assert_equal 1, code
    assert_includes err, "second"
    assert_equal before, written

    git.("checkout", "-q", "-b", "agent/second")
    code, out, = run.(checkout)
    assert_equal 0, code
    assert_equal "second", JSON.parse(out)["agent"]
  ensure
    FileUtils.rm_rf(checkout) if checkout
  end

  def test_the_reviewer_naming_no_agent_is_always_taken
    middleware, note_id = routed
    response = status(middleware, note_id, { "status" => "needs-info", "reply" => "which page?" })
    assert_equal 200, response.status, response.body
    refute JSON.parse(response.body).key?("agent")
    response = status(middleware, note_id, { "status" => "ack" }, headers: { "HTTP_BAGGAGE" => "app.driver=human" })
    assert_equal 200, response.status
  end

  def test_a_second_route_moves_the_rule
    middleware, note_id = routed
    route(middleware, note_id, "first")
    assert_equal 409, status(middleware, note_id, { "status" => "ack" }, headers: as("second")).status
    assert_equal 200, status(middleware, note_id, { "status" => "ack" }, headers: as("first")).status
    code, = cli("status", note_id, "wontfix", env: { "BAGGAGE" => "gen_ai.agent.name=second" })
    assert_equal 1, code
    code, = cli("status", note_id, "wontfix", env: { "BAGGAGE" => "gen_ai.agent.name=first" })
    assert_equal 0, code
    assert_equal %w[ack wontfix], feedback.select { |line| line["record"] == "status" }.map { |line| line["status"] }
  end

  # The order of R4's answers: a bad body is a 400 and an unknown id a 404
  # before S6 looks at the agent.
  def test_a_bad_request_or_unknown_note_is_refused_before_s6
    middleware, note_id = routed
    assert_equal 400, status(middleware, note_id, { "status" => "done" }, headers: as("first")).status
    assert_equal 404, status(middleware, "fb-0000000000000000", { "status" => "ack" }, headers: as("first")).status
  end
end
