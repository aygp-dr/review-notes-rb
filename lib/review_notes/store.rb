# frozen_string_literal: true

require "fileutils"

module ReviewNotes
  # An agent's registration (A2), with its inbox resolved (A4).
  Registration = Struct.new(:agent, :features, :inbox, :registered_at, keyword_init: true)

  # A note's record with its status records, as S2 and S3 read them.
  NoteView = Struct.new(:record, :statuses) do
    def id = record["id"]
    def status = statuses.empty? ? "open" : statuses.last["status"]
    def closed? = STATUSES.fetch("closed").include?(status)
    def waiting_on_agent? = STATUSES.fetch("waiting_on_agent").include?(status)
    def automated? = AUTOMATION.include?(record["driver"])
    def delivered = record["delivered"] || []
    def last_time = (statuses.last || record)["time"]
  end

  # The data dir: feedback.jsonl, traces.jsonl, agents/, inbox/, feedback/, and
  # the lock (A7) that every write to any of them takes.
  class Store
    THREADS = Mutex.new # flock is per open file; this keeps one process's threads in line too

    attr_reader :root

    def initialize(root)
      @root = File.expand_path(root)
    end

    # V5: the data dir is created when the server starts, and never again.
    # I2: mode 700, and so is any parent this creates.
    def self.create(root)
      store = new(root)
      store.make_dirs(store.root, store.path("inbox"), store.path("feedback"))
      store
    end

    def make_dirs(*dirs)
      dirs.each do |dir|
        next if File.directory?(dir)

        FileUtils.mkdir_p(dir, mode: 0o700)
        File.chmod(0o700, dir)
      end
    end

    def path(*parts) = File.join(@root, *parts)
    def feedback_path = path("feedback.jsonl")
    def traces_path = path("traces.jsonl")
    def unrouted_path = path("inbox", "_unrouted.jsonl")
    def default_inbox(agent) = path("inbox", "#{agent}.jsonl")

    # A7: one lock across threads and processes. Re-entrant within a thread, so
    # a writer that already holds it can call another writer.
    def locked(&block)
      return yield if THREADS.owned?

      THREADS.synchronize do
        File.open(path(".lock"), File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          block.call
        end
      end
    end

    # A7: one line in one write, the file opened for each write (P6 may replace it).
    def append(file, object)
      locked { File.open(file, "a") { |out| out.write(ReviewNotes.json_line(object)) } }
    end

    # Each line as a Hash, or nil for a line that isn't a JSON object.
    def lines(file)
      return [] unless File.exist?(file)

      File.foreach(file).reject { |line| line.strip.empty? }.map do |line|
        parsed = begin
          JSON.parse(line)
        rescue JSON::ParserError
          nil
        end
        parsed.is_a?(Hash) ? parsed : nil
      end
    end

    def records = lines(feedback_path)

    def note_record(note_id)
      records.find { |record| record && record["record"] == "note" && record["id"] == note_id }
    end

    # V5: notes with their statuses, and how many lines were left out.
    def notes
      raise Errno::ENOENT, @root unless File.directory?(@root)

      views = {}
      skipped = 0
      lines(feedback_path).each do |record|
        if note_line?(record)
          views[record["id"]] = NoteView.new(record, [])
        elsif status_line?(record)
          views[record["id"]]&.statuses&.push(record)
        else
          skipped += 1
        end
      end
      [views.values, skipped]
    end

    # A2 and A8: the registrations in force, and the files that were skipped.
    def registrations
      folder = path("agents")
      return [[], []] unless File.directory?(folder)

      valid = []
      skipped = []
      Dir.children(folder).sort.each do |name|
        next if name.start_with?(".") || !name.end_with?(".json")

        registration = read_registration(File.join(folder, name), File.basename(name, ".json"))
        registration ? valid << registration : skipped << [name, "not a valid registration"]
      end
      kept = valid.group_by(&:inbox).values.flat_map do |claimants|
        winner, *losers = claimants.sort_by { |each| [each.registered_at, each.agent] }
        losers.each { |each| skipped << ["#{each.agent}.json", "inbox already #{winner.agent}'s"] }
        [winner]
      end
      [kept.sort_by(&:agent), skipped]
    end

    # A2: written to a temporary file, then renamed.
    def write_atomically(file, object)
      temporary = File.join(File.dirname(file), ".#{File.basename(file)}.#{SecureRandom.hex(4)}.tmp")
      File.write(temporary, ReviewNotes.json_line(object))
      File.rename(temporary, file)
    end

    def register(agent, features: [], inbox: nil)
      entry = { "agent" => agent, "features" => features }
      entry["inbox"] = inbox if inbox
      entry["registered_at"] = ReviewNotes.now
      make_dirs(@root, path("agents"))
      locked { write_atomically(path("agents", "#{agent}.json"), entry) }
    end

    private

    def note_line?(record)
      record && record["record"] == "note" && %w[id time kind text path].all? { |key| record[key].is_a?(String) }
    end

    def status_line?(record)
      record && record["record"] == "status" && %w[id time status].all? { |key| record[key].is_a?(String) }
    end

    def read_registration(file, name)
      entry = JSON.parse(File.read(file))
      return nil unless entry.is_a?(Hash) && entry["agent"] == name && AGENT.match?(name)

      features = entry["features"]
      return nil unless features.is_a?(Array) && features.all? { |feature| feature.is_a?(String) && FEATURE.match?(feature) }

      inbox = entry.fetch("inbox", default_inbox(name))
      return nil unless inbox.is_a?(String) && inbox.start_with?("/")

      Registration.new(agent: name, features: features, inbox: File.expand_path(inbox),
                       registered_at: entry["registered_at"].to_s)
    rescue JSON::ParserError, SystemCallError
      nil
    end
  end
end
