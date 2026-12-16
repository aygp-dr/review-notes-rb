# frozen_string_literal: true

require_relative "test_helper"
require "net/http"

# The bundled server listens on 127.0.0.1 and nowhere else.
class ServerTest < Minitest::Test
  include ReviewNotesTest

  def test_refuses_any_other_address
    ["0.0.0.0", "::", "localhost", "::1", ""].each do |host|
      assert_raises(ArgumentError, host) { ReviewNotes::Server.new(->(_) {}, host: host) }
    end
  end

  def test_binds_loopback_and_answers
    server = ReviewNotes::Server.new(app(enabled: true)).start
    assert_equal "127.0.0.1", server.address.ip_address
    response = Net::HTTP.get_response(URI("http://127.0.0.1:#{server.port}/api/feedback"))
    assert_equal "200", response.code
    assert_equal ReviewNotes::SPEC_VERSION, JSON.parse(response.body)["spec"]
  ensure
    server&.stop
  end

  def test_the_cli_has_no_host_option
    code, _out, err = cli("serve", "--host", "0.0.0.0")
    assert_equal 2, code
    assert_match(/invalid option/, err)
  end
end
