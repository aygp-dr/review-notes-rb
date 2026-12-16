# frozen_string_literal: true

require_relative "test_helper"

# The gate's self-test names rules it can't see from outside; these are tested here.
class BlindSpotsTest < Minitest::Test
  include ReviewNotesTest

  def test_v5_a_missing_data_dir_is_a_500_never_an_empty_list
    middleware = app(enabled: true)
    file_note(middleware)
    FileUtils.rm_rf(@data_dir)
    response = request(middleware, "GET", "/api/feedback?path=%2Fsettings")
    assert_equal 500, response.status
    refute File.exist?(@data_dir), "the data dir was created again"
  end

  def test_a8_an_agent_cannot_register_another_agents_default_inbox
    middleware = app(enabled: true)
    cli("register", "first")
    sleep 0.01 # a later registered_at
    cli("register", "second", "--inbox", File.join(@data_dir, "inbox", "first.jsonl"))
    assert_empty file_note(middleware, for: { "agent" => "second" })["delivered"]
    assert_equal ["first"], file_note(middleware, for: { "agent" => "first" })["delivered"]
  end

  def test_c5_no_error_or_span_quotes_the_reviewer
    middleware = app(enabled: true)
    mark = "secret-#{SecureRandom.hex(4)}"
    response = request(middleware, "POST", "/api/feedback", body: note(text: mark, selector: mark * 100))
    assert_equal 400, response.status
    refute_includes response.body, mark
    refute_includes File.read(File.join(@data_dir, "traces.jsonl")), mark
  end

  def test_n9_keeps_only_the_last_32_captures
    pins = ReviewNotes::Pins.new
    33.times { |n| pins.add("trace-#{n}", "about", {}, "png", "latest") }
    assert_nil pins.find("trace-0", "about", {})
    refute_nil pins.find("trace-32", "about", {})
    refute_nil pins.find("trace-1", "about", {})
  end
end
