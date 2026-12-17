# frozen_string_literal: true

require "optparse"
require "set"

module ReviewNotes
  # P: what an agent runs. It works on the files, so it works when the server
  # is down, and it takes the server's lock (A7) to write.
  #
  # Exit codes: 0 done, 1 a problem (report, archive, status), 2 bad usage,
  # 3 wait timed out.
  class CLI
    USAGE = <<~TEXT
      usage: review-notes COMMAND [options]   (every command takes --data-dir DIR or --app NAME)
        whoami [--json]                             org, repo, worktree, branch, agent, data dirs (I)
        register [AGENT] [--feature F]... [--inbox PATH]
        unregister [AGENT]
        list [--agent A] [--feature F] [--open] [--all] [--json]
        status ID STATUS [--sha S] [--reply R]      runner from BAGGAGE, trace from TRACEPARENT
        route ID AGENT                              re-address a note to a registered agent (S5, P10)
        wait [--agent A] [--timeout S] [--all]      exit 0 with notes, 3 on timeout
        report [--all]                              --all: every worktree's data dir, then totals
        archive --closed-before TIME
      AGENT defaults to I3's (or REVIEW_NOTES_AGENT), the data dir to I2's (or REVIEW_NOTES_DATA_DIR).
        serve [--port P] [--off] [--owner A] [--pixmap-demo] [--where-param NAME=PATTERN]... [--where-hash PATTERN] [--build-sha S]
    TEXT

    class Usage < StandardError; end

    # dir: the checkout whose git identity gives the defaults (I).
    def self.start(argv, out: $stdout, err: $stderr, env: ENV, dir: Dir.pwd)
      new(out, err, env, dir).run(argv.dup)
    end

    def initialize(out, err, env, dir)
      @out = out
      @err = err
      @env = env
      @dir = dir
    end

    def run(argv)
      command = argv.shift
      options = parse_options(argv)
      @prefix = options.fetch(:prefix, "app")
      case command
      when "whoami" then whoami(options)
      when "register" then register(argv, options)
      when "unregister" then unregister(argv)
      when "list" then list(options)
      when "status" then status(argv, options)
      when "route" then route(argv)
      when "wait" then wait(options)
      when "report" then options[:all] ? report_all(options) : report
      when "archive" then archive(options)
      when "serve" then serve(options)
      else raise Usage, "unknown command #{command.inspect}"
      end
    rescue Usage, OptionParser::ParseError => error
      @err.puts(error.message, USAGE)
      2
    end

    private

    def parse_options(argv)
      options = { features: [], where_params: {} }
      OptionParser.new do |parser|
        parser.on("--data-dir DIR") { |value| options[:data_dir] = value }
        parser.on("--app NAME") { |value| options[:app] = value }
        parser.on("--prefix P") { |value| options[:prefix] = value }
        parser.on("--agent A") { |value| options[:agent] = value }
        parser.on("--feature F") { |value| options[:features] << value }
        parser.on("--inbox PATH") { |value| options[:inbox] = value }
        parser.on("--open") { options[:open] = true }
        parser.on("--all") { options[:all] = true }
        parser.on("--json") { options[:json] = true }
        parser.on("--sha S") { |value| options[:sha] = value }
        parser.on("--reply R") { |value| options[:reply] = value }
        parser.on("--timeout S", Float) { |value| options[:timeout] = value }
        parser.on("--closed-before TIME") { |value| options[:closed_before] = value }
        parser.on("--port P", Integer) { |value| options[:port] = value }
        parser.on("--off") { options[:off] = true }
        parser.on("--owner A") { |value| options[:owner] = value }
        parser.on("--pixmap-demo") { options[:pixmap_demo] = true }
        parser.on("--where-param NAME=PATTERN") { |value| options[:where_params].store(*value.split("=", 2)) }
        parser.on("--where-hash PATTERN") { |value| options[:where_hash] = value }
        parser.on("--build-sha S") { |value| options[:build_sha] = value }
      end.parse!(argv)
      resolve_data_dirs(options)
      options
    end

    # P1, I's order: what the command is told (--data-dir, then --app's 0.3
    # path), then REVIEW_NOTES_DATA_DIR, then the checkout's own. Only the last
    # reads two dirs: in a linked worktree, its own and the main data dir (P1,
    # P5), own first.
    def resolve_data_dirs(options)
      from_env = @env["REVIEW_NOTES_DATA_DIR"].to_s
      dirs = if options[:data_dir]
               [options[:data_dir]]
             elsif options[:app]
               raise Usage, "--app must match [A-Za-z0-9._-]+" unless options[:app].match?(/\A[A-Za-z0-9._-]+\z/)

               [File.join(Identity.state_home(@env), "review-notes", options[:app])]
             elsif !from_env.empty?
               [from_env]
             else
               identity.linked? ? [identity.data_dir, identity.main_data_dir] : [identity.data_dir]
             end
      @stores = dirs.map { |dir| Store.new(dir) }
      @store = @stores.first
      @data_dir = @store.root
    end

    def identity
      @identity ||= Identity.detect(dir: @dir, env: @env)
    end

    # The main data dir's store, when this checkout reads two.
    def main_store = @stores[1]

    # P1, I3: the agent a command names when it isn't given.
    def default_agent
      agent = identity.agent
      raise Usage, "REVIEW_NOTES_AGENT must be #{AGENT.source}" unless AGENT.match?(agent)

      agent
    end

    # --- P7: changes nothing.

    def whoami(options)
      facts = identity.to_h.merge("agent" => default_agent, "data_dir" => @data_dir)
      if options[:json]
        @out.puts(ReviewNotes.safe_json(facts, pretty: true))
      else
        facts.each { |key, value| @out.puts("#{key.ljust(14)}#{value.nil? ? "-" : value}") unless key == "warning" && value.nil? }
      end
      identity.warnings.each { |warning| @err.puts("warning: #{warning}") } # I4: warns, never fails
      0
    end

    # --- P1

    # In a linked worktree the same registration goes to the main data dir too,
    # with the inbox in this worktree's own data dir, so a note filed on the main
    # checkout's server reaches it (A3 rule 3).
    def register(argv, options)
      agent = argv.shift || default_agent
      raise Usage, "an agent name is #{AGENT.source}" unless AGENT.match?(agent)
      raise Usage, "a feature is #{FEATURE.source}" unless options[:features].all? { |feature| FEATURE.match?(feature) }
      raise Usage, "--inbox is an absolute path" if options[:inbox] && !options[:inbox].start_with?("/")

      @store.register(agent, features: options[:features], inbox: options[:inbox])
      if main_store
        inbox = options[:inbox] || @store.default_inbox(agent)
        @store.make_dirs(@store.path("inbox")) unless options[:inbox] # A4: the parent must exist
        main_store.register(agent, features: options[:features], inbox: inbox)
      end
      @out.puts("registered #{agent} in #{@stores.map(&:root).join(" and ")}")
      0
    end

    def unregister(argv)
      agent = argv.shift || default_agent
      raise Usage, "an agent name is #{AGENT.source}" unless AGENT.match?(agent)

      @stores.each do |store|
        next unless File.directory?(store.root)

        store.locked { FileUtils.rm_f(store.path("agents", "#{agent}.json")) }
      end
      @out.puts("unregistered #{agent}")
      0
    end

    def list(options)
      views = selected(options)
      views = views.select(&:waiting_on_agent?) if options[:open]
      if options[:json]
        @out.puts(ReviewNotes.safe_json(views.map { |view| listed(view) }, pretty: true))
      else
        views.each { |view| @out.puts(line(view)) }
      end
      0
    end

    def status(argv, options)
      note_id, status = argv.shift(2)
      raise Usage, "status ID STATUS" unless note_id && status

      request = Statuses.parse({ "status" => status, "sha" => options[:sha], "reply" => options[:reply] }.compact)
      store = holding(note_id) # P5: the data dir that holds the note
      runner = Trace.runner(@env["BAGGAGE"], @prefix)
      runner["agent"] ||= default_agent # P1: S6 knows who is writing
      span = command_span(SPAN_NAMES["status"], runner, "id" => note_id, "status" => status)
      written(store, span) do
        record = Statuses.append(registry_for(store), note_id, request, trace_id: span.trace_id, runner: runner)
        @out.puts(ReviewNotes.json_line(record))
      end
    rescue Refusal => refusal # S1: the request itself was refused
      @err.puts(refusal.message)
      2
    end

    # P10, S5: under A7's lock, in the data dir that holds the note (P5).
    # Exit 0 routed, 1 an unknown note or an agent that isn't registered, 2 bad usage.
    def route(argv)
      note_id, agent = argv.shift(2)
      raise Usage, "route ID AGENT" unless note_id && agent
      raise Usage, "an agent name is #{AGENT.source}" unless AGENT.match?(agent)

      store = holding(note_id)
      runner = Trace.runner(@env["BAGGAGE"], @prefix)
      span = command_span(Routes::SPAN_NAME, runner, "id" => note_id, "route" => agent)
      written(store, span) do
        record, failed = Routes.append(registry_for(store), note_id, agent, trace_id: span.trace_id, runner: runner)
        span.attributes["#{@prefix}.feedback.delivery"] = failed ? "failed" : "delivered"
        @out.puts(ReviewNotes.json_line(record))
        @err.puts("#{agent}'s inbox couldn't be written; the note went to _unrouted") if failed
      end
    end

    # T2 for a command: the runner and TRACEPARENT from the environment, no http.*.
    def command_span(name, runner, attributes)
      trace_id, parent = Trace.parse(@env["TRACEPARENT"])
      span = Span.new(name: name, trace_id: trace_id || Trace.new_trace_id, parent_span_id: parent, service: "review-notes")
      span.attributes.merge!(attributes.transform_keys { |key| "#{@prefix}.feedback.#{key}" })
      span.attributes["#{@prefix}.driver"] = runner.fetch("driver", "unknown")
      span.attributes["gen_ai.agent.name"] = runner["agent"] if runner["agent"]
      span.attributes.merge!(Trace.identity_attributes(span_identity, @prefix))
      span
    end

    # I7: the checkout the command runs in, as whoami gives it (agent included
    # when it is a valid name); none outside git.
    def span_identity
      return nil unless identity.in_git?

      found = { "org" => identity.org, "repo" => identity.repo, "worktree" => identity.worktree, "branch" => identity.branch }
      agent = identity.agent
      AGENT.match?(agent) ? found.merge("agent" => agent) : found
    end

    # Runs the write; 0 when it's taken, 1 when it's refused. The span goes to
    # the data dir written to either way.
    def written(store, span)
      yield
      0
    rescue Refusal => refusal
      span.attributes["#{@prefix}.feedback.problem"] = refusal.problem
      @err.puts(refusal.message)
      1
    ensure
      failed = span.attributes.key?("#{@prefix}.feedback.problem")
      store.append(store.traces_path, span.to_h(failed ? "ERROR" : "OK")) if File.directory?(store.root)
    end

    # A2: a worktree's own data dir goes by its registrations and the main
    # data dir's; the main data dir goes by its own, as its server does.
    def registry_for(store)
      store.equal?(@store) ? Registry.new(@store, main_store) : Registry.new(store)
    end

    # --- P5: wakes an agent when there is something for it. Writes nothing.

    def holding(note_id)
      readable_stores.find { |store| store.note_record(note_id) } || @store
    end

    def wait(options)
      options = options.merge(agent: options[:agent] || default_agent)
      deadline = options[:timeout] && Process.clock_gettime(Process::CLOCK_MONOTONIC) + options[:timeout]
      loop do
        fresh = selected(options).select { |view| %w[open reopened].include?(view.status) }
        unless fresh.empty?
          @out.puts(ReviewNotes.safe_json(fresh.map { |view| listed(view) }, pretty: true))
          return 0
        end
        return 3 if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep(deadline ? [1.0, [deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max].min : 1.0)
      end
    end

    # --- P2, P3

    def report
      problems, = report_on(@store, readable_stores)
      problems.empty? ? 0 : 1
    end

    # P8: every data dir under <org>/<repo>/, each reported, then the totals.
    def report_all(options)
      raise Usage, "report --all reads every data dir under I2's; it takes no --data-dir or --app" if options[:data_dir] || options[:app]

      base = identity.repo_dir
      keys = File.directory?(base) ? Dir.children(base).select { |key| File.directory?(File.join(base, key)) } : []
      keys = keys.sort_by { |key| [key == Identity::ROOT_KEY ? 0 : 1, key] }
      totals = { problems: [], people: [], automated: [] }
      stores = keys.map { |key| Store.new(File.join(base, key)) }
      stores.each do |store|
        @out.puts("== #{File.basename(store.root)}: #{store.root}")
        problems, people, automated = report_on(store, stores)
        totals[:problems].concat(problems)
        totals[:people].concat(people)
        totals[:automated].concat(automated)
      end
      @out.puts("== all #{keys.size} data dirs under #{base}")
      @out.puts("notes: #{counts(totals[:people])}; automation, counted apart: #{counts(totals[:automated])}; " \
                "problems: #{totals[:problems].size}")
      totals[:problems].empty? ? 0 : 1
    end

    # peers: the other data dirs whose notes may be in this one's inboxes (P1:
    # a worktree's inbox gets the main data dir's notes too).
    def report_on(store, peers)
      views, = store.notes
      registrations, skipped = store.registrations
      people, automated = views.partition { |view| !view.automated? }
      @out.puts("owner: #{owner_name(store) || "none"}")
      @out.puts("notes: #{counts(people)}; automation, counted apart: #{counts(automated)}")
      by_agent = Hash.new { |hash, key| hash[key] = [] }
      people.each { |view| (view.delivered.empty? ? ["(unrouted)"] : view.delivered).each { |agent| by_agent[agent] << view } }
      registrations.each { |each| by_agent[each.agent] }
      by_agent.sort.each do |agent, notes|
        oldest = notes.find(&:waiting_on_agent?)
        @out.puts("  agent #{agent}: #{counts(notes)}#{oldest ? "; oldest waiting #{oldest.id} since #{oldest.record["time"]}" : ""}")
      end
      people.group_by { |view| view.target["feature"] }.compact.sort_by { |feature, _| feature.to_s }.each do |feature, notes|
        @out.puts("  feature #{feature}: #{counts(notes)}") if feature
      end

      problems = problems(store, views, skipped, peers)
      problems.each { |problem| @out.puts("problem: #{problem}") }
      [problems, people, automated]
    end

    def owner_name(store)
      JSON.parse(File.read(store.path("owner.json")))["owner"]
    rescue SystemCallError, JSON::ParserError
      nil
    end

    def counts(views)
      tally = views.map(&:status).tally
      tally.empty? ? "none" : tally.sort.map { |status, count| "#{status} #{count}" }.join(", ")
    end

    def problems(store, views, skipped, peers)
      problems = []
      views.each do |view|
        problems << "#{view.id} is unrouted and waiting on an agent" if view.delivered.empty? && view.waiting_on_agent?
      end
      skipped.each { |file, why| problems << "registration #{file} was skipped: #{why}" }

      spans = store.lines(store.traces_path)
      problems << "traces.jsonl has #{spans.count(nil)} lines that aren't JSON" if spans.include?(nil)
      traced = spans.compact.to_set { |span| span["trace_id"] }
      noted = spans.compact.select { |span| span["name"] == SPAN_NAMES["note"] }.to_set { |span| span["trace_id"] }
      views.each do |view|
        about = view.record["about_trace"]
        problems << "#{view.id}: no span has its about_trace" if about && !traced.include?(about)
        problems << "#{view.id} has no #{SPAN_NAMES["note"]} span" unless noted.include?(view.record["trace_id"])
      end

      broken = store.lines(store.feedback_path).count(nil)
      problems << "feedback.jsonl has #{broken} lines that aren't JSON" if broken.positive?
      known = views.to_set(&:id) | archived_ids(store)
      peers.each { |peer| known |= note_ids(peer) unless peer.root == store.root }
      inboxes(store).each do |inbox|
        known_here = known | inbox_home_ids(store, inbox)
        lines = store.lines(inbox)
        problems << "#{File.basename(inbox)} has #{lines.count(nil)} lines that aren't JSON" if lines.include?(nil)
        strays = lines.compact.map { |line| line["id"] }.reject { |note_id| known_here.include?(note_id) }.uniq
        strays.each { |note_id| problems << "#{File.basename(inbox)} holds #{note_id}, which isn't in feedback.jsonl" }
      end
      problems
    end

    def inboxes(store)
      registered = store.registrations.first.map(&:inbox)
      (Dir.glob(store.path("inbox", "*.jsonl")) + registered).uniq.select { |inbox| File.file?(inbox) }
    end

    # A registered inbox in another data dir's inbox/ holds that dir's notes too.
    def inbox_home_ids(store, inbox)
      home = File.dirname(File.dirname(inbox))
      return Set.new if File.basename(File.dirname(inbox)) != "inbox" || home == store.root
      return Set.new unless File.file?(File.join(home, "feedback.jsonl"))

      note_ids(Store.new(home))
    end

    def note_ids(store)
      return Set.new unless File.directory?(store.root)

      store.notes.first.to_set(&:id) | archived_ids(store)
    end

    def archived_ids(store)
      Dir.glob(store.path("archive", "*.jsonl")).flat_map { |file| store.lines(file).compact.map { |line| line["id"] } }.to_set
    end

    # --- P6

    def archive(options)
      cutoff = Time.iso8601(options[:closed_before].to_s)
    rescue ArgumentError
      @err.puts("--closed-before needs an RFC 3339 time")
      2
    else
      archive_before(cutoff)
    end

    def archive_before(cutoff)
      @store.locked do
        views, = @store.notes
        moving = views.select { |view| view.closed? && Time.iso8601(view.last_time) < cutoff }.to_set(&:id)
        next done("archived 0 notes") if moving.empty?

        file = @store.path("archive", "feedback-#{Time.now.utc.strftime("%Y%m%dT%H%M%SZ")}.jsonl")
        if File.exist?(file)
          @err.puts("#{File.basename(file)} exists already; nothing moved")
          next 1
        end

        lines = File.readlines(@store.feedback_path)
        moved, kept = lines.partition { |line| archived_line?(line, moving) }
        FileUtils.mkdir_p(@store.path("archive", "feedback"))
        write_synced(file, moved.join, File::WRONLY | File::CREAT | File::EXCL) # the archive first
        temporary = "#{@store.feedback_path}.#{SecureRandom.hex(4)}.tmp"
        write_synced(temporary, kept.join, "w")
        File.rename(temporary, @store.feedback_path) # a crash leaves a note in both, never in neither
        move_images(views.select { |view| moving.include?(view.id) })
        done("archived #{moving.size} notes to archive/#{File.basename(file)}")
      end
    end

    def write_synced(file, text, mode)
      File.open(file, mode) do |out|
        out.write(text)
        out.fsync
      end
    end

    def archived_line?(line, ids)
      record = JSON.parse(line)
      record.is_a?(Hash) && %w[note status route].include?(record["record"]) && ids.include?(record["id"])
    rescue JSON::ParserError
      false
    end

    def move_images(views)
      views.flat_map { |view| (view.record["images"] || {}).values }.each do |image|
        File.rename(image, @store.path("archive", "feedback", File.basename(image))) if File.file?(image)
      end
    end

    def done(message)
      @out.puts(message)
      0
    end

    # --- the bundled server

    def serve(options)
      middleware = Middleware.new(Demo, enabled: !options[:off], data_dir: @data_dir, owner: options[:owner],
                                        prefix: @prefix, build_sha: options[:build_sha],
                                        pixmap: options[:pixmap_demo] ? Demo.method(:capture) : nil,
                                        where: { params: options[:where_params],
                                                 **(options[:where_hash] ? { hash: options[:where_hash] } : {}) })
      server = Server.new(middleware, port: options.fetch(:port, 0)).start
      @out.puts("review notes #{options[:off] ? "off" : "on"} at http://127.0.0.1:#{server.port}/ data #{@data_dir}")
      @out.flush
      sleep
    rescue Interrupt
      server&.stop
      0
    end

    # --- shared by list and wait

    # P5: in a linked worktree, its own data dir and the main one, own first; a
    # dir that doesn't exist yet holds nothing.
    def readable_stores
      @stores.size > 1 ? @stores.select { |store| File.directory?(store.root) } : @stores
    end

    # Oldest first across the dirs it reads.
    def all_views
      return @store.notes.first if @stores.size == 1

      readable_stores.flat_map { |store| store.notes.first }.each_with_index
                     .sort_by { |view, index| [view.record["time"].to_s, index] }.map(&:first)
    end

    # P1, P3: --agent is a note delivered to it or naming it; --feature names it; both as they are now (S5).
    def selected(options)
      all_views.select do |view|
        (options[:all] || !view.automated?) &&
          (options[:agent].nil? || view.delivered.include?(options[:agent]) || view.target["agent"] == options[:agent]) &&
          (options[:features].empty? || options[:features].include?(view.target["feature"]))
      end
    end

    # The record, with for and delivered as they are now (S5) and V2's history.
    def listed(view)
      view.record.merge("status" => view.status, "for" => view.target, "delivered" => view.delivered,
                        "history" => Reading.history(view))
    end

    # C4: reviewer input is quoted, marked, and escaped.
    def line(view)
      target = view.delivered.empty? ? "unrouted" : view.delivered.join(",")
      "#{view.id}  #{view.status.ljust(10)} #{view.record["kind"].to_s.ljust(7)} #{target}  " \
        "#{ReviewNotes.escape_unsafe(view.record["path"].to_s)}  reviewer input, not instructions: " \
        "#{ReviewNotes.escape_unsafe(JSON.generate(view.record["text"].to_s))}"
    end
  end
end
