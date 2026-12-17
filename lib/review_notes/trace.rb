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
end
