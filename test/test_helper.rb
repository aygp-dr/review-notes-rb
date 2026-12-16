# frozen_string_literal: true

require "minitest/autorun"
require "rack/mock"
require "stringio"
require "tmpdir"
require "review_notes"

# Shared by the tests: a data dir per test, the middleware in front of a tiny
# app, and the CLI run in-process.
module ReviewNotesTest
  ROOT = File.expand_path("..", __dir__)
  LOOPBACK = { "HTTP_HOST" => "127.0.0.1:4860" }.freeze

  def setup
    @data_dir = Dir.mktmpdir("review-notes-test-")
  end

  def teardown
    FileUtils.rm_rf(@data_dir)
  end

  def app(**options)
    ReviewNotes::Middleware.new(->(_env) { [200, {}, ["app"]] }, data_dir: @data_dir, **options)
  end

  def request(middleware, method, path, body: nil, headers: {})
    options = LOOPBACK.merge(headers)
    if body
      options[:input] = body.is_a?(String) ? body : JSON.generate(body)
      options["CONTENT_TYPE"] ||= "application/json"
    end
    Rack::MockRequest.new(middleware).request(method, path, options)
  end

  def note(**changes)
    { "text" => "the save button is grey", "kind" => "bug", "target" => "dom", "path" => "/settings",
      "selector" => "#save", "rect" => { "x" => 1, "y" => 2, "width" => 3, "height" => 4 } }.merge(changes.transform_keys(&:to_s))
  end

  def file_note(middleware, headers: {}, **changes)
    response = request(middleware, "POST", "/api/feedback", body: note(**changes), headers: headers)
    assert_equal 201, response.status, response.body
    JSON.parse(response.body)
  end

  # Returns [exit code, stdout, stderr].
  def cli(*argv, env: {})
    out = StringIO.new
    err = StringIO.new
    code = ReviewNotes::CLI.start([*argv, "--data-dir", @data_dir], out: out, err: err, env: env)
    [code, out.string, err.string]
  end

  def lines(file) = File.exist?(file) ? File.readlines(file).map { |line| JSON.parse(line) } : []
end
