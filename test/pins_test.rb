# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

# N9: pins live in the data dir, so a server with several workers can take
# the capture in one process and the note in another. Each process here is a
# separate Ruby with its own middleware on one data dir, and a pixmap
# provider that answers differently, so the note shows whose image it used.
class PinsTest < Minitest::Test
  include ReviewNotesTest

  TRACE = "4bf92f3577b34da6a3ce929d0e0e4736"
  ABOUT = "0af7651916cd43dd8448eb211c80319c"
  TRACEPARENT = "00-#{TRACE}-00f067aa0ba902b7-01"

  # A worker: its own middleware on the data dir, its provider drawing a
  # width-wide image with the given source. Prints its pid, then the answer.
  def worker(width, source, method, path, body = nil)
    script = <<~RUBY
      require "rack/mock"
      require "json"
      provider = ->(_trace, _params) { [ReviewNotes::Demo.png(#{width}, 3), #{source.inspect}] }
      app = ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, enabled: true,
                                        data_dir: #{@data_dir.inspect}, pixmap: provider)
      options = { "HTTP_HOST" => "127.0.0.1:4860", "HTTP_TRACEPARENT" => #{TRACEPARENT.inspect} }
      options.merge!(input: #{body.to_json.inspect}, "CONTENT_TYPE" => "application/json") if #{!body.nil?}
      response = Rack::MockRequest.new(app).request(#{method.inspect}, #{path.inspect}, options)
      puts Process.pid
      puts JSON.generate([response.status, response.headers["x-capture-source"], response.body.b.bytesize])
    RUBY
    out, err, status = Open3.capture3(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-rreview_notes", "-e", script)
    assert status.success?, err
    pid, answer = out.lines
    [pid.to_i, JSON.parse(answer)]
  end

  def pixmap_note = { "kind" => "bug", "target" => "pixmap", "path" => "/chart", "text" => "the axis is cut off",
                      "about_trace" => ABOUT, "pixmap" => { "scale" => "2" } }

  def note_record = lines(File.join(@data_dir, "feedback.jsonl")).find { |line| line["record"] == "note" }

  def test_the_capture_in_one_process_pins_the_note_in_another
    capturer, (status, source, _size) = worker(7, "latest", "GET", "/api/feedback/capture?trace=#{ABOUT}&scale=2")
    assert_equal [200, "latest"], [status, source]

    filer, (status, *) = worker(5, "trace", "POST", "/api/feedback", pixmap_note)
    assert_equal 201, status
    refute_equal capturer, filer

    record = note_record
    assert_equal "latest", record["capture"], "the note didn't use the other process's pin"
    assert_equal ReviewNotes::Demo.png(7, 3), File.binread(record["images"]["base"])
    assert_equal 2, Dir.children(File.join(@data_dir, "pins")).size
  end

  def test_no_pin_when_the_pixmap_differs_or_the_dir_has_none
    worker(7, "latest", "GET", "/api/feedback/capture?trace=#{ABOUT}&scale=3")
    _, (status, *) = worker(5, "trace", "POST", "/api/feedback", pixmap_note)
    assert_equal 201, status
    assert_equal "trace", note_record["capture"]
    assert_equal ReviewNotes::Demo.png(5, 3), File.binread(note_record["images"]["base"])
  end

  # A7: a pin is written under the data dir's lock, so it waits for a
  # writer in another process.
  def test_a_pin_is_written_under_the_data_dirs_lock
    store = ReviewNotes::Store.create(@data_dir)
    ready = File.join(@data_dir, "held")
    holder = spawn(RbConfig.ruby, "-I", File.join(ROOT, "lib"), "-rreview_notes", "-e",
                   "ReviewNotes::Store.new(#{@data_dir.inspect}).locked { File.write(#{ready.inspect}, ''); sleep 1.5 }")
    sleep 0.05 until File.exist?(ready)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ReviewNotes::Pins.new(store).add(TRACE, ABOUT, {}, "png", "latest")
    waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_operator waited, :>, 1.0, "the pin was written without the lock"
  ensure
    Process.wait(holder) if holder
  end

  # Only server-made names: nothing from the request is part of a file name.
  def test_pin_file_names_are_the_servers
    worker(7, "latest", "GET", "/api/feedback/capture?trace=#{ABOUT}&scale=2")
    names = Dir.children(File.join(@data_dir, "pins"))
    assert names.all? { |name| name.match?(/\A\d{20}-[0-9a-f]{8}\.(json|png)\z/) }, names.inspect
    refute names.any? { |name| name.include?(TRACE) || name.include?(ABOUT) }
    assert_equal 0o700, File.stat(File.join(@data_dir, "pins")).mode & 0o777
  end
end
