# frozen_string_literal: true

require "strscan"

module ReviewNotes
  # C3: a snapshot is cut to its limit first, so the pass below is bounded, and
  # then loses scripts, styles, frames, comments, on* attributes and
  # javascript: URLs. It is kept as data and never rendered.
  module Snapshot
    DROPPED = %w[script style iframe object embed].freeze
    ATTRIBUTE = /[^\s\/>=]+(?:\s*=\s*(?:"[^"]*"?|'[^']*'?|[^\s>]*))?/

    def self.clean(html)
      scanner = StringScanner.new(html[0, CAPS.fetch("snapshot")])
      kept = +""
      until scanner.eos?
        if (text = scanner.scan(/[^<]+/))
          kept << text
        elsif scanner.skip(/<!--/)
          scanner.skip_until(/-->/) || scanner.terminate
        elsif scanner.check(/<[a-zA-Z]/)
          name, tag = read_tag(scanner)
          if DROPPED.include?(name.downcase)
            # an element left unclosed by the cut runs to the end, and goes too
            scanner.skip_until(%r{</#{name}\s*>}i) || scanner.terminate unless name.casecmp?("embed")
          else
            kept << tag
          end
        else
          kept << scanner.getch
        end
      end
      kept
    end

    # One start tag, with its active attributes left out. Attributes are only
    # ever removed inside a tag, so page text such as "one =5" is kept.
    def self.read_tag(scanner)
      scanner.scan(/<([a-zA-Z][a-zA-Z0-9:-]*)/)
      name = scanner[1]
      tag = +"<#{name}"
      until scanner.eos?
        if (space = scanner.scan(/\s+/))
          tag << space
        elsif (close = scanner.scan(%r{/?>}))
          return [name, tag << close]
        elsif (attribute = scanner.scan(ATTRIBUTE))
          tag << attribute unless active?(attribute)
        else
          tag << scanner.getch
        end
      end
      [name, tag]
    end

    def self.active?(attribute)
      name, value = attribute.split("=", 2)
      name.strip.downcase.start_with?("on") || value.to_s.gsub(/[\u0000-\u0020]/, "").match?(/javascript:/i)
    end
  end
end
