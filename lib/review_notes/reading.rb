# frozen_string_literal: true

module ReviewNotes
  # V1-V5: the notes on one route, as a reviewer sees them on that page.
  module Reading
    HISTORY_KEYS = %w[status time sha reply agent].freeze

    def self.answer(store, path, all:)
      views, skipped = store.notes
      matching = views.select { |view| view.record["path"] == path && (all || !view.automated?) }
      waiting, closed = matching.reverse.partition { |view| !view.closed? }
      { "review" => REVIEW_VERSION, "now" => ReviewNotes.now, "total" => matching.size, "skipped" => skipped,
        "notes" => (waiting + closed).first(READ_LIMIT).map { |view| shown(view) } }
    end

    # V2: nothing else is returned.
    def self.shown(view)
      view.record.slice("id", "time", "kind", "text").merge(
        "status" => view.status,
        "history" => view.statuses.map { |status| status.slice(*HISTORY_KEYS) }
      )
    end
  end
end
