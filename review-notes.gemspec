# frozen_string_literal: true

# Read the version without loading it: Bundler evaluates this file in every
# environment, and loading it would define ReviewNotes in production.
version = File.read(File.join(__dir__, "lib/review_notes/version.rb"))[/VERSION = "([^"]+)"/, 1]

Gem::Specification.new do |spec|
  spec.name = "review-notes"
  spec.version = version
  spec.summary = "Reference implementation of the review-notes spec 0.3, as Rack middleware (development only)"
  spec.authors = ["aygp-dr"]
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  # Relative to this file, not the working directory, and sorted, so the gem is the same wherever it's built.
  spec.files = Dir.glob(["lib/**/*.rb", "exe/*", "overlay/review-notes.js", "oracle/manifest.json", "oracle/SEAL",
                         "oracle/HOST-SEAL", "spec.org", "README.md", "LICENSE"], base: __dir__).sort
  spec.bindir = "exe"
  spec.executables = ["review-notes"]
  spec.add_dependency "rack", ">= 3.0", "< 4"
end
