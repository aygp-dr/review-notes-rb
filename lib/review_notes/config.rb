# frozen_string_literal: true

module ReviewNotes
  # The app's own configuration. Nothing in a request reads or changes it (E1, A9).
  class Config
    attr_reader :enabled, :app_name, :data_dir, :owner, :prefix, :base, :hosts,
                :pixmap, :build_sha, :service_name, :overlay_path, :span_writer

    # enabled:      exactly true turns review notes on (E1); anything else is off
    # app_name:     names the default data dir and the spans' service
    # data_dir:     default ${XDG_STATE_HOME:-~/.local/state}/review-notes/<app_name>
    # owner:        the agent whose checkout this server serves (A9)
    # prefix:       the app's attribute prefix, <p> in spec.org
    # hosts:        exact host names allowed besides loopback (W1)
    # where:        {params: {name => pattern}, hash: pattern}, what N11 keeps
    # pixmap:       ->(trace, params) { [png_bytes, "trace" | "latest"] or nil } (R3)
    # build_sha:    the build this server is serving (N8), or nil
    # span_writer:  ->(span_hash) {}; default appends to <data_dir>/traces.jsonl (T)
    # overlay_path: where the app serves overlay/review-notes.js while enabled
    def initialize(enabled: false, app_name: "app", data_dir: nil, owner: nil, prefix: "app", base: BASE,
                   hosts: [], where: {}, pixmap: nil, build_sha: nil, span_writer: nil,
                   service_name: nil, overlay_path: "/review-notes.js")
      @enabled = enabled.equal?(true)
      @app_name = app_name.to_s
      raise ArgumentError, "app_name must match [A-Za-z0-9._-]+" unless @app_name.match?(/\A[A-Za-z0-9._-]+\z/)

      @data_dir = File.expand_path(data_dir || default_data_dir)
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

    def default_data_dir
      state = ENV.fetch("XDG_STATE_HOME", "")
      state = File.join(Dir.home, ".local", "state") if state.empty?
      File.join(state, "review-notes", @app_name)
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
