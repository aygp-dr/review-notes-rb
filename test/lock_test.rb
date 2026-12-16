# frozen_string_literal: true

require_relative "test_helper"
require "open3"

# A7: one lock across processes. The P commands write while the server runs,
# and every line stays whole.
class LockTest < Minitest::Test
  include ReviewNotesTest

  def ruby(script) = [RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-rreview_notes", "-e", script]

  def test_another_process_holding_the_lock_blocks_a_writer
    app(enabled: true)
    ready = File.join(@data_dir, "held")
    holder = spawn(*ruby(<<~RUBY))
      ReviewNotes::Store.new(#{@data_dir.inspect}).locked { File.write(#{ready.inspect}, ""); sleep 1.5 }
    RUBY
    sleep 0.05 until File.exist?(ready)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ReviewNotes::Store.new(@data_dir).locked { nil }
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator waited, :>, 1.0, "the writer didn't wait for the other process's lock"
  ensure
    Process.wait(holder) if holder
  end

  def test_status_commands_in_other_processes_and_notes_in_this_one_keep_every_line_whole
    middleware = app(enabled: true)
    target = file_note(middleware)["id"]
    reply = "r" * 3000 # long lines, so a torn write would show
    writers = Array.new(4) do |number|
      Open3.popen3(*ruby(<<~RUBY))
        store = ReviewNotes::Store.new(#{@data_dir.inspect})
        25.times do
          ReviewNotes::Statuses.append(store, #{target.inspect}, { "status" => "ack", "reply" => "#{number} #{reply}" },
                                       trace_id: ReviewNotes::Trace.new_trace_id, runner: {})
        end
      RUBY
    end
    filed = Array.new(4) { Thread.new { Array.new(10) { file_note(middleware, text: "parallel #{reply}")["id"] } } }.flat_map(&:value)
    writers.each { |stdin, _out, err, thread| stdin.close; assert thread.value.success?, err.read }

    records = lines(File.join(@data_dir, "feedback.jsonl"))
    assert_equal 1 + 40, records.count { |record| record["record"] == "note" }
    assert_equal 100, records.count { |record| record["record"] == "status" && record["id"] == target }
    assert_equal 40, filed.uniq.size
  end
end
