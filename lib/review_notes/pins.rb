# frozen_string_literal: true

require "json"
require "securerandom"

module ReviewNotes
  # N9: the last captures served (R3), kept in <data dir>/pins/ by the capture
  # request's trace, so a note on that trace gets the image the reviewer drew
  # on, whichever process serving the data dir takes it.
  #
  # A pin is two files named by the server, never by the request: <name>.png,
  # then <name>.json ({trace_id, about_trace, params, source}), whose presence
  # makes it a pin. <name> starts with the time in nanoseconds, so names sort
  # by time. Every read and write is under the data dir's lock (A7).
  class Pins
    Pin = Struct.new(:trace_id, :about_trace, :params, :image, :source)
    NAME = /\A\d{20}-[0-9a-f]{8}\z/

    def initialize(store, limit = PIN_LIMIT)
      @store = store
      @limit = limit
    end

    def dir = @store.path("pins")

    # A second capture on one trace replaces the first; then only the newest
    # @limit are kept.
    def add(trace_id, about_trace, params, image, source)
      @store.locked do
        @store.make_dirs(dir)
        entries.each { |name, meta| remove(name) if meta["trace_id"] == trace_id }
        name = format("%020d-%s", Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond), SecureRandom.hex(4))
        write(File.join(dir, "#{name}.png"), image)
        write(File.join(dir, "#{name}.json"), ReviewNotes.json_line(
          { "trace_id" => trace_id, "about_trace" => about_trace, "params" => params, "source" => source }
        ))
        entries.reverse.drop(@limit).each { |old, _| remove(old) }
      end
    end

    # A note uses a pin only when its about_trace and pixmap match the capture's.
    def find(trace_id, about_trace, params)
      @store.locked do
        entries.reverse_each do |name, meta|
          next unless meta["trace_id"] == trace_id && meta["about_trace"] == about_trace && meta["params"] == params

          image = File.binread(File.join(dir, "#{name}.png"))
          return Pin.new(trace_id, about_trace, params, image, meta["source"])
        rescue SystemCallError
          next
        end
        nil
      end
    end

    private

    # [name, meta] for each pin, oldest first. A file that isn't a pin's is left alone.
    def entries
      return [] unless File.directory?(dir)

      Dir.children(dir).filter_map do |file|
        name = File.basename(file, ".json")
        next unless file.end_with?(".json") && NAME.match?(name)

        meta = JSON.parse(File.read(File.join(dir, file)))
        meta.is_a?(Hash) ? [name, meta] : nil
      rescue JSON::ParserError, SystemCallError
        nil
      end.sort_by(&:first)
    end

    # The .json goes first, so a pin is never half there.
    def remove(name)
      FileUtils.rm_f(File.join(dir, "#{name}.json"))
      FileUtils.rm_f(File.join(dir, "#{name}.png"))
    end

    def write(file, data)
      temporary = "#{file}.#{SecureRandom.hex(4)}.tmp"
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |out| out.write(data) }
      File.rename(temporary, file)
    end
  end
end
