# frozen_string_literal: true

require_relative "test_helper"

# S5, R6, P10 and V2's for and route history; R1's identity; A2 with a main
# data dir. The gate doesn't check these yet (spec.org, Changes, 0.4.0-draft.2).
class RouteTest < Minitest::Test
  include ReviewNotesTest

  def setup
    super
    @main_dir = Dir.mktmpdir("review-notes-main-")
  end

  def teardown
    FileUtils.rm_rf(@main_dir)
    super
  end

  def feedback = lines(File.join(@data_dir, "feedback.jsonl"))
  def inbox(agent, dir: @data_dir) = lines(File.join(dir, "inbox", "#{agent}.jsonl"))

  def route(middleware, note_id, body, headers: {})
    request(middleware, "POST", "/api/feedback/#{note_id}/route", body: body, headers: headers)
  end

  def read_back(middleware, path = "/settings")
    JSON.parse(request(middleware, "GET", "/api/feedback?path=#{path}").body)
  end

  def two_agents
    middleware = app(enabled: true)
    cli("register", "first")
    cli("register", "second")
    note_id = file_note(middleware, for: { "agent" => "first" })["id"]
    [middleware, note_id]
  end

  # --- S5, R6: the route itself

  def test_route_reopens_an_acked_note_and_keeps_the_old_inbox_line
    middleware, note_id = two_agents
    assert_equal 200, request(middleware, "POST", "/api/feedback/#{note_id}", body: { "status" => "ack" }).status
    assert_equal "ack", read_back(middleware)["notes"].first["status"]

    response = route(middleware, note_id, { "agent" => "second" }, headers: { "HTTP_BAGGAGE" => "app.driver=human,app.run=triage-1" })
    assert_equal 200, response.status, response.body
    record = JSON.parse(response.body)
    assert_equal %w[record id time trace_id for delivered untrusted driver run], record.keys
    assert_equal ["route", note_id, { "agent" => "second" }, ["second"], true, "human", "triage-1"],
                 record.values_at("record", "id", "for", "delivered", "untrusted", "driver", "run")

    # the route record, last in feedback.jsonl; the note line itself unchanged
    assert_equal record, feedback.last
    original = feedback.find { |line| line["record"] == "note" }
    assert_equal [{ "agent" => "first" }, ["first"]], original.values_at("for", "delivered")

    # old inbox line stays; the new one is the note's record with the new for and no delivered
    assert_equal [note_id], inbox("first").map { |line| line["id"] }
    routed = inbox("second")
    assert_equal [note_id], routed.map { |line| line["id"] }
    assert_equal({ "agent" => "second" }, routed.first["for"])
    refute routed.first.key?("delivered")
    assert_equal original.except("for", "delivered"), routed.first.except("for")

    # V2: open again (S2), for is the route's, the route last in history
    shown = read_back(middleware)["notes"].first
    assert_equal ["open", { "agent" => "second" }], shown.values_at("status", "for")
    assert_equal %w[ack route], shown["history"].map { |entry| entry["status"] ? entry["status"] : "route" }
    assert_equal({ "route" => "second", "time" => record["time"] }, shown["history"].last)
    assert_equal %w[id time kind text status for history], shown.keys
  end

  def test_a_status_after_a_route_wins_and_a_reopening_goes_to_the_new_agent
    middleware, note_id = two_agents
    route(middleware, note_id, { "agent" => "second" })
    request(middleware, "POST", "/api/feedback/#{note_id}", body: { "status" => "fixed", "sha" => "abc1234" })
    assert_equal "fixed", read_back(middleware)["notes"].first["status"]

    request(middleware, "POST", "/api/feedback/#{note_id}", body: { "status" => "reopened", "reply" => "still grey" })
    assert_equal %w[note status], inbox("second").map { |line| line["record"] } # S4 to the route's delivered
    assert_equal %w[note], inbox("first").map { |line| line["record"] }
  end

  def test_unknown_or_invalid_ids_are_404_and_bad_agents_400
    middleware, note_id = two_agents
    before = feedback.size
    assert_equal 404, route(middleware, "fb-0000000000000000", { "agent" => "second" }).status
    assert_equal 404, route(middleware, "not-an-id", { "agent" => "second" }).status
    assert_equal 400, route(middleware, note_id, { "agent" => "Not An Agent" }).status
    assert_equal 400, route(middleware, note_id, { "agent" => "nobody-registered" }).status
    assert_equal 400, route(middleware, note_id, { "agent" => 7 }).status
    assert_equal 400, route(middleware, note_id, {}).status
    assert_equal 400, route(middleware, note_id, "[]").status
    assert_equal 400, route(middleware, note_id, "{").status
    assert_equal 413, route(middleware, note_id, { "agent" => "second", "pad" => "x" * 40_000 }).status
    assert_equal before, feedback.size
    assert_empty inbox("second")

    problems = lines(File.join(@data_dir, "traces.jsonl")).select { |span| span["name"] == "review.feedback.route" }
                                                       .map { |span| span["attributes"]["app.feedback.problem"] }
    assert_equal %w[not-found not-found invalid invalid invalid invalid invalid json too-large], problems
  end

  # W applies as for any route, all before the body is read (W5)
  def test_the_guard_applies_to_the_route
    middleware, note_id = two_agents
    body = { "agent" => "second" }
    assert_equal 421, route(middleware, note_id, body, headers: { "HTTP_HOST" => "evil.example" }).status
    assert_equal 403, route(middleware, note_id, body, headers: { "HTTP_ORIGIN" => "http://evil.example" }).status
    assert_equal 403, route(middleware, note_id, body, headers: { "HTTP_ORIGIN" => "null" }).status
    assert_equal 403, route(middleware, note_id, body, headers: { "HTTP_SEC_FETCH_SITE" => "cross-site" }).status
    assert_equal 415, route(middleware, note_id, body, headers: { "CONTENT_TYPE" => "text/plain" }).status
    assert_equal 200, route(middleware, note_id, body, headers: { "HTTP_ORIGIN" => "http://127.0.0.1:4860",
                                                                  "HTTP_SEC_FETCH_SITE" => "same-origin" }).status
    assert_equal 1, feedback.count { |line| line["record"] == "route" } # the refusals wrote nothing
    assert_equal 1, inbox("second").size

    refused = request(middleware, "POST", "/api/feedback/#{note_id}/route", body: body,
                                                                            headers: { "HTTP_HOST" => "evil.example" })
    refute refused.headers.keys.any? { |key| key.downcase.start_with?("access-control-allow") }
    assert_equal 405, request(middleware, "GET", "/api/feedback/#{note_id}/route").status
    assert_equal 405, request(middleware, "OPTIONS", "/api/feedback/#{note_id}/route").status
    assert_equal 404, request(middleware, "POST", "/api/feedback/#{note_id}/route/more", body: body).status

    off = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, data_dir: @data_dir)
    response = route(off, note_id, body, headers: { "HTTP_HOST" => "evil.example" })
    assert_equal [204, ""], [response.status, response.body]

    span = lines(File.join(@data_dir, "traces.jsonl")).reverse.find { |each| each["attributes"]["http.response.status_code"] == 200 && each["name"] == "review.feedback.route" }
    assert_equal ["/api/feedback/{id}/route", note_id, "second", "delivered"],
                 span["attributes"].values_at("url.path", "app.feedback.id", "app.feedback.route", "app.feedback.delivery")
  end

  def test_a_failed_inbox_write_is_still_routed_and_goes_to_unrouted
    middleware, note_id = two_agents
    cli("register", "gone", "--inbox", File.join(@data_dir, "missing", "inbox.jsonl"))
    response = route(middleware, note_id, { "agent" => "gone" })
    assert_equal 200, response.status
    assert_equal [], JSON.parse(response.body)["delivered"]
    assert_equal [note_id], lines(File.join(@data_dir, "inbox", "_unrouted.jsonl")).map { |line| line["id"] }
    assert_equal({ "agent" => "gone" }, read_back(middleware)["notes"].first["for"])
  end

  def test_for_is_empty_when_there_is_none
    middleware = app(enabled: true)
    file_note(middleware)
    assert_equal({}, read_back(middleware)["notes"].first["for"])
  end

  # --- P10: route ID AGENT

  def test_the_route_command
    middleware, note_id = two_agents
    cli("status", note_id, "ack")
    assert_equal 3, cli("wait", "--agent", "second", "--timeout", "0.1").first

    code, out, = cli("route", note_id, "second", env: { "BAGGAGE" => "app.driver=ops,gen_ai.agent.name=operator" })
    assert_equal 0, code
    record = JSON.parse(out)
    assert_equal ["route", { "agent" => "second" }, ["second"], "ops", "operator"],
                 record.values_at("record", "for", "delivered", "driver", "agent")
    assert_equal [note_id], inbox("second").map { |line| line["id"] }
    assert_equal [note_id], inbox("first").map { |line| line["id"] }

    # the new agent's wait wakes (S5, P5); list shows for and delivered as they are now
    code, out, = cli("wait", "--agent", "second", "--timeout", "1")
    assert_equal 0, code
    woken = JSON.parse(out).first
    assert_equal [note_id, "open", { "agent" => "second" }, ["second"]], woken.values_at("id", "status", "for", "delivered")
    assert_equal({ "route" => "second", "time" => record["time"], "agent" => "operator" }, woken["history"].last)
    assert_empty JSON.parse(cli("list", "--agent", "first", "--json")[1])
    assert_equal({ "agent" => "second" }, read_back(middleware)["notes"].first["for"])

    span = lines(File.join(@data_dir, "traces.jsonl")).find { |each| each["name"] == "review.feedback.route" }
    assert_equal ["review.feedback.route", "OK", "second", "ops"],
                 [span["name"], span.dig("status", "code"), span["attributes"]["app.feedback.route"], span["attributes"]["app.driver"]]
    refute(span["attributes"].keys.any? { |key| key.start_with?("http.") })

    assert_equal 1, cli("route", "fb-0000000000000000", "second").first
    assert_equal 1, cli("route", note_id, "nobody-registered").first
    assert_equal 2, cli("route", note_id, "Bad Name").first
    assert_equal 2, cli("route", note_id).first
    assert_equal 1, feedback.count { |line| line["record"] == "route" }
  end

  def test_archive_moves_route_records_with_their_note
    middleware, note_id = two_agents
    route(middleware, note_id, { "agent" => "second" })
    request(middleware, "POST", "/api/feedback/#{note_id}", body: { "status" => "wontfix" })
    assert_equal 0, cli("archive", "--closed-before", "2999-01-01T00:00:00Z").first
    assert_empty feedback
    assert_equal 0, read_back(middleware)["skipped"]
  end

  # --- R1: identity

  def test_claim_identity_can_be_given_or_left_out
    given = { org: "acme", repo: "shop", worktree: "new-save", branch: "agent/new-save", agent: "new-save" }
    claim = JSON.parse(request(app(enabled: true, identity: given), "GET", "/api/feedback").body)
    assert_equal given.transform_keys(&:to_s), claim["identity"]

    refute JSON.parse(request(app(enabled: true, identity: false), "GET", "/api/feedback").body).key?("identity")
    assert_raises(ArgumentError) { app(enabled: true, identity: { org: "acme" }) }
    assert_raises(ArgumentError) { app(enabled: true, identity: { org: "a", repo: "b", worktree: "c", path: "/x" }) }
    assert_raises(ArgumentError) { app(enabled: true, identity: "acme/shop") }

    outside = Dir.mktmpdir("review-notes-not-git-")
    begin
      claim = JSON.parse(request(app(enabled: true, checkout: outside), "GET", "/api/feedback").body)
      refute claim.key?("identity"), "outside git the app doesn't know which checkout it is"
    ensure
      FileUtils.rm_rf(outside)
    end
  end

  # --- A2: a worktree's server also goes by the main data dir's registrations

  def test_the_main_data_dirs_registrations_count_and_own_win
    ReviewNotes::Store.create(@main_dir)
    main_cli = ->(*argv) { ReviewNotes::CLI.start(argv + ["--data-dir", @main_dir], out: StringIO.new, err: StringIO.new, env: {}) }
    main_cli.call("register", "operator")
    main_cli.call("register", "shared", "--feature", "theirs")
    cli("register", "shared", "--feature", "mine")
    cli("register", "builder")
    middleware = app(enabled: true, main_data_dir: @main_dir)

    claim = JSON.parse(request(middleware, "GET", "/api/feedback").body)
    assert_equal [%w[builder], %w[operator], %w[shared mine]],
                 claim["agents"].map { |each| [each["agent"], *each["features"]] }

    # routing (A3) uses them; each keeps its own inbox (A4)
    to_operator = file_note(middleware, for: { "agent" => "operator" })
    assert_equal ["operator"], to_operator["delivered"]
    assert_equal [to_operator["id"]], inbox("operator", dir: @main_dir).map { |line| line["id"] }
    refute File.exist?(File.join(@data_dir, "inbox", "operator.jsonl"))
    assert_empty file_note(middleware, for: { "feature" => "theirs" })["delivered"] # own's shared won the name
    assert_equal ["shared"], file_note(middleware, for: { "feature" => "mine" })["delivered"]

    # a route to the main dir's agent, and a reopening that follows it there
    note_id = file_note(middleware, for: { "agent" => "builder" })["id"]
    assert_equal 200, route(middleware, note_id, { "agent" => "operator" }).status
    assert_equal [to_operator["id"], note_id], inbox("operator", dir: @main_dir).map { |line| line["id"] }
    request(middleware, "POST", "/api/feedback/#{note_id}", body: { "status" => "reopened" })
    assert_equal "status", inbox("operator", dir: @main_dir).last["record"]
    refute File.exist?(File.join(@main_dir, "feedback.jsonl")), "the notes stay in the worktree's own data dir"

    # without the main data dir, its agents are unknown here
    alone = app(enabled: true)
    refute(JSON.parse(request(alone, "GET", "/api/feedback").body)["agents"].any? { |each| each["agent"] == "operator" })
  end
end
