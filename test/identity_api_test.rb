# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

# I6: ReviewNotes.identity gives the host app what whoami (P7) prints, with no
# middleware mounted, and runs git only when it is called. Temporary repos and
# worktrees, a scratch XDG_STATE_HOME.
class IdentityApiTest < Minitest::Test
  include ReviewNotesTest

  GIT_ENV = { "GIT_CONFIG_GLOBAL" => File::NULL, "GIT_CONFIG_NOSYSTEM" => "1" }.freeze
  KEYS = %i[org repo worktree branch agent data_dir main_data_dir].freeze

  def setup
    super
    @scratch = File.realpath(Dir.mktmpdir("review-notes-identity-api-"))
    @state = File.join(@scratch, "state")
    @env = { "XDG_STATE_HOME" => @state }
    @saved_env = GIT_ENV.keys.to_h { |key| [key, ENV.fetch(key, nil)] }
    ENV.update(GIT_ENV)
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

  def make_repo
    main = File.join(@scratch, "shop")
    FileUtils.mkdir_p(main)
    git(main, "init", "-q", "-b", "main")
    git(main, "-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-q", "--allow-empty", "-m", "start")
    git(main, "remote", "add", "origin", "https://example.com/acme/shop.git")
    main
  end

  def state_dir(*parts) = File.join(@state, "review-notes", *parts)

  def whoami(dir, env: {})
    out = StringIO.new
    code = ReviewNotes::CLI.start(%w[whoami --json], out: out, err: StringIO.new, env: @env.merge(env), dir: dir)
    assert_equal 0, code
    JSON.parse(out.string)
  end

  def test_main_checkout_and_a_linked_worktree
    main = make_repo
    linked = File.join(@scratch, "wt", "checkout")
    git(main, "worktree", "add", "-q", "-b", "agent/checkout-fix", linked)

    found = ReviewNotes.identity(main, env: @env)
    assert_instance_of ReviewNotes::CheckoutIdentity, found
    assert_equal({ org: "acme", repo: "shop", worktree: "root", branch: "main", agent: "root",
                   data_dir: state_dir("acme", "shop", "root"), main_data_dir: state_dir("acme", "shop", "root") }, found.to_h)

    found = ReviewNotes.identity(linked, env: @env)
    assert_equal ["acme", "shop", "checkout", "agent/checkout-fix", "checkout-fix"],
                 [found.org, found.repo, found.worktree, found.branch, found.agent]
    assert_equal state_dir("acme", "shop", "checkout"), found.data_dir
    assert_equal state_dir("acme", "shop", "root"), found.main_data_dir

    # the same as whoami prints, key for key
    [main, linked].each do |dir|
      assert_equal whoami(dir).slice(*KEYS.map(&:to_s)), ReviewNotes.identity(dir, env: @env).to_h.transform_keys(&:to_s)
    end
    refute File.exist?(@state), "reading the identity created a directory"
  end

  def test_frozen_and_overrides_apply_as_for_the_commands
    main = make_repo
    env = @env.merge("REVIEW_NOTES_DATA_DIR" => File.join(@scratch, "elsewhere"), "REVIEW_NOTES_AGENT" => "reviewer-bot")
    found = ReviewNotes.identity(main, env: env)
    assert found.frozen?
    assert KEYS.all? { |key| found.public_send(key).nil? || found.public_send(key).frozen? }
    assert_raises(NoMethodError) { found.public_send(:org=, "x") }
    assert_raises(FrozenError) { found.org << "x" }
    assert_equal [File.join(@scratch, "elsewhere"), "reviewer-bot", state_dir("acme", "shop", "root")],
                 [found.data_dir, found.agent, found.main_data_dir]
    assert_equal whoami(main, env: env).slice(*KEYS.map(&:to_s)), found.to_h.transform_keys(&:to_s)

    assert_raises(ArgumentError) { ReviewNotes.identity(main, env: @env.merge("REVIEW_NOTES_AGENT" => "Not An Agent")) }
  end

  def test_detached_head_and_outside_git
    main = make_repo
    git(main, "checkout", "-q", "--detach")
    assert_nil ReviewNotes.identity(main, env: @env).branch

    plain = File.join(@scratch, "plain dir")
    FileUtils.mkdir_p(plain)
    found = ReviewNotes.identity(plain, env: @env)
    assert_equal ["_local", "plain-dir", "root", nil], [found.org, found.repo, found.worktree, found.branch]
    assert_equal state_dir("_local", "plain-dir", "root"), found.data_dir
  end

  # No middleware, and no git until it's called: a git on PATH that leaves a
  # mark shows whether loading the gem ran it.
  def test_runs_git_only_when_called_and_needs_no_middleware
    main = make_repo
    bin = File.join(@scratch, "bin")
    marks = File.join(@scratch, "git-ran")
    FileUtils.mkdir_p(bin)
    real_git = ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }.find { |path| File.executable?(path) }
    File.write(File.join(bin, "git"), "#!/bin/sh\necho ran >> '#{marks}'\nexec '#{real_git}' \"$@\"\n")
    File.chmod(0o755, File.join(bin, "git"))
    script = <<~RUBY
      require "review_notes"
      puts File.exist?(#{marks.inspect}) ? "git before" : "no git before"
      found = ReviewNotes.identity(#{main.inspect}, env: { "XDG_STATE_HOME" => #{@state.inspect} })
      puts [found.org, found.repo, found.worktree].join("/")
      puts ObjectSpace.each_object(ReviewNotes::Middleware).count
    RUBY
    env = GIT_ENV.merge("PATH" => [bin, ENV.fetch("PATH")].join(File::PATH_SEPARATOR))
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-e", script)
    assert status.success?, err
    assert_equal ["no git before", "acme/shop/root", "0"], out.lines.map(&:chomp)
    assert File.exist?(marks), "the identity didn't run git"
  end
end
