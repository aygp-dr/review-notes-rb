# frozen_string_literal: true

require_relative "test_helper"
require "rack/lint"
require "rack/head"
require "rack/tempfile_reaper"

# E2, W5 inside a Rack stack: middleware above this one may change the
# response it gets back, as Rack's SPEC allows. When off, each request still
# gets its own 204 with no body, and nothing one request's stack wrote shows
# up on another's.
class OffResponseTest < Minitest::Test
  include ReviewNotesTest

  METHODS = %w[GET HEAD POST].freeze
  PATHS = ["/api/feedback", "/api/feedback/capture", "/api/feedback/fb-0123456789abcdef"].freeze

  # Sets a header only if it isn't there yet, as Rack::Runtime and
  # ActionDispatch::RequestId do, so a header left in a shared Hash leaks.
  class StampHeader
    def initialize(app) = @app = app

    def call(env)
      status, headers, body = @app.call(env)
      headers["x-request-stamp"] ||= env.fetch("test.stamp")
      [status, headers, body]
    end
  end

  def each_request
    stamp = 0
    METHODS.each do |method|
      PATHS.each do |path|
        2.times { yield method, path, (stamp += 1).to_s }
      end
    end
  end

  def assert_off(response, label)
    assert_equal 204, response.status, label
    assert_empty response.body, label
    assert_equal "no-store", response.headers["cache-control"], label
  end

  def test_off_passes_rack_lint
    middleware = Rack::Lint.new(app(enabled: false))
    each_request do |method, path, _stamp|
      assert_off request(middleware, method, path, body: note), "#{method} #{path}"
    end
  end

  def test_off_survives_middleware_that_replaces_the_body
    middleware = Rack::TempfileReaper.new(Rack::Head.new(app(enabled: false)))
    each_request do |method, path, _stamp|
      assert_off request(middleware, method, path, body: note), "#{method} #{path}"
    end
  end

  def test_off_headers_are_not_shared_between_requests
    middleware = StampHeader.new(app(enabled: false))
    each_request do |method, path, stamp|
      response = request(middleware, method, path, body: note, headers: { "test.stamp" => stamp })
      assert_off response, "#{method} #{path}"
      assert_equal stamp, response.headers["x-request-stamp"], "#{method} #{path}: a header from another request"
    end
  end

  def test_off_writes_nothing
    FileUtils.rm_rf(@data_dir)
    middleware = Rack::Lint.new(StampHeader.new(app(enabled: false)))
    each_request { |method, path, stamp| request(middleware, method, path, body: note, headers: { "test.stamp" => stamp }) }
    refute File.exist?(@data_dir)
  end
end
