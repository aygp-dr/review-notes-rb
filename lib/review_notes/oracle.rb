# frozen_string_literal: true

require "json"
require "securerandom"
require "time"
require "uri"

module ReviewNotes
  # The constants come from oracle/manifest.json, copied in with spec.org, so the
  # claim's caps (R1) are C1's table by construction.
  MANIFEST = JSON.parse(File.read(File.expand_path("../../oracle/manifest.json", __dir__)))

  SPEC_VERSION = MANIFEST.fetch("spec")
  REVIEW_VERSION = MANIFEST.fetch("review")
  BASE = MANIFEST.fetch("base")
  CAPS = MANIFEST.fetch("caps")
  KINDS = MANIFEST.fetch("kinds")
  TARGETS = MANIFEST.fetch("targets")
  STATUSES = MANIFEST.fetch("statuses")
  AUTOMATION = MANIFEST.fetch("automation")
  READ_LIMIT = MANIFEST.fetch("read_limit")
  PIN_LIMIT = MANIFEST.fetch("pins")
  SPAN_NAMES = MANIFEST.fetch("span").fetch("names")

  # The manifest's patterns are written with ^ and $; in Ruby those match at any
  # line, so they are anchored to the whole string here.
  PATTERNS = MANIFEST.fetch("patterns").transform_values do |source|
    Regexp.new(source.sub(/\A\^/, "\\A").sub(/\$\z/, "\\z"))
  end

  ID = PATTERNS.fetch("id")
  AGENT = PATTERNS.fetch("agent")
  FEATURE = PATTERNS.fetch("feature")
  FLAG = PATTERNS.fetch("flag")
  SHA = PATTERNS.fetch("sha")
  TRACE_ID = PATTERNS.fetch("trace_id")
  RAN_ID = /\A[A-Za-z0-9._+-]{1,128}\z/ # N10
  RUNNER_VALUE = /\A[A-Za-z0-9._:@+-]{1,128}\z/ # spec-questions.md
  CONTROL = /[\u0000-\u001f\u007f-\u009f]/ # N2
  UNSAFE_FOR_TERMINAL = /[\u0000-\u001f\u007f-\u009f -‮⁦-⁩]/ # C4

  # Raised to refuse a request: an HTTP status, T3's problem word and a message
  # that never quotes the input (C5).
  class Refusal < StandardError
    attr_reader :status, :problem

    def initialize(status, problem, message)
      super(message)
      @status = status
      @problem = problem
    end
  end

  def self.invalid!(message) = raise(Refusal.new(400, "invalid", message))
  def self.too_large!(status, message) = raise(Refusal.new(status, "too-large", message))

  # RFC 3339, UTC, ending in Z (N8).
  def self.now = Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%3NZ")

  def self.new_note_id = "fb-#{SecureRandom.hex(8)}"

  # N2: a reviewed route, as a note's path and as V1's query.
  def self.route_path?(value)
    value.is_a?(String) && value.valid_encoding? && value.start_with?("/") &&
      !value.match?(/[?#]/) && !value.match?(CONTROL) && value.length <= CAPS.fetch("path")
  end

  # C4: control and bidirectional characters escaped, for text on a terminal.
  def self.escape_unsafe(text, unsafe = UNSAFE_FOR_TERMINAL)
    text.gsub(unsafe) { |char| format("\\u%04x", char.ord) }
  end

  # JSON that is safe to print: the generator escapes U+0000-U+001F itself,
  # and the rest of C4's list can only be inside strings, where \uXXXX is valid.
  def self.safe_json(object, pretty: false)
    escape_unsafe(pretty ? JSON.pretty_generate(object) : JSON.generate(object), /[\u007f-\u009f\u2028-\u202e\u2066-\u2069]/)
  end

  # A record is one line whatever its text contains (C4).
  def self.json_line(object) = "#{safe_json(object)}\n"

  # Percent-decoding for a query or baggage value; nil when it isn't valid UTF-8.
  def self.unescape(value)
    decoded = URI.decode_www_form_component(value)
    decoded.valid_encoding? ? decoded : nil
  rescue ArgumentError
    nil
  end
end
