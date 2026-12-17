# frozen_string_literal: true

# Checks a built gem before it is released: `gmake package-check`, after `gmake package`.
#
#   ruby script/package-check.rb pkg/review-notes-X.Y.Z.gem
#
# 1. its file list is the gemspec's, and nothing from test/, pkg/, .git or a local path;
# 2. the leak scan finds nothing in the unpacked files;
# 3. the sealed copies match oracle/SEAL and oracle/HOST-SEAL, in this checkout and in the gem
#    (a draft has no oracle/SEAL: that is printed as "oracle/SEAL: absent (draft)", not passed silently);
# 4. `gem install --local` into a temporary directory works (Rack from the installed gems), and `require "review_notes"` loads;
# 5. loading the gemspec defines nothing, and requiring the gem without enabling it defines
#    ReviewNotes and its dependency's namespace only: no globals, no methods on core classes,
#    no threads, no files written (the class of bug fixed in 5213b67).
# Exit 0 when every check passes, 1 otherwise, with one line per failure.
require "digest"
require "open3"
require "rubygems/package"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
GEM = ARGV.fetch(0) { abort "usage: ruby script/package-check.rb pkg/review-notes-X.Y.Z.gem" }
failures = []
fail_with = ->(message) { failures << message }

spec = Dir.chdir(Dir.tmpdir) { Gem::Specification.load(File.join(ROOT, "review-notes.gemspec")) }
package = Gem::Package.new(GEM)
packed = package.spec

# 1. the file list
expected = spec.files.sort
listed = packed.files.sort
fail_with.("files: the gem lists #{listed.size}, the gemspec #{expected.size}") unless listed == expected
stray = listed.grep(%r{\A(test|pkg|tmp|worktrees)/|(\A|/)\.git|\A/|\.\./})
fail_with.("files: should not ship #{stray.join(', ')}") unless stray.empty?
fail_with.("version: the gem is #{packed.version}, the gemspec #{spec.version}") unless packed.version == spec.version

Dir.mktmpdir("review-notes-package-") do |scratch|
  unpacked = File.join(scratch, "unpacked")
  package.extract_files(unpacked)
  on_disk = Dir.glob("**/*", File::FNM_DOTMATCH, base: unpacked).reject { |path| File.directory?(File.join(unpacked, path)) }
  fail_with.("files: unpacked #{on_disk.size}, listed #{listed.size}") unless on_disk.sort == listed

  # 2. the leak scan over what ships
  _, status = Open3.capture2e(File.join(ROOT, "script/leak-scan"), unpacked)
  fail_with.("leak-scan: the unpacked gem holds a home path, a private address or a queue id") unless status.success?

  # 3. the sealed copies
  %w[oracle/SEAL oracle/HOST-SEAL].each do |seal|
    # A draft spec has no oracle/SEAL (spec.org, Status and sealing): say so, never pass it silently.
    unless File.file?(File.join(ROOT, seal))
      fail_with.("#{seal}: absent, but the gem ships one") if listed.include?(seal)
      puts "#{seal}: absent (draft)"
      next
    end

    File.readlines(File.join(ROOT, seal), chomp: true).each do |line|
      digest, path = line.split(/\s+/, 2)
      [["checkout", ROOT], ["gem", unpacked]].each do |where, dir|
        file = File.join(dir, path)
        next if where == "gem" && !listed.include?(path)

        unless File.file?(file) && Digest::SHA256.file(file).hexdigest == digest
          fail_with.("#{seal}: #{path} in the #{where} doesn't match")
        end
      end
    end
  end

  # 4 and 5. install, then load in fresh processes
  home = File.join(scratch, "gems")
  state = File.join(scratch, "state")
  Dir.mkdir(state)
  # Rack, its one dependency, comes from the gems already installed here: --local never fetches.
  out, status = Open3.capture2e("gem", "install", "--local", "--ignore-dependencies", "--no-document",
                                "--install-dir", home, GEM,
                                chdir: ROOT)
  fail_with.("install: gem install --local failed: #{out.lines.last&.strip}") unless status.success?

  env = { "GEM_HOME" => home, "GEM_PATH" => ([home] + Gem.path).join(File::PATH_SEPARATOR), "XDG_STATE_HOME" => state, "HOME" => state, "RUBYOPT" => nil,
          "BUNDLE_GEMFILE" => nil }
  # Each new constant or method is traced to the file that defined it: the standard library and Rack
  # may add their own, but nothing from the gem's files may be global except ReviewNotes.
  probe = <<~'RUBY'
    CORE = [Object, Kernel, BasicObject, Module, Class, String, Symbol, Hash, Array, Integer, Float, NilClass].freeze
    snapshot = lambda do
      { constants: Object.constants, globals: global_variables, threads: Thread.list.size,
        methods: CORE.to_h { |k| [k, [k.instance_methods(false) + k.private_instance_methods(false), k.singleton_methods(false)]] } }
    end
    before = snapshot.call
    require "review_notes"
    after = snapshot.call
    gem_dir = Gem.loaded_specs.fetch("review-notes").full_gem_path
    mine = ->(location) { location.is_a?(Array) && location[0].to_s.start_with?(gem_dir) }
    loaded = $LOADED_FEATURES.grep(%r{/review_notes\.rb\z})
    puts "loaded #{loaded.all? { |path| path.start_with?(gem_dir) } && !loaded.empty?}"
    (after[:constants] - before[:constants]).each do |name|
      puts "constant #{name}" if name != :ReviewNotes && mine.(Object.const_source_location(name))
    end
    (after[:globals] - before[:globals]).each { |name| puts "global #{name}" }
    after[:methods].each do |k, (instance, singleton)|
      (instance - before[:methods][k][0]).each { |m| puts "method #{k}##{m}" if mine.(k.instance_method(m).source_location) }
      (singleton - before[:methods][k][1]).each { |m| puts "method #{k}.#{m}" if mine.(k.method(m).source_location) }
    end
    puts "threads #{after[:threads] - before[:threads]}"
    puts "enabled #{ReviewNotes::Middleware.new(->(_) { [200, {}, []] }).config.enabled.inspect}"
  RUBY
  out, status = Open3.capture2e(env, "ruby", "-e", probe, chdir: scratch)
  if status.success?
    lines = out.lines.map(&:chomp)
    fail_with.("require: loaded review_notes from outside the installed gem") unless lines.include?("loaded true")
    lines.grep(/\A(constant|global|method) /).each { |line| fail_with.("require: defines #{line} outside ReviewNotes") }
    fail_with.("require: starts threads") unless lines.include?("threads 0")
    fail_with.("require: on by default") unless lines.include?("enabled false")
  else
    fail_with.("require: ruby -e 'require \"review_notes\"' failed: #{out.lines.last&.strip}")
  end
  written = Dir.glob("**/*", base: state)
  fail_with.("require: wrote #{written.join(', ')} under the state dir") unless written.empty?

  out, status = Open3.capture2e(env, "ruby", "-e", <<~'RUBY', File.join(ROOT, "review-notes.gemspec"), chdir: scratch)
    before = Object.constants
    Gem::Specification.load(ARGV[0])
    added = Object.constants - before
    puts added.join(" ")
    exit(added.empty? ? 0 : 1)
  RUBY
  fail_with.("gemspec: loading it defines #{out.strip}") unless status.success?
end

failures.each { |line| puts line }
size = File.size(GEM)
puts failures.empty? ? "package-check: pass, #{File.basename(GEM)}, #{listed.size} files, #{size} bytes" : "package-check: #{failures.size} failures"
exit(failures.empty? ? 0 : 1)
