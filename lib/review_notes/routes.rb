# frozen_string_literal: true

module ReviewNotes
  # S5 and R6: re-addressing a note, shared by POST <base>/<id>/route and
  # `review-notes route ID AGENT` (P10).
  module Routes
    # T2 has no row for R6; the span is named as the others are.
    SPAN_NAME = "review.feedback.route"

    # R6: {"agent"}, an agent name. Other keys are ignored.
    def self.parse(body)
      ReviewNotes.invalid!("a route is a JSON object") unless body.is_a?(Hash)
      agent = body["agent"]
      ReviewNotes.invalid!("agent is #{AGENT.source}") unless agent.is_a?(String) && AGENT.match?(agent)

      agent
    end

    # S5, under A6's lock: the note's record, with the new for and without
    # delivered, to the new agent's inbox, then the route to feedback.jsonl.
    # The old inbox line stays. Returns [record, failed?].
    def self.append(registry, note_id, agent, trace_id:, runner:)
      registry = Registry.new(registry) if registry.is_a?(Store)
      store = registry.own
      store.locked do
        view = store.view(note_id)
        raise Refusal.new(404, "not-found", "no note with that id") unless view

        registrations = registry.registrations.first
        raise Refusal.new(400, "invalid", "that agent isn't registered") unless registrations.any? { |each| each.agent == agent }

        line = view.record.except("delivered").merge("for" => { "agent" => agent })
        delivered, failed = Delivery.deliver(registry, [agent], registrations, line)
        record = { "record" => "route", "id" => note_id, "time" => ReviewNotes.now, "trace_id" => trace_id,
                   "for" => { "agent" => agent }, "delivered" => delivered, "untrusted" => true,
                   "driver" => runner.fetch("driver", "unknown") }
        record.merge!(runner.slice("run", "agent"))
        store.append(store.feedback_path, record)
        [record, failed]
      end
    end
  end
end
