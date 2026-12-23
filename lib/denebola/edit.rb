# frozen_string_literal: true

module Denebola
  module Edit
    SEPARATORS = /\xE2\x80[\xA8\xA9]/n
    LINE_BREAK = /\r\n|[\r\n]|\xE2\x80[\xA8\xA9]/n
    SUPPLEMENTARY = "\xF0-\xF4".b.freeze

    def self.sort(edits)
      edits.each_with_index.sort_by { |edit, index| [edit[0], edit[1], index] }.map!(&:first)
    end

    def self.normalize_text(text)
      raise TypeError, "text must be a String" unless text.is_a?(String)
      string = text.encoding == Encoding::UTF_8 ? text : text.encode(Encoding::UTF_8)
      raise ArgumentError, "text must be valid UTF-8" unless string.valid_encoding?
      string
    end

    # Yields the byte range of each line break. Takes binary (or ASCII) text, whose offsets need no character counting.
    def self.each_line_break(bytes, start = 0)
      if bytes.include?("\r") || (!bytes.ascii_only? && bytes.match?(SEPARATORS))
        while bytes.index(LINE_BREAK, start)
          first, start = $~.offset(0)
          yield first, start
        end
      else
        while (first = bytes.index("\n", start))
          yield first, start = first + 1
        end
      end
    end

    def self.utf16_length(text)
      text.ascii_only? ? text.bytesize : text.length + text.b.count(SUPPLEMENTARY)
    end

    # UTF-8 bytes covering the first units UTF-16 code units of text.
    def self.utf16_prefix_bytesize(text, units)
      return units if text.ascii_only?
      prefix = text.encode(Encoding::UTF_16LE).byteslice(0, units * 2)
      raise RangeError, "UTF-16 offset splits a surrogate pair" unless prefix.valid_encoding?
      prefix.encode(Encoding::UTF_8).bytesize
    end
  end
  private_constant :Edit
end
