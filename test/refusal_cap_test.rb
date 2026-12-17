# frozen_string_literal: true

require_relative "test_helper"

# T4: W1's and W2's refusals write at most 60 spans per problem word in a fixed
# window; the rest are counted onto the first span after the window.
class RefusalCapTest < Minitest::Test
  include ReviewNotesTest

  FOREIGN_ORIGIN = { "HTTP_ORIGIN" => "http://evil.example" }.freeze
  FOREIGN_HOST = { "HTTP_HOST" => "evil.example" }.freeze

  def setup
    super
    @now = 1000.0
    @middleware = app(enabled: true)
    # The window's clock and length are a test-only seam; a server keeps the defaults.
    @middleware.instance_variable_set(:@refusal_cap, ReviewNotes::RefusalCap.new(clock: -> { @now }))
  end

  def post(headers = {}, body: note) = request(@middleware, "POST", "/api/feedback", body: body, headers: headers)

  def spans(problem)
    lines(File.join(@data_dir, "traces.jsonl")).select { |span| span["attributes"]["app.feedback.problem"] == problem }
  end

  def dropped(span) = span["attributes"]["app.feedback.dropped"]

  def test_at_most_60_spans_per_word_in_a_window_and_every_refusal_still_refused
    statuses = Array.new(70) { post(FOREIGN_ORIGIN).status }
    assert_equal [403], statuses.uniq
    assert_equal 60, spans("origin").size
    @now += 59.9 # still the same window
    assert_equal 403, post(FOREIGN_ORIGIN).status
    assert_equal 60, spans("origin").size
  end

  def test_a_second_word_has_its_own_cap
    70.times { post(FOREIGN_ORIGIN) }
    statuses = Array.new(70) { post(FOREIGN_HOST).status }
    assert_equal [421], statuses.uniq
    assert_equal 60, spans("host").size
    assert_equal 60, spans("origin").size
  end

  def test_other_refusals_keep_a_span_each
    70.times { post(FOREIGN_ORIGIN) }
    70.times { assert_equal 400, post(body: "{").status }
    70.times { assert_equal 415, post({ "CONTENT_TYPE" => "text/plain" }).status }
    assert_equal 70, spans("json").size
    assert_equal 70, spans("content-type").size
  end

  def test_the_first_span_after_the_window_carries_the_count
    75.times { post(FOREIGN_ORIGIN) }
    62.times { post(FOREIGN_HOST) }
    assert(spans("origin").none? { |span| span["attributes"].key?("app.feedback.dropped") })

    @now += 60 # the window has ended
    post(FOREIGN_ORIGIN)
    post(FOREIGN_ORIGIN)
    origin = spans("origin")
    assert_equal 62, origin.size
    assert_same 15, dropped(origin[60]) # an Integer
    refute origin[61]["attributes"].key?("app.feedback.dropped"), "only the first span after the window"

    post(FOREIGN_HOST)
    assert_equal 2, dropped(spans("host").last)
  end

  def test_no_dropped_when_none_was_dropped
    60.times { post(FOREIGN_ORIGIN) }
    @now += 61
    post(FOREIGN_ORIGIN)
    assert_equal 61, spans("origin").size
    assert(spans("origin").none? { |span| span["attributes"].key?("app.feedback.dropped") })
  end

  def test_the_window_starts_at_the_first_span_not_at_the_minute
    @now = 1030.0
    61.times { post(FOREIGN_ORIGIN) }
    @now = 1089.0 # 59 s after the first: the same window
    post(FOREIGN_ORIGIN)
    assert_equal 60, spans("origin").size
    @now = 1090.0
    post(FOREIGN_ORIGIN)
    assert_equal 2, dropped(spans("origin").last)
  end

  def test_the_default_window_is_60_seconds_and_an_injected_one_ends_sooner
    assert_equal 60, ReviewNotes::RefusalCap::WINDOW_S
    assert_equal 60, ReviewNotes::RefusalCap::CAP

    cap = ReviewNotes::RefusalCap.new(window_s: 0.05)
    assert_equal [0] * 60, Array.new(60) { cap.admit("origin") }
    assert_nil cap.admit("origin")
    sleep 0.06
    assert_equal 1, cap.admit("origin")
    assert_equal 0, cap.admit(nil)
    assert_equal 0, cap.admit("json")
  end
end
