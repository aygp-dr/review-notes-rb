# frozen_string_literal: true

module ReviewNotes
  # The app's own configuration. Nothing in a request reads or changes it (E1, A9).
  class Config
    attr_reader :enabled, :app_name, :owner, :prefix, :base, :hosts,
                :pixmap, :build_sha, :service_name, :overlay_path, :span_writer

    # enabled:      exactly true turns review notes on (E1); anything else is off
    # app_name:     names the spans' service ("app"); given, the data dir is review-notes/<app_name> as before
    # data_dir:     default REVIEW_NOTES_DATA_DIR, else I2's, from the checkout's git identity
    # checkout:     the directory whose git identity names the default data dir (I1); default Dir.pwd
    # env:          where XDG_STATE_HOME and REVIEW_NOTES_DATA_DIR are read; default ENV
    # owner:        the agent whose checkout this server serves (A9); the claim's identity.agent (R1)
    # identity:     the claim's identity (R1): nil derives it from the checkout's git (I1), false
    #               leaves it out, a Hash {org, repo, worktree, branch?, agent?} is sent as given
    # main_data_dir: whose registrations count too (A2); default the main data dir (I2) when the
    #               data dir is I2's own in a linked worktree, else none
    # prefix:       the app's attribute prefix, <p> in spec.org
    # hosts:        exact host names allowed besides loopback (W1)
    # where:        {params: {name => pattern}, hash: pattern}, what N11 keeps
    # pixmap:       ->(trace, params) { [png_bytes, "trace" | "latest"] or nil } (R3)
    # build_sha:    the build this server is serving (N8), or nil
    # span_writer:  ->(span_hash) {}; default appends to <data_dir>/traces.jsonl (T)
    # overlay_path: where the app serves overlay/review-notes.js while enabled
    def initialize(enabled: false, app_name: nil, data_dir: nil, owner: nil, prefix: "app", base: BASE,
                   hosts: [], where: {}, pixmap: nil, build_sha: nil, span_writer: nil,
                   service_name: nil, overlay_path: "/review-notes.js", checkout: nil, env: ENV,
                   identity: nil, main_data_dir: nil)
      @enabled = enabled.equal?(true)
      @named_app = !app_name.nil?
      @app_name = (app_name || "app").to_s
      raise ArgumentError, "app_name must match [A-Za-z0-9._-]+" unless @app_name.match?(/\A[A-Za-z0-9._-]+\z/)

      @given_data_dir = data_dir
      @checkout = checkout
      @env = env
      @owner = owner
      raise ArgumentError, "owner must be an agent name" unless owner.nil? || AGENT.match?(owner)

      @prefix = prefix
      @base = base
      @hosts = hosts.map(&:downcase)
      @pixmap = pixmap
      @build_sha = build_sha
      @span_writer = span_writer
      @service_name = service_name || @app_name
      @overlay_path = overlay_path
      @where_sources = where_list(where)
      @where_params = @where_sources.fetch("params").transform_values { |source| whole(source) }
      @where_hash = @where_sources.key?("hash") ? whole(@where_sources["hash"]) : nil
      @identity_option = identity_option(identity)
      @given_main_data_dir = main_data_dir
    end

    # Worked out when first asked, so an app that is off never runs git.
    def data_dir
      @data_dir ||= File.expand_path(@given_data_dir || default_data_dir)
    end

    # The checkout's identity (I1-I4), or nil when the data dir doesn't come from it.
    def identity
      return nil if @given_data_dir || !@env["REVIEW_NOTES_DATA_DIR"].to_s.empty? || @named_app

      checkout_identity
    end

    # I1, whatever the data dir: the checkout the server serves.
    def checkout_identity
      @checkout_identity ||= Identity.detect(dir: @checkout || Dir.pwd, env: @env)
    end

    # A2: the main data dir whose registrations count too, or nil.
    def main_data_dir
      return File.expand_path(@given_main_data_dir) if @given_main_data_dir

      found = identity
      found&.linked? ? found.main_data_dir : nil
    end

    # R1: {org, repo, worktree, branch?, agent?}, or nil when the app doesn't
    # know it (identity: false, or a checkout outside git). agent is the owner's.
    def claim_identity
      return nil if @identity_option == false
      return @identity_option if @identity_option.is_a?(Hash)

      found = checkout_identity
      return nil unless found.in_git?

      claimed = { "org" => found.org, "repo" => found.repo, "worktree" => found.worktree }
      claimed["branch"] = found.branch if found.branch
      claimed["agent"] = @owner if @owner
      claimed
    end

    # R1: the list as the page sees it.
    def where_claim = @where_sources

    # N11: keep what the list allows; count, but never store, what it doesn't.
    def keep_where(params, hash, dropped)
      kept = params.select { |name, value| @where_params[name]&.match?(value) }
      hash_kept = !hash.nil? && @where_hash&.match?(hash)
      dropped += params.size - kept.size
      dropped += 1 if hash && !hash_kept
      kept_where = { "params" => kept }
      kept_where["hash"] = hash if hash_kept
      kept_where.merge("dropped" => dropped)
    end

    private

    # data_dir: wins, then REVIEW_NOTES_DATA_DIR, then an app_name: given (the
    # 0.3 path, kept), then I2's per-checkout dir.
    def default_data_dir
      from_env = @env["REVIEW_NOTES_DATA_DIR"].to_s
      return from_env unless from_env.empty?
      return File.join(Identity.state_home(@env), "review-notes", @app_name) if @named_app

      identity.data_dir
    end

    # identity: nil, false, or a Hash of R1's keys, each a string; org, repo and
    # worktree required. Checked when the server starts.
    def identity_option(given)
      return given if given.nil? || given == false
      raise ArgumentError, "identity is nil, false or a Hash" unless given.is_a?(Hash)

      given = given.transform_keys(&:to_s).compact
      unknown = given.keys - %w[org repo worktree branch agent]
      raise ArgumentError, "identity has keys R1 doesn't: #{unknown.join(", ")}" unless unknown.empty?
      raise ArgumentError, "identity needs org, repo and worktree" unless (%w[org repo worktree] - given.keys).empty?
      raise ArgumentError, "identity's values are strings" unless given.values.all?(String)
      raise ArgumentError, "identity's agent must be an agent name" if given["agent"] && !AGENT.match?(given["agent"])

      given.slice("org", "repo", "worktree", "branch", "agent")
    end

    # N11: runner keys are never state, so a list that allows one is refused here,
    # when the server starts.
    def where_list(where)
      where = where.transform_keys(&:to_s)
      params = where.fetch("params", {}).to_h { |name, source| [name.to_s, source.to_s] }
      runner = params.keys.select { |name| NoteParser::RUNNER_KEYS.include?(name) || name.start_with?("#{@prefix}.") }
      raise ArgumentError, "where may not allow the runner keys #{runner.join(", ")}" unless runner.empty?

      list = { "params" => params }
      list["hash"] = where["hash"].to_s if where.key?("hash")
      list
    end

    # A pattern that means the same in JavaScript and Ruby: no lookaround,
    # back-references or named groups, matched against the whole value.
    def whole(source)
      raise ArgumentError, "where pattern #{source.inspect} uses more than N11 allows" if source.match?(/\(\?|\\[1-9k]/)

      Regexp.new("\\A(?:#{source})\\z")
    end
  end
end
