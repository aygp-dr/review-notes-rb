# frozen_string_literal: true

module ReviewNotes
  # N1-N11 and C1-C3: a request body becomes the fields a record keeps, or a
  # Refusal. Nothing here touches the disk.
  class NoteParser
    PNG_SIGNATURE = "\x89PNG\r\n\x1a\n".b
    RUNNER_KEYS = %w[driver run agent gen_ai.agent.name].freeze

    def initialize(config)
      @config = config
    end

    def parse(body)
      ReviewNotes.invalid!("a note is a JSON object") unless body.is_a?(Hash)
      note = {
        "kind" => one_of(body["kind"], KINDS, "kind"),
        "target" => one_of(body["target"], TARGETS, "target"),
        "path" => route_path(body["path"]),
        "text" => text(body["text"]),
        "strokes" => strokes(body["strokes"]),
        "for" => target_for(body["for"])
      }
      note.merge!(note["target"] == "dom" ? dom(body) : pixmap(body))
      note["about_trace"] = about_trace(body["about_trace"]) unless body["about_trace"].nil?
      note.merge!(flags(body["flags"], body["flags_overridden"]))
      note["page_build"] = page_build(body["page_build"]) unless body["page_build"].nil?
      note["ran"] = ran(body["ran"]) unless body["ran"].nil?
      note["where"] = where(body["where"]) unless body["where"].nil?
      note["image"] = png(body["image"], "image") unless body["image"].nil?
      note.compact
    end

    private

    def one_of(value, allowed, name)
      allowed.include?(value) ? value : ReviewNotes.invalid!("#{name} must be one of #{allowed.join(", ")}")
    end

    def string(value, name, limit:, over: 400)
      ReviewNotes.invalid!("#{name} must be a string") unless value.is_a?(String)
      ReviewNotes.too_large!(over, "#{name} is over its limit of #{limit}") if value.length > limit
      value
    end

    def route_path(value)
      return value if ReviewNotes.route_path?(value)

      ReviewNotes.invalid!("path must start with /, with no query, fragment or control character, at most #{CAPS["path"]}")
    end

    def text(value)
      text = string(value, "text", limit: CAPS.fetch("text"), over: 413)
      text.strip.empty? ? ReviewNotes.invalid!("text is blank") : text
    end

    # N5
    def strokes(value)
      return [] if value.nil?
      ReviewNotes.invalid!("strokes must be a list") unless value.is_a?(Array)
      ReviewNotes.invalid!("more than #{CAPS["strokes"]} strokes") if value.size > CAPS.fetch("strokes")

      total = 0
      value.map do |stroke|
        tool = stroke.is_a?(Hash) && stroke["tool"]
        points = stroke.is_a?(Hash) && stroke["points"]
        ReviewNotes.invalid!("a stroke is {tool: pen or box, points}") unless %w[pen box].include?(tool) && points.is_a?(Array)
        ReviewNotes.invalid!("a box has two points, a pen at least one") if tool == "box" ? points.size != 2 : points.empty?
        total += points.size
        ReviewNotes.invalid!("more than #{CAPS["points"]} points") if total > CAPS.fetch("points")
        { "tool" => tool, "points" => points.map { |point| unit_point(point) } }
      end
    end

    def unit_point(point)
      valid = point.is_a?(Array) && point.size == 2 && point.all? { |n| finite?(n) && n >= 0 && n <= 1 }
      valid ? point.map { |n| round4(n) } : ReviewNotes.invalid!("a point is [x, y], each from 0 to 1")
    end

    def finite?(number) = number.is_a?(Integer) || (number.is_a?(Float) && number.finite?)
    def round4(number) = number.is_a?(Float) ? number.round(4) : number

    # A1: never derived from the runner; unknown keys are ignored.
    def target_for(value)
      return {} if value.nil?
      ReviewNotes.invalid!("for must be an object") unless value.is_a?(Hash)

      resolved = {}
      resolved["agent"] = matching(value["agent"], AGENT, "for.agent") unless value["agent"].nil?
      resolved["feature"] = matching(value["feature"], FEATURE, "for.feature") unless value["feature"].nil?
      resolved
    end

    def matching(value, pattern, name)
      value.is_a?(String) && pattern.match?(value) ? value : ReviewNotes.invalid!("#{name} doesn't match #{pattern.source}")
    end

    def dom(body)
      ReviewNotes.invalid!("a dom note needs selector and rect") if body["selector"].nil? || body["rect"].nil?

      fields = { "selector" => string(body["selector"], "selector", limit: CAPS.fetch("selector")),
                 "rect" => rect(body["rect"]) }
      unless body["snapshot"].nil?
        ReviewNotes.invalid!("snapshot must be a string") unless body["snapshot"].is_a?(String)
        fields["snapshot"] = Snapshot.clean(body["snapshot"])
      end
      fields["base_image"] = png(body["base_image"], "base_image") unless body["base_image"].nil?
      fields
    end

    # N6
    def rect(value)
      keys = %w[x y width height]
      valid = value.is_a?(Hash) && keys.all? { |key| finite?(value[key]) && value[key].abs <= 1e6 } &&
              value["width"] >= 0 && value["height"] >= 0
      valid ? keys.to_h { |key| [key, round4(value[key])] } : ReviewNotes.invalid!("rect is {x, y, width, height}, finite, within 1e6")
    end

    def pixmap(body)
      ReviewNotes.invalid!("this app has no pixmap provider") unless @config.pixmap
      body["pixmap"].nil? ? {} : { "pixmap" => pixmap_params(body["pixmap"]) }
    end

    # C1 params: a small map for the provider. Values have the key's pattern too.
    def pixmap_params(value)
      valid = value.is_a?(Hash) && value.size <= CAPS.fetch("params") &&
              value.all? { |key, item| FLAG.match?(key) && item.is_a?(String) && FLAG.match?(item) }
      valid ? value : ReviewNotes.invalid!("pixmap is at most #{CAPS["params"]} names and values")
    end

    # N3
    def about_trace(value)
      value.is_a?(String) && TRACE_ID.match?(value) ? value : ReviewNotes.invalid!("about_trace is 32 lower-case hex digits, not all zero")
    end

    # N4. This app doesn't evaluate flags, so the page's values are stored.
    def flags(flags, overridden)
      return {} if flags.nil? && (overridden.nil? || overridden == [])

      flags = {} if flags.nil?
      valid = flags.is_a?(Hash) && flags.all? { |key, variant| FLAG.match?(key) && variant.is_a?(String) && FLAG.match?(variant) }
      ReviewNotes.invalid!("flags maps flag keys to variants") unless valid
      ReviewNotes.invalid!("more than #{CAPS["flags"]} flags") if flags.size > CAPS.fetch("flags")
      overridden = [] if overridden.nil?
      unless overridden.is_a?(Array) && overridden.all? { |key| flags.key?(key) } && overridden.uniq.size == overridden.size
        ReviewNotes.invalid!("flags_overridden lists keys of flags, once each")
      end
      return {} if flags.empty?

      fields = { "flags" => flags, "flags_source" => "page" }
      fields["flags_overridden"] = overridden unless overridden.empty?
      fields
    end

    def page_build(value)
      sha = value.is_a?(Hash) ? value["sha"] : ReviewNotes.invalid!("page_build is {sha}")
      return nil if sha.nil?

      sha.is_a?(String) && RAN_ID.match?(sha) ? sha : ReviewNotes.invalid!("page_build.sha is a build id")
    end

    # N10: the parts as sent; the server part is the server's own, filled in later.
    def ran(value)
      valid = value.is_a?(Hash) && value.size <= 8 &&
              value.all? { |part, id| FEATURE.match?(part) && id.is_a?(String) && RAN_ID.match?(id) }
      valid ? value.except("server") : ReviewNotes.invalid!("ran is at most 8 parts, each a name and a build id")
    end

    # N11: the shape is checked here; what is kept is the app's choice (Config#keep_where).
    def where(value)
      ReviewNotes.invalid!("where is an object") unless value.is_a?(Hash)
      params = value.fetch("params", {})
      valid = params.is_a?(Hash) && params.size <= 32 &&
              params.all? { |name, item| short?(name) && item.is_a?(String) && short?(item) }
      ReviewNotes.invalid!("where.params is at most 32 names and values of at most 512") unless valid
      hash = value["hash"]
      ReviewNotes.invalid!("where.hash is a string of at most 512") unless hash.nil? || (hash.is_a?(String) && short?(hash))
      dropped = value.fetch("dropped", 0)
      ReviewNotes.invalid!("where.dropped is 0 to 10000") unless dropped.is_a?(Integer) && dropped.between?(0, 10_000)
      @config.keep_where(params, hash, dropped)
    end

    def short?(value) = value.is_a?(String) && value.length <= 512

    # N7
    def png(value, name)
      ReviewNotes.invalid!("#{name} must be a base64 PNG") unless value.is_a?(String)
      data = begin
        value.delete_prefix("data:image/png;base64,").unpack1("m0") # strict base64
      rescue ArgumentError
        ReviewNotes.invalid!("#{name} isn't base64")
      end
      ReviewNotes.too_large!(413, "#{name} is over #{CAPS["image_bytes"]} bytes") if data.bytesize > CAPS.fetch("image_bytes")
      ReviewNotes.invalid!("#{name} isn't a PNG") unless data.start_with?(PNG_SIGNATURE) && data.byteslice(12, 4) == "IHDR"
      data
    end
  end
end
