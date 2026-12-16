# frozen_string_literal: true

module ReviewNotes
  # A3-A6: who a note is for, and writing it to their inboxes.
  module Delivery
    # A3, the first rule that matches. Returns [resolved for, agents].
    def self.route(target_for, overridden, registrations, owner)
      registered = registrations.map(&:agent)
      if target_for["agent"]
        [target_for, registered.include?(target_for["agent"]) ? [target_for["agent"]] : []]
      elsif target_for["feature"]
        [target_for, registrations.select { |each| each.features.include?(target_for["feature"]) }.map(&:agent)]
      else
        matches = registrations.reject { |each| (each.features & overridden).empty? }
        return [{ "agent" => matches.first.agent }, [matches.first.agent]] if matches.size == 1
        return [{ "agent" => owner }, [owner]] if owner && registered.include?(owner)

        [{}, []]
      end
    end

    # A4-A6: write one line to each agent's inbox, under the lock the caller
    # holds (and the main data dir's, for an inbox there). Returns [delivered,
    # failed?]. A note nobody received goes to _unrouted.jsonl, so it is never
    # dropped and never sent to everyone.
    def self.deliver(registry, agents, registrations, record)
      store = registry.own
      inboxes = registrations.to_h { |each| [each.agent, each.inbox] }
      delivered = []
      failed = false
      agents.each do |agent|
        inbox = inboxes.fetch(agent, store.default_inbox(agent))
        if File.directory?(File.dirname(inbox)) # A4: a missing directory is never created
          registry.append(inbox, record)
          delivered << agent
        else
          failed = true
        end
      rescue SystemCallError
        failed = true
      end
      store.append(store.unrouted_path, record) if delivered.empty?
      [delivered.sort, failed]
    end
  end
end
