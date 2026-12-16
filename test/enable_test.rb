# frozen_string_literal: true

require_relative "test_helper"

# E1, E2: only the app's own configuration turns review notes on, and only with
# exactly true. Nothing in a request can.
class EnableTest < Minitest::Test
  include ReviewNotesTest

  ENABLING = {
    "HTTP_X_REVIEW_NOTES" => "on", "HTTP_COOKIE" => "review_notes=1; enabled=true",
    "HTTP_BAGGAGE" => "app.driver=human,review_notes.enabled=true", "HTTP_X_ENABLED" => "true",
    "HTTP_ORIGIN" => "http://evil.example"
  }.freeze

  def test_only_exactly_true_turns_it_on
    [nil, false, "true", 1, "yes", :true, [true]].each do |setting|
      middleware = app(enabled: setting)
      response = request(middleware, "GET", "/api/feedback")
      assert_equal 204, response.status, "enabled: #{setting.inspect}"
    end
    assert_equal 200, request(app(enabled: true), "GET", "/api/feedback").status
  end

  def test_off_creates_no_data_dir
    FileUtils.rm_rf(@data_dir)
    app(enabled: "true")
    refute File.exist?(@data_dir)
  end

  def test_nothing_in_a_request_turns_it_on
    middleware = app
    [["GET", "/api/feedback?enabled=true&review=on&dev=1"], ["POST", "/api/feedback"], ["GET", "/api/feedback?path=/settings"],
     ["GET", "/api/feedback/capture?trace=#{"a" * 32}"], ["POST", "/api/feedback/fb-0123456789abcdef"],
     ["DELETE", "/api/feedback/x/y"], ["OPTIONS", "/api/feedback"]].each do |method, path|
      response = request(middleware, method, path, body: note, headers: ENABLING.merge("HTTP_HOST" => "evil.example"))
      assert_equal 204, response.status, "#{method} #{path}"
      assert_empty response.body
    end
    refute File.exist?(File.join(@data_dir, "feedback.jsonl"))
  end

  def test_off_leaves_the_app_and_its_overlay_route_alone
    middleware = app
    assert_equal "app", request(middleware, "GET", "/").body
    assert_equal "app", request(middleware, "GET", "/review-notes.js").body
    overlay = request(app(enabled: true), "GET", "/review-notes.js")
    assert_equal File.read(File.join(ROOT, "overlay", "review-notes.js")), overlay.body
  end

  def test_a_request_cannot_name_the_owner
    middleware = app(enabled: true)
    reply = file_note(middleware, owner: "someone", headers: { "HTTP_X_OWNER" => "someone", "HTTP_COOKIE" => "owner=someone" })
    assert_empty reply["delivered"]
    refute File.exist?(File.join(@data_dir, "owner.json"))
  end
end
