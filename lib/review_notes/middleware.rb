# frozen_string_literal: true

module ReviewNotes
  # Rack middleware: everything under the base (default /api/feedback), plus the
  # overlay script. Off unless the app's own configuration says enabled: true.
  #
  #   use ReviewNotes::Middleware, enabled: true, app_name: "shop", owner: "checkout-agent"
  class Middleware
    OVERLAY = File.expand_path("../../overlay/review-notes.js", __dir__)

    attr_reader :config, :store, :registry, :identity, :pins, :refusal_cap

    def initialize(app, **options)
      @app = app
      @config = Config.new(**options)
      start if @config.enabled
    end

    def call(env)
      path = env["PATH_INFO"].to_s
      return overlay if @config.enabled && path == @config.overlay_path && env["REQUEST_METHOD"] == "GET"
      return @app.call(env) unless path == @config.base || path.start_with?("#{@config.base}/")
      return off unless @config.enabled # E2: whatever the method, path, Host or Origin

      Exchange.new(env, self).respond
    end

    # T: the app's span writer if it gave one, otherwise traces.jsonl. A span
    # that can't be written never changes the answer.
    def write_span(span)
      @config.span_writer ? @config.span_writer.call(span) : @store.append(@store.traces_path, span)
    rescue StandardError
      nil
    end

    private

    # The claim's identity (R1) and the main data dir (A2) are worked out once,
    # when the server starts; identity's operator is read per claim.
    def start
      @store = Store.create(@config.data_dir)
      @pins = Pins.new(@store) # N9: in the data dir, shared by every process serving it
      main = @config.main_data_dir
      @registry = Registry.new(@store, main && Store.new(main))
      @identity = @config.claim_identity
      @refusal_cap = RefusalCap.new # T4: this process's windows
      claim_owner
    end

    # A9: the owner is registered, unless it already is, and named in owner.json.
    def claim_owner
      owner_file = @store.path("owner.json")
      return FileUtils.rm_f(owner_file) unless @config.owner

      @store.register(@config.owner) unless File.exist?(@store.path("agents", "#{@config.owner}.json"))
      @store.locked { @store.write_atomically(owner_file, { "owner" => @config.owner, "time" => ReviewNotes.now }) }
    end

    # E2: a new Array, headers Hash and body each time, since middleware above
    # this one may change any of them (Rack's SPEC allows it).
    def off
      [204, { "cache-control" => "no-store" }, []]
    end

    def overlay
      [200, { "content-type" => "text/javascript; charset=utf-8", "cache-control" => "no-store" }, [File.read(OVERLAY)]]
    end
  end

  # One request under the base while review notes are on: the guard (W), then
  # the route (R), leaving one span (T).
  class Exchange
    LOOPBACK = %w[127.0.0.1 localhost [::1]].freeze

    def initialize(env, middleware)
      @env = env
      @middleware = middleware
      @config = middleware.config
      @store = middleware.store
      @registry = middleware.registry
      @method = env["REQUEST_METHOD"]
      @route = env["PATH_INFO"].delete_prefix(@config.base)
      @query = query_pairs(env["QUERY_STRING"].to_s)
      @runner = {}
      @span = Span.new(name: span_name, trace_id: Trace.new_trace_id, parent_span_id: nil,
                       service: @config.service_name)
    end

    def respond
      check_host
      check_origin
      adopt_context # T3: a request W1 or W2 refuses chooses neither its trace nor its runner
      check_media_type if @method == "POST"
      finish(*dispatch)
    rescue Refusal => refusal
      @span.attributes["#{prefix}.feedback.problem"] = refusal.problem
      finish(refusal.status, { "error" => { "message" => refusal.message } })
    rescue StandardError
      @span.attributes["#{prefix}.feedback.problem"] = "internal"
      finish(500, { "error" => { "message" => "review notes can't be read or written" } })
    end

    private

    def prefix = @config.prefix

    # R5: which route this is, whatever the method.
    def route_kind
      case @route
      when "" then :root
      when "/capture" then :capture
      when %r{\A/[^/]+\z} then :id
      when %r{\A/[^/]+/route\z} then :route
      else :unknown
      end
    end

    def span_name
      case [route_kind, @method]
      in [:root, "POST"] then SPAN_NAMES["note"]
      in [:root, _] then @query.any? { |key, _| key == "path" } ? SPAN_NAMES["read"] : SPAN_NAMES["claim"]
      in [:capture, _] then SPAN_NAMES["capture"]
      in [:id, _] then SPAN_NAMES["status"]
      in [:route, _] then Routes::SPAN_NAME
      else SPAN_NAMES["claim"]
      end
    end

    # T2: the route template, so an id is never in it.
    def template
      { capture: "#{@config.base}/capture", id: "#{@config.base}/{id}",
        route: "#{@config.base}/{id}/route" }.fetch(route_kind, @config.base)
    end

    def dispatch
      case [route_kind, @method]
      in [:root, "GET"] then @query.any? { |key, _| key == "path" } ? read : claim
      in [:root, "POST"] then file_note
      in [:capture, "GET"] then capture
      in [:id, "POST"] then set_status
      in [:route, "POST"] then route_note
      in [:unknown, _] then raise Refusal.new(404, "not-found", "no such route")
      else raise Refusal.new(405, "method", "method not allowed")
      end
    end

    # --- W

    def check_host
      host = @env["HTTP_HOST"].to_s.downcase
      name = host.start_with?("[") ? host[/\A\[[^\]]*\]/] : host.split(":", 2).first
      port = host.delete_prefix(name.to_s)
      allowed = name && (LOOPBACK.include?(name) || @config.hosts.include?(name)) && port.match?(/\A(:\d{1,5})?\z/)
      raise Refusal.new(421, "host", "this server only answers on loopback") unless allowed
    end

    def check_origin
      host = @env["HTTP_HOST"].to_s.downcase
      origin = @env["HTTP_ORIGIN"]
      site = @env["HTTP_SEC_FETCH_SITE"]
      foreign = origin && !["http://#{host}", "https://#{host}"].include?(origin.downcase)
      cross_site = site && !%w[same-origin none].include?(site.downcase)
      raise Refusal.new(403, "origin", "only this app's own pages may write") if foreign || cross_site
    end

    def check_media_type
      type = @env["CONTENT_TYPE"].to_s.split(";", 2).first.to_s.strip.downcase
      raise Refusal.new(415, "content-type", "a POST is application/json") unless type == "application/json"
    end

    def adopt_context
      trace_id, parent = Trace.parse(@env["HTTP_TRACEPARENT"])
      @span.continue(trace_id, parent) if trace_id
      @runner = Trace.runner(@env["HTTP_BAGGAGE"], prefix)
    end

    # --- routes

    # R1
    def claim
      claim = { "spec" => SPEC_VERSION, "prefix" => prefix, "targets" => @config.pixmap ? TARGETS : ["dom"],
                "caps" => CAPS,
                "agents" => @registry.registrations.first.map { |each| { "agent" => each.agent, "features" => each.features } } }
      claim["owner"] = @config.owner if @config.owner
      claim["where"] = @config.where_claim
      claim["identity"] = claim_identity if @middleware.identity
      [200, claim]
    end

    # R1: the identity worked out at start, with the operator read now.
    def claim_identity
      operator = @config.operator
      operator ? @middleware.identity.merge("operator" => operator) : @middleware.identity
    end

    # V1, after V6's guard. The span holds no query, path or text (V7).
    def read
      paths = @query.select { |key, _| key == "path" }.map(&:last)
      ReviewNotes.invalid!("path is one route, as N2 says") unless paths.size == 1 && ReviewNotes.route_path?(paths.first)

      [200, Reading.answer(@store, paths.first, all: @query.include?(%w[all 1]))]
    end

    # R2, N, A
    def file_note
      note = NoteParser.new(@config).parse(read_json(CAPS.fetch("body_bytes")))
      note_id = ReviewNotes.new_note_id
      base_image, capture = note["target"] == "pixmap" ? pixmap_base(note) : [note["base_image"], nil]
      record = note_record(note_id, note, capture, save_images(note_id, base_image, note["image"]))
      delivered, failed = @store.locked do
        registrations = @registry.registrations.first
        record["for"], agents = Delivery.route(note["for"], note.fetch("flags_overridden", []), registrations, @config.owner)
        outcome = Delivery.deliver(@registry, agents, registrations, record.except("delivered"))
        record["delivered"] = outcome.first
        @store.append(@store.feedback_path, record)
        outcome
      end
      describe_note(record, failed ? "failed" : (delivered.empty? ? "unrouted" : "delivered"))
      [201, { "id" => note_id, "trace_id" => @span.trace_id, "delivered" => delivered }]
    end

    # N8, in the table's order. Absent keys are absent, never null, but build.sha.
    def note_record(note_id, note, capture, images)
      record = { "record" => "note", "id" => note_id, "time" => ReviewNotes.now, "trace_id" => @span.trace_id,
                 "status" => "open", "untrusted" => true }
      record.merge!(note.slice("kind", "target", "path", "text", "strokes"))
      record.merge!("for" => {}, "delivered" => [], "build" => { "sha" => @config.build_sha })
      record["page_build"] = note["page_build"] if note["page_build"] && note["page_build"] != @config.build_sha
      record.merge!(note.slice("selector", "rect", "snapshot", "pixmap", "about_trace",
                               "flags", "flags_overridden", "flags_source"))
      record["capture"] = capture if capture
      record["driver"] = @runner.fetch("driver", "unknown")
      record.merge!(@runner.slice("run", "agent"))
      record["images"] = images unless images.empty?
      record["ran"] = { "server" => @config.build_sha || "unknown", "page" => "unknown" }.merge(note.fetch("ran", {}))
      record["where"] = note["where"] if note["where"]
      record
    end

    def describe_note(record, delivery)
      attributes = @span.attributes
      %w[id kind target path about_trace].each do |key|
        attributes["#{prefix}.feedback.#{key}"] = record[key] if record[key]
      end
      attributes["#{prefix}.feedback.delivery"] = delivery
    end

    # N9: a pinned capture on this trace, else what the provider returns now.
    def pixmap_base(note)
      params = note.fetch("pixmap", {})
      pin = @middleware.pins.find(@span.trace_id, note["about_trace"], params)
      return [pin.image, pin.source] if pin

      image, source = @config.pixmap.call(note["about_trace"], params)
      return [nil, "none"] unless image

      [image, source == "trace" && note["about_trace"] ? "trace" : "now"]
    end

    # N9: only a server-made id is ever part of a file name.
    def save_images(note_id, base_image, annotated)
      images = {}
      { "base" => [base_image, "#{note_id}.png"], "annotated" => [annotated, "#{note_id}-annotated.png"] }.each do |key, (data, name)|
        next unless data

        images[key] = @store.path("feedback", name)
        File.binwrite(images[key], data)
      end
      images
    end

    # R3
    def capture
      traces = @query.select { |key, _| key == "trace" }
      about = traces.size == 1 ? traces.first.last : nil
      ReviewNotes.invalid!("trace is 32 lower-case hex digits, not all zero") unless about.is_a?(String) && TRACE_ID.match?(about)

      params = (@query - traces).to_h
      valid = params.size == @query.size - traces.size && params.size <= CAPS.fetch("params") &&
              params.all? { |key, value| key && value && FLAG.match?(key) && FLAG.match?(value) }
      ReviewNotes.invalid!("at most #{CAPS["params"]} capture parameters") unless valid

      @span.attributes["#{prefix}.feedback.about_trace"] = about
      @span.attributes["#{prefix}.feedback.capture"] = "none"
      image, source = @config.pixmap&.call(about, params)
      raise Refusal.new(404, "not-found", "no capture") unless image

      source = "latest" unless source == "trace"
      @middleware.pins.add(@span.trace_id, about, params, image, source)
      @span.attributes["#{prefix}.feedback.capture"] = source
      [200, image, { "content-type" => "image/png", "x-capture-source" => source }]
    end

    # R4, S
    def set_status
      note_id = @route.delete_prefix("/")
      raise Refusal.new(404, "not-found", "no note with that id") unless ID.match?(note_id)

      request = Statuses.parse(read_json(CAPS.fetch("status_bytes")))
      @span.attributes["#{prefix}.feedback.id"] = note_id
      @span.attributes["#{prefix}.feedback.status"] = request["status"]
      [200, Statuses.append(@registry, note_id, request, trace_id: @span.trace_id, runner: @runner)]
    end

    # R6, S5: W has been applied as for any route (respond).
    def route_note
      note_id = @route.delete_prefix("/").delete_suffix("/route")
      raise Refusal.new(404, "not-found", "no note with that id") unless ID.match?(note_id)

      @span.attributes["#{prefix}.feedback.id"] = note_id
      agent = Routes.parse(read_json(CAPS.fetch("status_bytes")))
      @span.attributes["#{prefix}.feedback.route"] = agent
      record, failed = Routes.append(@registry, note_id, agent, trace_id: @span.trace_id, runner: @runner)
      @span.attributes["#{prefix}.feedback.delivery"] = failed ? "failed" : "delivered"
      [200, record]
    end

    # --- the body and the answer

    # C2: the limit holds while reading; a body over it is never read in full.
    def read_json(limit)
      declared = @env["CONTENT_LENGTH"].to_s
      ReviewNotes.too_large!(413, "the body is over #{limit} bytes") if declared.match?(/\A\d+\z/) && declared.to_i > limit

      data = (@env["rack.input"]&.read(limit + 1)).to_s
      ReviewNotes.too_large!(413, "the body is over #{limit} bytes") if data.bytesize > limit

      data = data.dup.force_encoding(Encoding::UTF_8)
      raise Refusal.new(400, "json", "the body isn't UTF-8") unless data.valid_encoding?

      JSON.parse(data)
    rescue JSON::ParserError
      raise Refusal.new(400, "json", "the body isn't JSON")
    end

    def query_pairs(query)
      query.split("&").reject(&:empty?).map do |pair|
        key, value = pair.split("=", 2)
        [ReviewNotes.unescape(key), value && ReviewNotes.unescape(value)]
      end
    end

    def finish(status, body, headers = {})
      attributes = @span.attributes
      attributes["http.request.method"] = @method
      attributes["http.response.status_code"] = status
      attributes["url.path"] = template
      attributes["#{prefix}.build.sha"] = @config.build_sha if @config.build_sha
      attributes["#{prefix}.driver"] = @runner.fetch("driver", "unknown")
      attributes["#{prefix}.run"] = @runner["run"] if @runner["run"]
      attributes["gen_ai.agent.name"] = @runner["agent"] if @runner["agent"]
      attributes.merge!(Trace.identity_attributes(@middleware.identity, prefix)) # I7: the checkout served
      dropped = @middleware.refusal_cap.admit(attributes["#{prefix}.feedback.problem"]) # T4
      attributes["#{prefix}.feedback.dropped"] = dropped if dropped&.positive?
      @middleware.write_span(@span.to_h(status >= 400 ? "ERROR" : "OK")) if dropped

      headers = { "content-type" => "application/json", "cache-control" => "no-store",
                  "traceresponse" => "00-#{@span.trace_id}-#{@span.span_id}-01" }.merge(headers)
      [status, headers, [body.is_a?(String) ? body : JSON.generate(body)]]
    end
  end
end
