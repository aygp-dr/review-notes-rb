# frozen_string_literal: true

module ReviewNotes
  # N9: the last captures served (R3), kept in memory by the capture request's
  # trace, so a note on that trace gets the image the reviewer drew on.
  class Pins
    Pin = Struct.new(:trace_id, :about_trace, :params, :image, :source)

    def initialize(limit = PIN_LIMIT)
      @limit = limit
      @pins = []
      @mutex = Mutex.new
    end

    def add(trace_id, about_trace, params, image, source)
      @mutex.synchronize do
        @pins.reject! { |pin| pin.trace_id == trace_id }
        @pins.push(Pin.new(trace_id, about_trace, params, image, source))
        @pins.shift while @pins.size > @limit
      end
    end

    # A note uses a pin only when its about_trace and pixmap match the capture's.
    def find(trace_id, about_trace, params)
      @mutex.synchronize do
        @pins.find { |pin| pin.trace_id == trace_id && pin.about_trace == about_trace && pin.params == params }
      end
    end
  end
end
