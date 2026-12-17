# frozen_string_literal: true

# Runs the conformance gate (gates/check.py) against the bundled server in each
# configuration spec.org G asks for: notes on, with a second server that has
# them off (G6), once without and once with an owner and a pixmap provider, so
# that A9, R3 and N9 are checked and not only skipped. Arguments, such as
# --slow (T4's dropped count, about a minute more each), go to gates/check.py.
require_relative "../lib/review_notes"
require "tmpdir"

CONFIGURATIONS = {
  "plain" => {}, # no owner, no pixmap provider, no build sha, nothing kept from where
  "full" => { owner: "rb-owner", pixmap: ReviewNotes::Demo.method(:capture), build_sha: "0123abc",
              where: { params: { "tab" => "[a-z]{1,16}" }, hash: "section-[0-9]+" } }
}.freeze

def gate(name, options)
  Dir.mktmpdir("review-notes-gate-") do |dir|
    on_dir = File.join(dir, "on")
    on = ReviewNotes::Server.new(ReviewNotes::Middleware.new(ReviewNotes::Demo, enabled: true, data_dir: on_dir, **options)).start
    off = ReviewNotes::Server.new(ReviewNotes::Middleware.new(ReviewNotes::Demo, data_dir: File.join(dir, "off"), **options)).start
    command = ["python3", "gates/check.py", "--url", "http://127.0.0.1:#{on.port}/", "--data-dir", on_dir,
               "--off-url", "http://127.0.0.1:#{off.port}/", *ARGV]
    IO.popen(command, err: %i[child out]) { |output| output.each_line { |line| puts "gate #{name}: #{line}" } }
    status = $?.exitstatus
    [on, off].each(&:stop)
    puts "gate #{name}: exit #{status}"
    status
  end
end

exit(CONFIGURATIONS.map { |name, options| gate(name, options) }.all?(&:zero?) ? 0 : 1)
