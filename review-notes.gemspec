# frozen_string_literal: true

require_relative "lib/review_notes/version"

Gem::Specification.new do |spec|
  spec.name = "review-notes"
  spec.version = ReviewNotes::VERSION
  spec.summary = "Reference implementation of the review-notes spec 0.3, as Rack middleware (development only)"
  spec.authors = ["aygp-dr"]
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.files = Dir["lib/**/*.rb", "exe/*", "overlay/review-notes.js", "oracle/manifest.json", "spec.org",
                   "README.md", "LICENSE"]
  spec.bindir = "exe"
  spec.executables = ["review-notes"]
  spec.add_dependency "rack", ">= 3.0", "< 4"
end
