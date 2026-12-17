# frozen_string_literal: true

require_relative "test_helper"

# I1-I4, and P1, P5, P7, P8 where they depend on them: temporary git repos and
# worktrees, and a scratch XDG_STATE_HOME, never the real one.
class IdentityTest < Minitest::Test
  include ReviewNotesTest

  Identity = ReviewNotes::Identity
  GIT_ENV = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }.freeze

  def setup
    super
    @scratch = File.realpath(Dir.mktmpdir("review-notes-identity-"))
    @state = File.join(@scratch, "state")
    @env = { "XDG_STATE_HOME" => @state }
    @saved_env = GIT_ENV.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV.update(GIT_ENV) # the git the code runs reads no user config
  end

  def teardown
    @saved_env.each { |key, value| ENV[key] = value }
    FileUtils.rm_rf(@scratch)
    super
  end

  def git(dir, *args)
    out, status = Open3.capture2e(GIT_ENV, "git", "-C", dir, *args)
    assert status.success?, "git #{args.join(" ")}: #{out}"
    out
  end

  def make_repo(path, remote: "https://example.com/acme/shop.git")
    FileUtils.mkdir_p(path)
    git(path, "init", "-q", "-b", "main")
    git(path, "-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "start")
    git(path, "remote", "add", "origin", remote) if remote
    path
  end

  def add_worktree(main, path, branch: nil)
    branch ? git(main, "worktree", "add", "-q", "-b", branch, path) : git(main, "worktree", "add", "-q", "--detach", path)
    path
  end

  def who(dir, env: {}) = Identity.detect(dir: dir, env: @env.merge(env))

  def run_cli(dir, *argv, env: {})
    out = StringIO.new
    err = StringIO.new
    code = ReviewNotes::CLI.start(argv, out: out, err: err, env: @env.merge(env), dir: dir)
    [code, out.string, err.string]
  end

  def state_dir(*parts) = File.join(@state, "review-notes", *parts)

  # --- I1, I2

  def test_main_and_linked_worktree_keys
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "shop-wt", "new-save"), branch: "agent/new-save")

    root = who(main)
    assert_equal %w[acme shop root], [root.org, root.repo, root.worktree]
    refute root.linked?
    assert_equal state_dir("acme", "shop", "root"), root.data_dir
    assert_equal root.data_dir, root.main_data_dir

    worktree = who(linked)
    assert_equal %w[acme shop new-save], [worktree.org, worktree.repo, worktree.worktree]
    assert worktree.linked?
    assert_equal state_dir("acme", "shop", "new-save"), worktree.data_dir
    assert_equal state_dir("acme", "shop", "root"), worktree.main_data_dir
    assert_equal "agent/new-save", worktree.branch

    # the key is the directory, not the branch
    git(linked, "checkout", "-q", "-b", "renamed-branch")
    assert_equal "new-save", who(linked).worktree
    refute File.exist?(@state), "reading the identity writes nothing"
  end

  def test_remote_url_forms
    assert_equal %w[acme shop], Identity.from_remote("https://example.com/acme/shop.git")
    assert_equal %w[acme shop], Identity.from_remote("https://example.com/acme/shop")
    assert_equal %w[acme shop], Identity.from_remote("git@example.com:acme/shop.git")
    assert_equal %w[acme shop], Identity.from_remote("ssh://git@example.com:2222/acme/shop.git")
    assert_equal %w[group shop], Identity.from_remote("https://example.com/top/group/shop.git/")
    assert_equal %w[git shop], Identity.from_remote("/srv/git/shop.git")
    assert_nil Identity.from_remote("git@example.com:shop.git")
    assert_nil Identity.from_remote("")

    scp = who(make_repo(File.join(@scratch, "a", "checkout"), remote: "git@example.com:acme/shop.git"))
    assert_equal %w[acme shop], [scp.org, scp.repo]

    none = who(make_repo(File.join(@scratch, "b", "plain-dir"), remote: nil))
    assert_equal %w[_local plain-dir root], [none.org, none.repo, none.worktree]

    ghq = who(make_repo(File.join(@scratch, "ghq", "example.com", "some-org", "some-repo"), remote: nil))
    assert_equal %w[some-org some-repo], [ghq.org, ghq.repo]
    ghq_linked = who(add_worktree(File.join(@scratch, "ghq", "example.com", "some-org", "some-repo"),
                                  File.join(@scratch, "elsewhere", "task-1"), branch: "agent/task-1"))
    assert_equal %w[some-org some-repo task-1], [ghq_linked.org, ghq_linked.repo, ghq_linked.worktree]

    outside = File.join(@scratch, "not-git")
    FileUtils.mkdir_p(outside)
    loose = who(outside)
    assert_equal %w[_local not-git root], [loose.org, loose.repo, loose.worktree]
  end

  def test_hostile_names_are_made_safe
    assert_equal "_", Identity.safe("..")
    assert_equal "_", Identity.safe(".")
    assert_equal "_", Identity.safe("")
    assert_equal "_", Identity.safe("/")
    assert_equal "etc", Identity.safe("../../etc")
    assert_equal "a-b", Identity.safe("a/b")
    assert_equal "w-rk-tree", Identity.safe("wörk tree")
    assert_equal "x", Identity.safe("-.x.-")
    assert_equal "a" * 64, Identity.safe("a" * 100)
    assert_equal "a" * 63, Identity.safe("#{"a" * 63}.bbb") # no edge dot left by the cut

    climbing = who(make_repo(File.join(@scratch, "c", "shop"), remote: "https://example.com/../.."))
    assert_equal %w[_ _], [climbing.org, climbing.repo]
    assert climbing.data_dir.start_with?("#{state_dir}/")

    main = make_repo(File.join(@scratch, "d", "shop"))
    odd = who(add_worktree(main, File.join(@scratch, "d", "..wörk tree"), branch: "agent/x"))
    assert_equal "w-rk-tree", odd.worktree
    assert_equal state_dir("acme", "shop", "w-rk-tree"), odd.data_dir
    long = who(add_worktree(main, File.join(@scratch, "d", "w" * 80), branch: "agent/y"))
    assert_equal 64, long.worktree.size
  end

  # --- I3

  def test_agent_names
    assert_equal "fix-thing", Identity.agent_name("Fix_Thing")
    assert_equal "a-b", Identity.agent_name("--a//b--")
    assert_equal "agent", Identity.agent_name("---")
    assert_equal 48, Identity.agent_name("x" * 60).size
    assert_equal "x" * 47, Identity.agent_name("#{"x" * 47}-yyy")

    main = make_repo(File.join(@scratch, "shop"))
    assert_equal "root", who(main).agent
    FileUtils.mkdir_p(state_dir("acme", "shop", "root"))
    File.write(state_dir("acme", "shop", "root", "owner.json"), JSON.generate("owner" => "lead", "time" => "t"))
    assert_equal "lead", who(main).agent # the server's owner (A9)
    git(main, "checkout", "-q", "-b", "agent/On_Main")
    assert_equal "on-main", who(main).agent # agent/<task> comes first

    assert_equal "new-save", who(add_worktree(main, File.join(@scratch, "w1"), branch: "agent/new-save")).agent
    assert_equal "w2", who(add_worktree(main, File.join(@scratch, "w2"), branch: "feature/Dark.Mode")).agent # I3: the key, not the branch
    detached = who(add_worktree(main, File.join(@scratch, "Spike 3")))
    assert_nil detached.branch
    assert_equal ["Spike-3", "spike-3"], [detached.worktree, detached.agent]
    assert_equal "chosen", who(main, env: { "REVIEW_NOTES_AGENT" => "chosen" }).agent
  end

  # --- I4, P7

  def test_same_name_worktrees_warn
    main = make_repo(File.join(@scratch, "shop"))
    first = add_worktree(main, File.join(@scratch, "one", "dup"), branch: "agent/a")
    second = add_worktree(main, File.join(@scratch, "two", "dup"), branch: "agent/b")
    alone = add_worktree(main, File.join(@scratch, "three", "solo"), branch: "agent/c")
    assert_match(/another worktree has the key dup/, who(first).warning)
    assert_includes who(second).warning, File.join(@scratch, "one", "dup")
    assert_nil who(alone).warning
    assert_nil who(main).warning

    rooted = add_worktree(main, File.join(@scratch, "four", "root"), branch: "agent/d")
    assert_match(/key root/, who(rooted).warning) # a linked worktree named root shares the main data dir

    code, out, = run_cli(first, "whoami", "--json")
    assert_equal 0, code
    facts = JSON.parse(out)
    assert_equal %w[org repo worktree branch agent data_dir main_data_dir warning], facts.keys
    assert_equal ["acme", "shop", "dup", "agent/a", "a"], facts.values_at(*%w[org repo worktree branch agent])
    assert_match(/key dup/, facts["warning"])
    code, out, = run_cli(alone, "whoami")
    assert_equal 0, code
    assert_match(/^worktree\s+solo$/, out)
    assert_match(/^main_data_dir\s+#{Regexp.escape(state_dir("acme", "shop", "root"))}$/, out)
    refute_match(/warning/, out)
    refute File.exist?(@state), "whoami changes nothing"
    assert_equal 2, run_cli(alone, "whoami", env: { "REVIEW_NOTES_AGENT" => "Not Valid" }).first
  end

  # --- P1: register and unregister in both dirs

  def test_register_in_a_linked_worktree_writes_both_dirs
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    own = state_dir("acme", "shop", "new-save")
    root = state_dir("acme", "shop", "root")

    assert_equal 0, run_cli(linked, "register", "--feature", "new-save").first
    mine = JSON.parse(File.read(File.join(own, "agents", "new-save.json")))
    theirs = JSON.parse(File.read(File.join(root, "agents", "new-save.json")))
    assert_equal ["new-save", ["new-save"]], mine.values_at("agent", "features")
    refute mine.key?("inbox")
    assert_equal File.join(own, "inbox", "new-save.jsonl"), theirs["inbox"]
    assert File.directory?(File.join(own, "inbox"))
    assert_equal 0o700, File.stat(own).mode & 0o777
    assert_equal 0o700, File.stat(root).mode & 0o777

    # A3 rule 3: a note filed on the main checkout's server, the flag overridden, reaches the worktree's inbox
    server = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env)
    assert_equal root, server.config.data_dir
    filed = file_note(server, flags: { "new-save" => "on" }, flags_overridden: ["new-save"])
    assert_equal ["new-save"], filed["delivered"]
    assert_equal [filed["id"]], lines(File.join(own, "inbox", "new-save.jsonl")).map { |line| line["id"] }

    assert_equal 0, run_cli(linked, "unregister").first
    refute File.exist?(File.join(own, "agents", "new-save.json"))
    refute File.exist?(File.join(root, "agents", "new-save.json"))

    # in the main checkout there is one dir
    assert_equal 0, run_cli(main, "register", "lead").first
    assert File.exist?(File.join(root, "agents", "lead.json"))
    refute File.exist?(File.join(own, "agents", "lead.json"))
  end

  # --- P5: list, wait and status over both dirs

  def test_wait_wakes_on_a_note_in_the_main_dir
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    run_cli(linked, "register", "--feature", "new-save")
    server = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env)

    assert_equal [3, ""], run_cli(linked, "wait", "--timeout", "0.2").first(2)
    waiter = Thread.new { run_cli(linked, "wait", "--timeout", "10") }
    sleep 0.3
    note_id = file_note(server, for: { "agent" => "new-save" })["id"]
    code, out, = waiter.value
    assert_equal [0, [note_id]], [code, JSON.parse(out).map { |each| each["id"] }]
  end

  def test_status_writes_to_the_dir_holding_the_note_and_list_reads_both
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    run_cli(linked, "register")
    own = state_dir("acme", "shop", "new-save")
    root = state_dir("acme", "shop", "root")
    on_main = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env)
    on_worktree = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: linked, env: @env)
    assert_equal own, on_worktree.config.data_dir
    from_main = file_note(on_main, for: { "agent" => "new-save" })["id"]
    sleep 0.005 # times are to the millisecond; a tie keeps the worktree's own first
    from_own = file_note(on_worktree, for: { "agent" => "new-save" })["id"]

    listed = JSON.parse(run_cli(linked, "list", "--agent", "new-save", "--json")[1]).map { |each| each["id"] }
    assert_equal [from_main, from_own], listed # oldest first, across both

    assert_equal 0, run_cli(linked, "status", from_main, "ack").first
    statuses = lines(File.join(root, "feedback.jsonl")).select { |line| line["record"] == "status" }
    assert_equal [[from_main, "ack"]], statuses.map { |line| line.values_at("id", "status") }
    refute(lines(File.join(own, "feedback.jsonl")).any? { |line| line["record"] == "status" })
    assert(lines(File.join(root, "traces.jsonl")).any? { |span| span["name"] == "review.feedback.status" })

    assert_equal 0, run_cli(linked, "status", from_own, "fixed", "--sha", "abc1234").first
    assert(lines(File.join(own, "feedback.jsonl")).any? { |line| line["record"] == "status" && line["id"] == from_own })
    assert_equal 1, run_cli(linked, "status", "fb-0000000000000000", "ack").first
    assert_equal 3, run_cli(linked, "wait", "--timeout", "0.2").first
  end

  # --- P8

  def test_report_all_reads_every_worktree
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    run_cli(linked, "register")
    on_main = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env, owner: "lead")
    on_worktree = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: linked, env: @env)
    first = file_note(on_main, for: { "agent" => "new-save" })["id"]
    file_note(on_worktree, for: { "agent" => "new-save" })
    run_cli(linked, "status", first, "ack")

    code, out, = run_cli(linked, "report", "--all")
    assert_equal 0, code, out
    sections = out.lines.grep(/\A== /).map(&:chomp)
    assert_equal ["== root: #{state_dir("acme", "shop", "root")}", "== new-save: #{state_dir("acme", "shop", "new-save")}",
                  "== all 2 data dirs under #{state_dir("acme", "shop")}"], sections
    assert_includes out, "owner: lead"
    assert_match(/^notes: ack 1, open 1; automation, counted apart: none; problems: 0$/, out)
    # an inbox shared by two dirs (P1) is no problem for either dir's own report
    assert_equal 0, run_cli(main, "report").first
    assert_equal 0, run_cli(linked, "report").first

    file_note(on_worktree, for: { "agent" => "nobody" }) # unrouted, waiting on an agent
    code, out, = run_cli(main, "report", "--all")
    assert_equal 1, code
    assert_match(/problems: 1$/, out)
    assert_equal 2, run_cli(main, "report", "--all", "--data-dir", @data_dir).first
  end

  # --- R1 identity, A2 and P10 in a linked worktree

  def test_the_claim_names_the_checkout
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    detached = add_worktree(main, File.join(@scratch, "wt", "spike"))
    claim = lambda do |dir, **options|
      server = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: dir, env: @env, **options)
      JSON.parse(request(server, "GET", "/api/feedback").body)["identity"]
    end

    assert_equal({ "org" => "acme", "repo" => "shop", "worktree" => "root", "branch" => "main", "agent" => "lead" },
                 claim.call(main, owner: "lead"))
    assert_equal({ "org" => "acme", "repo" => "shop", "worktree" => "new-save", "branch" => "agent/new-save",
                   "operator" => "lead" },
                 claim.call(linked)) # no owner, no agent; main's owner is the operator
    assert_equal({ "org" => "acme", "repo" => "shop", "worktree" => "spike", "operator" => "lead" }, claim.call(detached))
    # the checkout is the checkout, wherever its data dir is
    assert_equal "new-save", claim.call(linked, data_dir: @data_dir)["worktree"]
    assert_nil claim.call(linked, identity: false)
  end

  # R1's operator: the main data dir's owner (A9, P10), on a worktree's server only.
  def test_the_claim_names_the_operator_in_a_linked_worktree
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    root_owner = File.join(state_dir("acme", "shop", "root"), "owner.json")
    server = ->(dir, **options) { ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: dir, env: @env, **options) }
    identity = ->(app) { JSON.parse(request(app, "GET", "/api/feedback").body)["identity"] }

    on_worktree = server.call(linked, owner: "new-save")
    assert_nil identity.call(on_worktree)["operator"], "main has no owner yet"

    on_main = server.call(main, owner: "lead")
    assert_equal "lead", identity.call(on_worktree)["operator"], "read per claim, not at start"
    refute identity.call(on_main).key?("operator"), "the main checkout's own claim has none"

    File.write(root_owner, JSON.generate({ "owner" => "Not An Agent!", "time" => "x" }))
    refute identity.call(on_worktree).key?("operator"), "an owner that isn't an agent name"
    File.write(root_owner, JSON.generate({ "owner" => "coordinator", "time" => "x" }))
    assert_equal "coordinator", identity.call(on_worktree)["operator"], "a new owner shows without a restart"

    given = { "org" => "a", "repo" => "b", "worktree" => "c" }
    assert_equal given, identity.call(server.call(linked, identity: given)), "a Hash is sent as given"
    assert_nil identity.call(server.call(linked, identity: false))
    outside = File.join(@scratch, "plain")
    FileUtils.mkdir_p(outside)
    assert_nil identity.call(server.call(outside))
  end

  def test_a_worktree_server_reads_the_main_registrations_and_route_writes_where_the_note_is
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    own = state_dir("acme", "shop", "new-save")
    root = state_dir("acme", "shop", "root")
    on_main = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env, owner: "lead")
    run_cli(linked, "register", "--feature", "new-save")
    on_worktree = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: linked, env: @env)
    assert_equal root, on_worktree.config.main_data_dir
    assert_nil on_main.config.main_data_dir

    agents = JSON.parse(request(on_worktree, "GET", "/api/feedback").body)["agents"].map { |each| each["agent"] }
    assert_equal %w[lead new-save], agents # lead is the main data dir's (A9 registered it there)
    assert_equal ["lead"], file_note(on_worktree, for: { "agent" => "lead" })["delivered"]
    assert_equal 1, lines(File.join(root, "inbox", "lead.jsonl")).size

    # the operator routes a note filed on main to the worktree's agent; P10 writes to main's data dir
    filed = file_note(on_main)["id"]
    assert_equal ["lead"], lines(File.join(root, "feedback.jsonl")).find { |line| line["id"] == filed }["delivered"]
    code, out, err = run_cli(main, "route", filed, "new-save")
    assert_equal 0, code, err
    assert_equal ["new-save"], JSON.parse(out)["delivered"]
    assert_equal [filed], lines(File.join(own, "inbox", "new-save.jsonl")).map { |line| line["id"] }
    assert_equal "route", lines(File.join(root, "feedback.jsonl")).last["record"]

    # from the worktree: a note held in main's dir is routed there, by main's registrations
    code, = run_cli(linked, "route", filed, "lead")
    assert_equal 0, code
    assert_equal 2, lines(File.join(root, "feedback.jsonl")).count { |line| line["record"] == "route" }
    refute(lines(File.join(own, "feedback.jsonl")).any? { |line| line["record"] == "route" })
    # and one held in its own dir goes by both dirs' registrations
    held = file_note(on_worktree, for: { "agent" => "new-save" })["id"]
    assert_equal 0, run_cli(linked, "route", held, "lead").first
    assert_equal [held], lines(File.join(own, "feedback.jsonl")).select { |line| line["record"] == "route" }.map { |line| line["id"] }
    assert_equal held, lines(File.join(root, "inbox", "lead.jsonl")).last["id"]
  end

  # --- A9: each checkout its own data dir, with an app that names itself

  # An app that names its spans (app_name:) and has a server per checkout, each
  # with an owner. A9: two servers with notes on never share a data dir, so
  # each claim's agents are its own dir's and the main dir's (A2), and removing
  # a registration file ends it.
  def test_named_app_servers_in_each_checkout_keep_their_own_data_dirs
    main = make_repo(File.join(@scratch, "shop"))
    home = add_worktree(main, File.join(@scratch, "wt", "home-page"), branch: "agent/home-page")
    login = add_worktree(main, File.join(@scratch, "wt", "login"), branch: "agent/login")
    server = lambda do |dir, owner|
      ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, app_name: "shop", checkout: dir,
                                                                    env: @env, owner: owner)
    end
    agents = ->(on) { JSON.parse(request(on, "GET", "/api/feedback").body)["agents"].map { |each| each["agent"] } }
    on_main = server.call(main, "lead")
    on_home = server.call(home, "home-page")
    on_login = server.call(login, "login")

    assert_equal [state_dir("acme", "shop", "root"), state_dir("acme", "shop", "home-page"), state_dir("acme", "shop", "login")],
                 [on_main, on_home, on_login].map { |each| each.store.root }
    assert_equal "shop", on_home.config.service_name
    assert_equal ["lead"], agents.call(on_main)
    assert_equal %w[home-page lead], agents.call(on_home)
    assert_equal %w[lead login], agents.call(on_login)
    assert_equal({ "owner" => "home-page" }, JSON.parse(File.read(File.join(state_dir("acme", "shop", "home-page"), "owner.json"))).slice("owner"))

    File.delete(File.join(state_dir("acme", "shop", "root"), "agents", "lead.json"))
    assert_equal ["home-page"], agents.call(on_home) # A2: removing the file ends the registration
    assert_empty agents.call(on_main)
  end

  # V1 on a worktree's server reads that worktree's data dir, where `list`
  # finds its notes, including a note copied in from an older dir.
  def test_named_app_worktree_server_reads_the_notes_list_sees
    main = make_repo(File.join(@scratch, "shop"))
    home = add_worktree(main, File.join(@scratch, "wt", "home-page"), branch: "agent/home-page")
    own = state_dir("acme", "shop", "home-page")
    copied = { "record" => "note", "id" => "fb-0123456789abcdef", "time" => "2026-12-01T10:00:00.000Z",
               "trace_id" => "0123456789abcdef0123456789abcdef", "status" => "open", "untrusted" => true,
               "kind" => "bug", "target" => "dom", "path" => "/pets/1", "text" => "the photo is cut off",
               "strokes" => [], "for" => { "feature" => "home-v2" }, "delivered" => ["home-page"],
               "build" => { "sha" => nil }, "selector" => "html > body", "flags_source" => "page",
               "driver" => "human", "ran" => { "server" => "unknown", "page" => "unknown" } }
    FileUtils.mkdir_p(own)
    File.write(File.join(own, "feedback.jsonl"), ReviewNotes.json_line(copied))

    on_home = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, app_name: "shop", checkout: home,
                                                                           env: @env, owner: "home-page")
    listed = JSON.parse(run_cli(home, "list", "--agent", "home-page", "--json")[1]).map { |each| each["id"] }
    assert_equal [copied["id"]], listed
    read = JSON.parse(request(on_home, "GET", "/api/feedback?path=/pets/1").body)
    assert_equal [1, [copied["id"]]], [read["total"], read["notes"].map { |each| each["id"] }]
    assert_equal({ "feature" => "home-v2" }, read["notes"].first["for"])
  end

  # --- overrides: the app's own options and the environment (I)

  def test_overrides
    main = make_repo(File.join(@scratch, "shop"))
    base = ->(**options) { ReviewNotes::Config.new(checkout: main, env: @env, **options) }
    assert_equal state_dir("acme", "shop", "root"), base.call.data_dir
    named = base.call(app_name: "shop-app")
    assert_equal state_dir("acme", "shop", "root"), named.data_dir # a service name, never a data dir (A9)
    refute_nil named.identity
    assert_equal state_dir("shop-app"), base.call(data_dir: state_dir("shop-app"), app_name: "shop-app").data_dir # 0.3's, given
    assert_equal "app", base.call.app_name
    assert_equal @data_dir, base.call(data_dir: @data_dir, app_name: "x").data_dir
    from_env = ReviewNotes::Config.new(checkout: main, env: @env.merge("REVIEW_NOTES_DATA_DIR" => @data_dir))
    assert_equal @data_dir, from_env.data_dir
    assert_nil from_env.identity

    code, out, = run_cli(main, "register", "--feature", "f", env: { "REVIEW_NOTES_DATA_DIR" => @data_dir, "REVIEW_NOTES_AGENT" => "picked" })
    assert_equal 0, code, out
    assert File.exist?(File.join(@data_dir, "agents", "picked.json"))
    refute File.exist?(@state)
  end

  # --- 0.4.0-draft.5: I's order, I3's linked-worktree agent, I4's move, I7

  # I3: a linked worktree not on agent/<task> is its directory name, whatever
  # tool named its branch; agent/<task> and the main checkout as before.
  def test_a_linked_worktree_is_its_directory_not_its_branch
    main = make_repo(File.join(@scratch, "shop"))
    assert_equal "foo", who(add_worktree(main, File.join(@scratch, "wt", "foo"), branch: "worktree-foo")).agent
    assert_equal "bar", who(add_worktree(main, File.join(@scratch, "wt", "bar"), branch: "codex/bar")).agent
    assert_equal "Baz", who(add_worktree(main, File.join(@scratch, "wt", "Baz"), branch: "codex/other")).worktree
    assert_equal "baz", who(File.join(@scratch, "wt", "Baz")).agent
    assert_equal "task", who(add_worktree(main, File.join(@scratch, "wt", "elsewhere"), branch: "agent/task")).agent
    assert_equal "loose", who(add_worktree(main, File.join(@scratch, "wt", "loose"))).agent # detached, unchanged
    assert_equal "root", who(main).agent
    git(main, "checkout", "-q", "-b", "feature/x")
    assert_equal "root", who(main).agent # the main checkout's branch never names it
    code, out, = run_cli(File.join(@scratch, "wt", "bar"), "whoami", "--json")
    assert_equal 0, code
    assert_equal ["bar", "codex/bar"], JSON.parse(out).values_at("agent", "branch")
  end

  # I4: a moved worktree, and one whose name was taken when it was added,
  # warn on standard error; whoami still exits 0 and its output is as before.
  def test_whoami_warns_when_git_id_is_not_the_directory_name
    main = make_repo(File.join(@scratch, "shop"))
    before = add_worktree(main, File.join(@scratch, "wt", "before"), branch: "agent/move-me")
    code, out, err = run_cli(before, "whoami", "--json")
    assert_equal [0, ""], [code, err]
    assert_nil who(before).moved_warning
    keys = JSON.parse(out).keys

    after = File.join(@scratch, "wt", "after")
    git(main, "worktree", "move", before, after)
    found = who(after)
    assert_equal ["before", "after"], [found.git_id, found.worktree]
    code, out, err = run_cli(after, "whoami", "--json")
    assert_equal 0, code
    facts = JSON.parse(out)
    assert_equal keys, facts.keys
    assert_nil facts["warning"]
    assert_equal state_dir("acme", "shop", "after"), facts["data_dir"]
    assert_match(/git's id for this worktree is before, not its directory name after: it was moved/, err)
    assert_match(/keyed on the directory name/, err)
    code, out, err = run_cli(after, "whoami")
    assert_equal 0, code
    refute_match(/moved/, out)
    assert_match(/^warning: git's id/, err)

    first = add_worktree(main, File.join(@scratch, "a", "feat"), branch: "agent/a")
    second = add_worktree(main, File.join(@scratch, "b", "feat"), branch: "agent/b")
    code, _, err = run_cli(first, "whoami", "--json")
    assert_equal 0, code
    assert_match(/another worktree has the key feat/, err)
    refute_match(/git's id/, err)
    code, out, err = run_cli(second, "whoami", "--json")
    assert_equal 0, code
    assert_equal "feat1", who(second).git_id
    assert_match(/another worktree has the key feat/, err)
    assert_match(/git's id for this worktree is feat1, not its directory name feat: .*its name was taken/, err)
    assert_match(/key feat/, JSON.parse(out)["warning"]) # the duplicate warning, as before

    # a name git changes on its own way to an id is not a move
    ["Spike 3", "x..y", ".hidden"].each do |name|
      dir = add_worktree(main, File.join(@scratch, "odd", name))
      assert_nil who(dir).moved_warning, "#{name} => #{who(dir).git_id}"
    end
    assert_nil who(main).moved_warning
  end

  # I: app configuration, then REVIEW_NOTES_*, then git; the owner from the
  # app's configuration only.
  def test_app_config_then_environment_then_git
    main = make_repo(File.join(@scratch, "shop"))
    env = @env.merge("REVIEW_NOTES_DATA_DIR" => File.join(@scratch, "from-env"), "REVIEW_NOTES_AGENT" => "env-agent")
    config = ->(**options) { ReviewNotes::Config.new(checkout: main, **options) }
    assert_equal @data_dir, config.call(env: env, data_dir: @data_dir).data_dir
    assert_equal File.join(@scratch, "from-env"), config.call(env: env).data_dir
    assert_equal state_dir("acme", "shop", "root"), config.call(env: @env).data_dir
    refute config.call(env: env).claim_identity.key?("agent"), "REVIEW_NOTES_AGENT is no owner"
    assert_equal "lead", config.call(env: env, owner: "lead").claim_identity["agent"]
    assert_nil ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: env).config.owner

    assert_equal 0, run_cli(main, "register", "--app", "shop-app", env: env).first # --app, then the environment
    assert File.exist?(state_dir("shop-app", "agents", "env-agent.json"))
    refute File.exist?(File.join(@scratch, "from-env", "agents", "env-agent.json"))
    assert_equal 0, run_cli(main, "register", "told", "--data-dir", @data_dir, env: env).first
    assert File.exist?(File.join(@data_dir, "agents", "told.json"))
  end

  # I: the review-notes git config section is reserved and unread in 0.4.
  def test_review_notes_git_config_is_unread
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "plain"), branch: "codex/plain")
    snapshot = lambda do
      [main, linked].map do |dir|
        [who(dir).to_h, run_cli(dir, "whoami", "--json")[1],
         ReviewNotes::Config.new(checkout: dir, env: @env).then { |config| [config.data_dir, config.claim_identity, config.owner] }]
      end
    end
    clean = snapshot.call
    git(main, "config", "review-notes.agent", "x")
    git(main, "config", "review-notes.owner", "x")
    git(main, "config", "review-notes.dataDir", File.join(@scratch, "from-git"))
    git(main, "config", "extensions.worktreeConfig", "true")
    git(linked, "config", "--worktree", "review-notes.agent", "y")
    git(linked, "config", "--worktree", "review-notes.dataDir", File.join(@scratch, "from-git-worktree"))
    assert_equal "x", git(linked, "config", "--get", "review-notes.owner").strip
    assert_equal "y", git(linked, "config", "--get", "review-notes.agent").strip
    assert_equal clean, snapshot.call
    assert_equal %w[root plain], [main, linked].map { |dir| who(dir).agent }
    refute File.exist?(File.join(@scratch, "from-git"))
  end

  # I7: the identity on spans, by OpenTelemetry's names where it has them.
  def test_spans_carry_the_identity
    main = make_repo(File.join(@scratch, "shop"))
    linked = add_worktree(main, File.join(@scratch, "wt", "new-save"), branch: "agent/new-save")
    server = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: linked, env: @env,
                                                                         owner: "new-save", prefix: "shop")
    id = file_note(server, headers: { "HTTP_BAGGAGE" => "gen_ai.agent.name=runner-bot,shop.driver=playwright" })["id"]
    span = lines(state_dir("acme", "shop", "new-save", "traces.jsonl")).last
    assert_equal({ "vcs.owner.name" => "acme", "vcs.repository.name" => "shop", "vcs.ref.head.name" => "agent/new-save",
                   "vcs.ref.head.type" => "branch", "shop.worktree" => "new-save", "shop.agent" => "new-save" },
                 span["attributes"].slice(*%w[vcs.owner.name vcs.repository.name vcs.ref.head.name vcs.ref.head.type
                                              shop.worktree shop.agent]))
    assert_equal "runner-bot", span["attributes"]["gen_ai.agent.name"] # still the runner's, never the identity's
    assert_equal "new-save", span["attributes"]["shop.agent"]

    request(server, "POST", "/api/feedback", body: "{", headers: { "CONTENT_TYPE" => "application/json" })
    refused = lines(state_dir("acme", "shop", "new-save", "traces.jsonl")).last
    assert_equal "json", refused["attributes"]["shop.feedback.problem"]
    assert_equal "acme", refused["attributes"]["vcs.owner.name"]

    detached = add_worktree(main, File.join(@scratch, "wt", "loose"))
    loose = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: detached, env: @env)
    file_note(loose)
    attributes = lines(state_dir("acme", "shop", "loose", "traces.jsonl")).last["attributes"]
    assert_equal "loose", attributes["app.worktree"]
    refute attributes.key?("vcs.ref.head.name"), "no branch when detached"
    refute attributes.key?("vcs.ref.head.type")
    refute attributes.key?("app.agent"), "no owner, no agent"
    refute attributes.key?("gen_ai.agent.name")

    anonymous = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true, checkout: main, env: @env,
                                                                            identity: false, data_dir: @data_dir)
    file_note(anonymous)
    refute(lines(File.join(@data_dir, "traces.jsonl")).last["attributes"].keys.any? { |key| key.start_with?("vcs.") })

    assert_equal 0, run_cli(linked, "status", id, "ack", "--prefix", "shop").first # a command's span: whoami's identity
    status_span = lines(state_dir("acme", "shop", "new-save", "traces.jsonl")).last
    assert_equal "review.feedback.status", status_span["name"]
    assert_equal %w[acme shop new-save new-save agent/new-save],
                 status_span["attributes"].values_at(*%w[vcs.owner.name vcs.repository.name shop.worktree shop.agent
                                                         vcs.ref.head.name])
  end
end
