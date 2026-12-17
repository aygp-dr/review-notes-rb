# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"

module ReviewNotes
  # I6: the identity this checkout derives, as `whoami` (P7) prints it. A
  # frozen value; #to_h gives a Hash with symbol keys. branch is nil on a
  # detached HEAD.
  CheckoutIdentity = Data.define(:org, :repo, :worktree, :branch, :agent, :data_dir, :main_data_dir)

  # I6: the derived identity for the host app, so it can key its own
  # per-checkout state (a database, a log) on the same key. Needs no
  # middleware; runs git only when called, each time it is called.
  #
  #   ReviewNotes.identity            # => #<data CheckoutIdentity org="acme", repo="shop", ...>
  #   ReviewNotes.identity(Rails.root).data_dir
  #
  # dir: the checkout (default the working directory). env: where
  # XDG_STATE_HOME, REVIEW_NOTES_DATA_DIR and REVIEW_NOTES_AGENT are read; as
  # for the commands, the last two replace the data dir and the agent.
  # Raises ArgumentError when REVIEW_NOTES_AGENT isn't an agent name.
  def self.identity(dir = Dir.pwd, env: ENV)
    found = Identity.detect(dir: dir.to_s, env: env)
    agent = found.agent
    raise ArgumentError, "REVIEW_NOTES_AGENT must be #{AGENT.source}" unless AGENT.match?(agent)

    given = env["REVIEW_NOTES_DATA_DIR"].to_s
    values = { org: found.org, repo: found.repo, worktree: found.worktree, branch: found.branch, agent: agent,
               data_dir: File.expand_path(given.empty? ? found.data_dir : given), main_data_dir: found.main_data_dir }
    CheckoutIdentity.new(**values.transform_values { |value| value&.dup&.freeze })
  end

  # I1-I4: where a checkout's files are by default, derived from git, and the
  # agent name it works under. Reading it changes nothing; the data dir is
  # created (mode 700, I2) only by what writes to it.
  class Identity
    PART_LIMIT = 64
    AGENT_LIMIT = 48
    ROOT_KEY = "root"

    attr_reader :org, :repo, :worktree, :branch, :state_root, :git_id, :warning, :moved_warning

    # dir: the checkout (default the working directory); env: where XDG_STATE_HOME,
    # REVIEW_NOTES_DATA_DIR and REVIEW_NOTES_AGENT are read.
    def self.detect(dir: Dir.pwd, env: ENV)
      new(dir, env)
    end

    # I1: a part made safe. Characters outside [A-Za-z0-9._-] become -, edge dots
    # and dashes are dropped, at most 64, and an empty part, . or .. becomes _.
    def self.safe(part)
      cleaned = part.to_s.gsub(/[^A-Za-z0-9._-]/, "-").gsub(/\A[.-]+|[.-]+\z/, "")
      cleaned = cleaned[0, PART_LIMIT].sub(/[.-]+\z/, "")
      ["", ".", ".."].include?(cleaned) ? "_" : cleaned
    end

    # I3: a name made an agent name (Terms: [a-z0-9-]{1,48}).
    def self.agent_name(name)
      cleaned = name.to_s.downcase.gsub(/[^a-z0-9-]/, "-").squeeze("-").gsub(/\A-+|-+\z/, "")
      cleaned = cleaned[0, AGENT_LIMIT].sub(/-+\z/, "")
      cleaned.empty? ? "agent" : cleaned
    end

    # I4: a directory name as git makes it a linked worktree's id when it is
    # free: what a ref name can't hold becomes -, a run of dots one dot, a
    # leading dot -, and a .lock ending is dropped. An id that is neither
    # this nor the key means the worktree was moved, or the name was taken.
    def self.git_id_form(name)
      name.to_s.gsub(/[\x00-\x20\x7f~^:?*\[\\]/, "-").gsub(/\.{2,}/, ".").sub(/\A\./, "-").delete_suffix(".lock")
    end

    # I1: org and repo from a remote URL, the last two parts of its path with .git
    # dropped, or nil when it has fewer than two. https://, ssh://, scp-form
    # (user@host:org/repo) and plain paths.
    def self.from_remote(url)
      url = url.to_s.strip
      path = if url.match?(%r{\A[A-Za-z][A-Za-z0-9+.-]*://})
               url.sub(%r{\A[A-Za-z][A-Za-z0-9+.-]*://[^/]*}, "")
             elsif url.match?(%r{\A[^/:]+:})
               url.sub(/\A[^:]+:/, "")
             else
               url
             end
      parts = path.split("/").reject(&:empty?)
      return nil if parts.size < 2

      parts[-1] = parts[-1].delete_suffix(".git")
      parts.last(2)
    end

    # I1: org and repo from a path .../ghq/<host>/<org>/<repo>, or nil.
    def self.from_ghq(path)
      match = path.to_s.match(%r{/ghq/[^/]+/([^/]+)/([^/]+)(?:/|\z)})
      match && [match[1], match[2]]
    end

    def self.state_home(env)
      state = env["XDG_STATE_HOME"].to_s
      state.empty? ? File.join(Dir.home, ".local", "state") : state
    end

    def initialize(dir, env)
      @dir = File.expand_path(dir)
      @env = env
      @state_root = File.join(self.class.state_home(env), "review-notes")
      detect
    end

    def linked? = @linked
    def in_git? = @in_git

    # I2
    def data_dir = File.join(@state_root, @org, @repo, @worktree)
    def main_data_dir = File.join(@state_root, @org, @repo, ROOT_KEY)
    def repo_dir = File.join(@state_root, @org, @repo)

    # I3, with REVIEW_NOTES_AGENT in its place when it is set.
    def agent
      override = @env["REVIEW_NOTES_AGENT"].to_s
      return override unless override.empty?

      self.class.agent_name(raw_agent)
    end

    # A9: the agent the main data dir's owner.json names, when it is an agent
    # name; nil otherwise. Read from disk each time, never kept (R1's operator).
    def main_owner
      named = JSON.parse(File.read(File.join(main_data_dir, "owner.json")))["owner"]
      named.is_a?(String) && AGENT.match?(named) ? named : nil
    rescue SystemCallError, JSON::ParserError, TypeError, NoMethodError
      nil
    end

    # Every I4 warning, for whoami's standard error.
    def warnings = [@warning, @moved_warning].compact

    def to_h
      { "org" => @org, "repo" => @repo, "worktree" => @worktree, "branch" => @branch, "agent" => agent,
        "data_dir" => data_dir, "main_data_dir" => main_data_dir, "warning" => @warning }
    end

    private

    def git(*args)
      out, status = Open3.capture2e("git", "-C", @dir, *args)
      status.success? ? out.strip : nil
    rescue SystemCallError
      nil
    end

    def detect
      top = git("rev-parse", "--show-toplevel")
      @in_git = !top.nil? && !top.empty?
      unless @in_git
        @org, @repo, @worktree, @linked = "_local", self.class.safe(File.basename(@dir)), ROOT_KEY, false
        return
      end

      @top = top
      git_dir = absolute(git("rev-parse", "--git-dir"))
      common = absolute(git("rev-parse", "--git-common-dir"))
      @linked = !common.nil? && !git_dir.nil? && real(git_dir) != real(common)
      # The main checkout is the common dir's parent when that is a .git directory.
      main_top = @linked && File.basename(common) == ".git" ? File.dirname(common) : (@linked ? common : top)
      @worktree = @linked ? self.class.safe(File.basename(top)) : ROOT_KEY
      org, repo = self.class.from_remote(git("config", "--get", "remote.origin.url")) ||
                  self.class.from_ghq(main_top) || ["_local", File.basename(main_top).delete_suffix(".git")]
      @org = self.class.safe(org)
      @repo = self.class.safe(repo)
      branch = git("symbolic-ref", "--short", "-q", "HEAD")
      @branch = branch.nil? || branch.empty? ? nil : branch
      @git_id = @linked ? File.basename(git_dir) : nil
      @warning = shared_key_warning
      @moved_warning = moved_key_warning
    end

    def absolute(path)
      path && !path.empty? ? File.expand_path(path, @dir) : nil
    end

    def real(path)
      File.realpath(path)
    rescue SystemCallError
      File.expand_path(path)
    end

    # I3: agent/<task> gives <task>; the main checkout, the owner the main data
    # dir's owner.json names (A9), else root; any other linked worktree, its
    # key (I1), never its branch, which tools name their own ways.
    def raw_agent
      return @branch.delete_prefix("agent/") if @branch&.start_with?("agent/")
      return main_owner || ROOT_KEY unless @linked

      @worktree
    end

    # I4: another worktree of this repository with the same key.
    def shared_key_warning
      listing = git("worktree", "list", "--porcelain")
      return nil unless listing

      paths = listing.lines.filter_map { |line| line[/\Aworktree (.*)$/, 1] }
      main, *linked = paths
      keyed = { main => ROOT_KEY }.merge(linked.to_h { |path| [path, self.class.safe(File.basename(path))] })
      others = keyed.reject { |path, _| real(path) == real(@top) }.select { |_, key| key == @worktree }
      return nil if others.empty?

      "another worktree has the key #{@worktree}, so the same data dir: #{others.keys.join(", ")}"
    end

    # I4: git's id for this linked worktree isn't its directory name.
    def moved_key_warning
      return nil unless @git_id

      name = File.basename(@top)
      return nil if [self.class.git_id_form(name), @worktree].include?(@git_id)

      "git's id for this worktree is #{@git_id}, not its directory name #{name}: it was moved, or its name " \
        "was taken when it was added. The data dir is keyed on the directory name (#{@worktree}), so a move " \
        "starts a new, empty one and leaves the old one behind"
    end
  end
end
