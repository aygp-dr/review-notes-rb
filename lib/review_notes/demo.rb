# frozen_string_literal: true

require "zlib"

module ReviewNotes
  # The app behind the bundled server: one page that loads the overlay, and a
  # pixmap provider that draws a plain image. Enough for the gate and a look.
  module Demo
    PAGE = <<~HTML
      <!doctype html>
      <html><head><meta charset="utf-8"><title>review notes demo</title></head>
      <body><h1>Review notes demo</h1><button id="save">Save</button>
      <script src="/review-notes.js" defer></script></body></html>
    HTML

    def self.call(env)
      return [404, { "content-type" => "text/plain" }, ["not found\n"]] unless env["PATH_INFO"] == "/"

      [200, { "content-type" => "text/html; charset=utf-8" }, [PAGE]]
    end

    # R3: always the newest screen, never proven to be a given trace's.
    def self.capture(_trace, _params) = [IMAGE, "latest"]

    def self.png(width, height)
      chunk = ->(kind, data) { [data.bytesize].pack("N") + kind + data + [Zlib.crc32(kind + data)].pack("N") }
      rows = ("\0".b + ("\xF0\xF0\xF0".b * width)) * height
      "\x89PNG\r\n\x1a\n".b + chunk.("IHDR", [width, height, 8, 2, 0, 0, 0].pack("NNCCCCC")) +
        chunk.("IDAT", Zlib::Deflate.deflate(rows)) + chunk.("IEND", "".b)
    end

    IMAGE = png(4, 3)
  end
end
