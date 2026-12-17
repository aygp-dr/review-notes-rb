# frozen_string_literal: true

module ReviewNotes
  # S1-S4, shared by POST <base>/<id> and `review-notes status`.
  module Statuses
    # S1: {"status", "sha"?, "reply"?}, checked.
    def self.parse(body)
      ReviewNotes.invalid!("a status is a JSON object") unless body.is_a?(Hash)
      status = body["status"]
      ReviewNotes.invalid!("status is one of #{STATUSES["sent"].join(", ")}") unless STATUSES.fetch("sent").include?(status)

      request = { "status" => status }
      if status == "fixed"
        ReviewNotes.invalid!("fixed needs sha, 7 to 40 lower-case hex digits") unless body["sha"].is_a?(String) && SHA.match?(body["sha"])
        request["sha"] = body["sha"]
      elsif !body["sha"].nil?
        ReviewNotes.invalid!("sha goes only with fixed")
      end
      unless body["reply"].nil?
        ReviewNotes.invalid!("reply must be a string") unless body["reply"].is_a?(String)
        ReviewNotes.too_large!(413, "reply is over #{CAPS["reply"]}") if body["reply"].length > CAPS.fetch("reply")
        request["reply"] = body["reply"]
      end
      request
    end

    # S2 and S4, under A7's lock: a reopening goes to the inboxes first (A6),
    # then every status to feedback.jsonl. Returns the record. registry: a
    # Store, or a Registry when the main data dir's registrations count (A2).
    def self.append(registry, note_id, request, trace_id:, runner:)
      registry = Registry.new(registry) if registry.is_a?(Store)
      store = registry.own
      store.locked do
        note = store.view(note_id)
        raise Refusal.new(404, "not-found", "no note with that id") unless note

        refuse_other_agent(note, runner)
        record = { "record" => "status", "id" => note_id, "time" => ReviewNotes.now, "trace_id" => trace_id,
                   "status" => request["status"], "untrusted" => true, "driver" => runner.fetch("driver", "unknown") }
        record.merge!(request.slice("sha", "reply"), runner.slice("run", "agent"))
        reopen(registry, note, record) if record["status"] == "reopened"
        store.append(store.feedback_path, record)
        record
      end
    end

    # S6: after a route, until the next one, only the route's for.agent or the
    # reviewer (no agent named) writes a status. Nothing is written on refusal.
    # The agent is a label (V2): this stops a slip, not a liar.
    def self.refuse_other_agent(note, runner)
      return if note.routes.empty?

      routed = note.target["agent"]
      writer = runner["agent"]
      return if writer.nil? || writer == routed

      raise Refusal.new(409, "routed", "this note was routed to #{routed}, so only #{routed} or the reviewer may set its " \
                                       "status; to send it to another agent, route it (review-notes route ID AGENT)")
    end

    # S4, to the note's current delivered (S5: a route's, after one).
    def self.reopen(registry, note, record)
      store = registry.own
      agents = note.delivered
      return store.append(store.unrouted_path, record) if agents.empty?

      inboxes = registry.registrations.first.to_h { |each| [each.agent, each.inbox] }
      agents.each do |agent|
        registry.append(inboxes.fetch(agent, store.default_inbox(agent)), record)
      rescue SystemCallError
        next # the status is still stored; that inbox is gone
      end
    end
  end
end
