# frozen_string_literal: true

module ReviewNotes
  # W3C trace context and baggage (T1, Terms: runner), and one span (T).
  module Trace
    TRACEPARENT = /\A([0-9a-f]{2})-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}\z/

    # T1: [trace_id, parent_span_id] from a valid traceparent, or nil.
    def self.parse(header)
      match = TRACEPARENT.match(header.to_s.strip)
      return nil unless match && match[1] != "ff"
      return nil if match[2].delete("0").empty? || match[3].delete("0").empty?

      [match[2], match[3]]
    end

    def self.new_trace_id = SecureRandom.hex(16)
    def self.new_span_id = SecureRandom.hex(8)

    # The runner: who drove the request. Self-reported, so it only labels.
    # Returns {"driver"?, "run"?, "agent"?} with values that are safe to print.
    def self.runner(baggage, prefix)
      keys = { "#{prefix}.driver" => "driver", "#{prefix}.run" => "run", "gen_ai.agent.name" => "agent" }
      baggage.to_s.split(",").each_with_object({}) do |member, runner|
        key, value = member.split(";", 2).first.to_s.split("=", 2).map { |part| part.to_s.strip }
        name = keys[key]
        next unless name && value

        value = ReviewNotes.unescape(value)
        runner[name] = value if value&.match?(RUNNER_VALUE)
      end
    end

    # I7: a checkout's identity ({org, repo, worktree, branch?, agent?}, R1's
    # keys) as span attributes, named as OpenTelemetry names them where it has
    # a name, else <p>.*. gen_ai.agent.name isn't added for it: on these spans
    # that name is the runner's (Terms, T2, S6). Empty for no identity.
    def self.identity_attributes(identity, prefix)
      return {} unless identity

      attributes = { "vcs.owner.name" => identity["org"], "vcs.repository.name" => identity["repo"],
                     "#{prefix}.worktree" => identity["worktree"] }
      attributes.merge!("vcs.ref.head.name" => identity["branch"], "vcs.ref.head.type" => "branch") if identity["branch"]
      attributes["#{prefix}.agent"] = identity["agent"] if identity["agent"]
      attributes.compact
    end

    def self.now_ns = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
  end

  # One server span. Attributes are added while the request is handled; T2's
  # common ones are added by whoever finishes it.
  class Span
    attr_reader :trace_id, :span_id, :attributes
    attr_accessor :name

    def initialize(name:, trace_id:, parent_span_id:, service:)
      @name = name
      @trace_id = trace_id
      @span_id = Trace.new_span_id
      @parent_span_id = parent_span_id
      @service = service
      @attributes = {}
      @start = Trace.now_ns
    end

    # T1: continue the caller's trace, with its span as the parent.
    def continue(trace_id, parent_span_id)
      @trace_id = trace_id
      @parent_span_id = parent_span_id
    end

    def to_h(status_code)
      span = { "trace_id" => @trace_id, "span_id" => @span_id }
      span["parent_span_id"] = @parent_span_id if @parent_span_id
      span.merge("name" => @name, "kind" => "server",
                 "start_time_unix_nano" => @start, "end_time_unix_nano" => Trace.now_ns,
                 "status" => { "code" => status_code }, "resource" => { "service.name" => @service },
                 "attributes" => @attributes)
    end
  end

  # T4: W1's and W2's refusals are what any page the reviewer visits can cause,
  # in a loop. Per problem word, at most CAP of their spans are written in a
  # fixed window of WINDOW_S seconds that starts at the first one; the rest are
  # counted, and the first span written after the window ends carries the
  # count. Per process (doc/spec-questions.md): nothing is shared through the
  # data dir, and a restart loses the count, as T4 allows.
  class RefusalCap
    WORDS = %w[host origin].freeze # T3's words for W1 and W2
    CAP = 60
    WINDOW_S = 60

    # window_s and clock are for tests; a server uses the defaults.
    def initialize(window_s: WINDOW_S, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @window_s = window_s
      @clock = clock
      @windows = {} # word => {start:, written:, dropped:}
      @mutex = Mutex.new
    end

    # For a span with this problem word (nil for none): nil when the span is
    # not to be written, else the number dropped before it (0 for none).
    def admit(word)
      return 0 unless WORDS.include?(word)

      @mutex.synchronize do
        now = @clock.call
        window = @windows[word]
        if window.nil? || now >= window[:start] + @window_s
          @windows[word] = { start: now, written: 1, dropped: 0 }
          next window ? window[:dropped] : 0
        end
        if window[:written] >= CAP
          window[:dropped] += 1
          next nil
        end

        window[:written] += 1
        0
      end
    end
  end
end
