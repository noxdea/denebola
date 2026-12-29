# frozen_string_literal: true

require_relative "edit"

module Denebola
  class Rope
    DEFAULT_CHUNK_SIZE = 1024
    LINE_BREAK = /\r\n|[\r\n\u2028\u2029]/
    # Neighbours of these kinds never share a grapheme cluster, so they can be split without walking the text.
    STANDALONE = "[[\\p{ASCII}\\p{Greek}\\p{Cyrillic}\\p{Han}\\p{Hiragana}\\p{Katakana}\\u3000-\\u3004\\u3008-\\u3020가-힣]&&[^\\r\\p{M}]]"
    CLUSTER_BOUNDARY = /(?<=#{STANDALONE})#{STANDALONE}/
    private_constant :STANDALONE, :CLUSTER_BOUNDARY

    class Chunk
      attr_reader :text, :summary, :line_ends
      def initialize(text)
        @text = text.frozen? ? text : text.dup.freeze
        @line_ends = []
        @summary = TextSummary.from_text(@text, line_ends: @line_ends)
        @line_ends.freeze
        freeze
      end
    end

    attr_reader :tree, :chunk_size
    protected :tree

    def initialize(text = "", chunk_size: DEFAULT_CHUNK_SIZE, branching: Tree::DEFAULT_BRANCHING, tree: nil)
      raise ArgumentError, "chunk_size must be an integer >= 4" unless chunk_size.is_a?(Integer) && chunk_size >= 4
      @chunk_size = chunk_size
      @tree = tree || Tree.new(chunks(Edit.normalize_text(text)), summary: TextSummary, branching: branching)
      freeze
    end

    def summary = tree.summary
    def bytesize = summary.bytesize
    def length = summary.length
    alias size length
    def utf16_length = summary.utf16_length
    def line_count = summary.break_count + 1
    def empty? = bytesize.zero?

    def each_chunk
      return enum_for(__method__) unless block_given?
      tree.each { |chunk| yield chunk.text }
      self
    end

    def to_s
      text = String.new(capacity: bytesize, encoding: Encoding::UTF_8)
      each_chunk { |chunk| text << chunk }
      text
    end

    def insert(offset, text) = replace(offset...offset, text)
    def delete(range) = replace(range, "")

    def replace(range, text)
      start, finish = byte_bounds(range)
      splice([[start, finish, Edit.normalize_text(text)]])
    end

    # Ranges refer to the original snapshot. Adjacent edits are allowed; overlaps are rejected.
    def apply_edits(edits)
      normalized = Edit.sort(edits.map { |range, text| [*byte_bounds(range), Edit.normalize_text(text)] })
      previous = 0
      normalized.each do |start, finish, _|
        raise ArgumentError, "overlapping edits" if start < previous
        previous = finish
      end
      normalized.empty? ? self : splice(normalized)
    end

    def byteslice(offset, length = nil)
      start, finish = offset.is_a?(Range) ? byte_bounds(offset) : byte_bounds(offset...(offset + (length || bytesize - offset)))
      return self if start.zero? && finish == bytesize
      first_index, first, prefix = locate_byte_offset(start)
      last_index, last, suffix = locate_byte_offset(finish)
      return with_tree(Tree.new(summary: TextSummary, branching: tree.branching)) if finish == start
      local_start = start - prefix.bytesize
      if first_index == last_index
        return with_tree(Tree.new([Chunk.new(first.text.byteslice(local_start, finish - start))], summary: TextSummary, branching: tree.branching))
      end
      middle_start = first_index + (local_start.positive? ? 1 : 0)
      result = tree.slice(middle_start, last_index - middle_start)
      if local_start.positive?
        head = Chunk.new(first.text.byteslice(local_start, first.text.bytesize - local_start))
        result = Tree.new([head], summary: TextSummary, branching: tree.branching).append(result)
      end
      local_finish = finish - suffix.bytesize
      result = result.push(Chunk.new(last.text.byteslice(0, local_finish))) if local_finish.positive?
      with_tree(result)
    end

    def split_at(offset)
      index, chunk, prefix = locate_byte_offset(offset)
      return [self, with_tree(Tree.new(summary: TextSummary, branching: tree.branching))] unless chunk
      left, right = tree.split_at(index)
      local = offset - prefix.bytesize
      if local.positive?
        left = left.push(Chunk.new(chunk.text.byteslice(0, local)))
        right = right.replace_at(0, [Chunk.new(chunk.text.byteslice(local, chunk.text.bytesize - local))])
      end
      [with_tree(left), with_tree(right)]
    end

    def line(row)
      _, chunk, prefix, local = line_location(row)
      return "" unless chunk
      next_end = chunk.line_ends.bsearch { |ending| ending > local }
      if next_end && !(chunk.text.getbyte(next_end - 1) == 13 && next_end == chunk.text.bytesize)
        return chunk.text.byteslice(local, next_end - local).sub(/(?:\r\n|[\r\n\u2028\u2029])\z/, "")
      end
      start = prefix.bytesize + local
      finish = row + 1 < line_count ? line_start(row + 1) : bytesize
      text = read_bytes(start, finish - start)
      text.sub(/(?:\r\n|[\r\n\u2028\u2029])\z/, "")
    end

    def line_start(row)
      _, _, prefix, local = line_location(row)
      prefix.bytesize + local
    end

    private def line_location(row)
      raise RangeError, "line out of bounds" unless row.is_a?(Integer) && row.between?(0, line_count - 1)
      return [0, tree[0], TextSummary.zero, 0] if row.zero?
      index, chunk, prefix = tree.locate(row, :break_count, bias: :left)
      local_row = row - prefix.break_count - 1
      local_row += 1 if prefix.ends_with_cr? && chunk.summary.starts_with_lf?
      local = chunk.line_ends.fetch(local_row)
      if local == chunk.text.bytesize
        previous = chunk.text.getbyte(local - 1)
        prefix += chunk.summary
        index += 1
        chunk = tree[index]
        local = previous == 13 && chunk&.text&.start_with?("\n") ? 1 : 0
      end
      [index, chunk, prefix, local]
    end

    # Columns count Unicode codepoints, not bytes, graphemes, or UTF-16 code units.
    def point_at(byte_offset)
      total = summary_before(byte_offset)
      Point.new(total.break_count, total.last_line_length)
    end

    def offset_at(point)
      _, chunk, prefix, local = line_location(point.row)
      start = prefix.bytesize + local
      ending = chunk&.line_ends&.bsearch { |finish| finish > local }
      text = ending ? chunk.text.byteslice(local, ending - local).sub(/(?:\r\n|[\r\n\u2028\u2029])\z/, "") : line(point.row)
      raise RangeError, "column out of bounds" unless point.column.between?(0, text.length)
      start + text[0, point.column].bytesize
    end

    # Character offsets count Unicode codepoints, like #length and String indexes.
    def character_offset_at(byte_offset) = summary_before(byte_offset).length

    def offset_at_character(character_offset)
      raise RangeError, "character offset out of bounds" unless character_offset.is_a?(Integer) && character_offset.between?(0, length)
      _, chunk, prefix = tree.locate(character_offset, :length)
      return bytesize unless chunk
      prefix.bytesize + chunk.text[0, character_offset - prefix.length].bytesize
    end

    # The end of the grapheme cluster containing byte_offset, or nil at the end of the text.
    def next_grapheme_offset(byte_offset)
      _, chunk, prefix = locate_byte_offset(byte_offset)
      return nil unless chunk
      position = prefix.bytesize
      chunk.text.each_grapheme_cluster do |cluster|
        position += cluster.bytesize
        return position if position > byte_offset
      end
    end

    # The nearest grapheme cluster boundary before byte_offset, or nil at the start of the text.
    def previous_grapheme_offset(byte_offset)
      index, chunk, prefix = locate_byte_offset(byte_offset)
      return nil if byte_offset.zero?
      if byte_offset == prefix.bytesize
        chunk = tree[index - 1]
        prefix = tree.prefix_summary(index - 1)
      end
      position = prefix.bytesize
      chunk.text.each_grapheme_cluster do |cluster|
        return position if position + cluster.bytesize >= byte_offset
        position += cluster.bytesize
      end
    end

    def utf16_offset_at(byte_offset) = summary_before(byte_offset).utf16_length

    def offset_at_utf16(utf16_offset)
      raise RangeError, "UTF-16 offset out of bounds" unless utf16_offset.is_a?(Integer) && utf16_offset.between?(0, utf16_length)
      _, chunk, prefix = tree.locate(utf16_offset, :utf16_length)
      return bytesize unless chunk
      prefix.bytesize + Edit.utf16_prefix_bytesize(chunk.text, utf16_offset - prefix.utf16_length)
    end

    def utf16_point_at(byte_offset)
      point = point_at(byte_offset)
      column = utf16_offset_at(byte_offset) - utf16_offset_at(line_start(point.row))
      Point.new(point.row, [column, 0].max)
    end

    def offset_at_utf16_point(point)
      start = line_start(point.row)
      offset = offset_at_utf16(utf16_offset_at(start) + point.column)
      raise RangeError, "column out of bounds" if offset > start + line(point.row).bytesize
      offset
    end

    def anchor(byte_offset, bias: :right)
      locate_byte_offset(byte_offset)
      Anchor.new(byte_offset, bias: bias)
    end

    def check_invariants!
      tree.check_invariants!
      each_chunk { |text| raise "invalid UTF-8 chunk" unless text.valid_encoding? && text.frozen? }
      raise "incorrect text summary" unless summary == TextSummary.from_text(to_s)
      true
    end

    private

    def with_tree(tree) = self.class.new(chunk_size: chunk_size, tree: tree)

    # Takes sorted edits. Those that touch the same chunks are written together.
    def splice(edits)
      changes = []
      index = chunk = text = nil
      from = position = chunk_end = 0
      close = lambda do
        text << chunk.text.byteslice(position - chunk_end, chunk_end - position) if chunk && position < chunk_end
        changes << [from, [index + 1, tree.size].min, chunks(text)]
      end
      # An edit inside a flag or an emoji sequence can move the end of its cluster into the next chunks.
      extend_to = lambda do |limit|
        while chunk && limit > chunk_end && (following = tree[index + 1])
          text << chunk.text.byteslice(position - chunk_end, chunk_end - position) if position < chunk_end
          position = chunk_end
          break unless cluster_continues?(text, following.text)
          index += 1
          chunk = following
          chunk_end += chunk.text.bytesize
        end
      end
      edits.each do |start, finish, replacement|
        extend_to.call(start) if text
        if text && start <= chunk_end
          raise_if_splitting(chunk, start - chunk_end)
        else
          close.call if text
          index, chunk, prefix = locate_byte_offset(start)
          position = prefix.bytesize
          # The neighbours of an edited border may form one grapheme cluster with the new text.
          if index.positive? && start == position
            index -= 1
            chunk = tree[index]
            position -= chunk.text.bytesize
          end
          chunk_end = position + (chunk ? chunk.text.bytesize : 0)
          from = index
          text = String.new(encoding: Encoding::UTF_8)
        end
        text << chunk.text.byteslice(position - chunk_end, start - position) if start > position
        text << replacement
        position = finish
        if finish < chunk_end
          raise_if_splitting(chunk, finish - chunk_end)
        else
          index, chunk, prefix = locate_byte_offset(finish)
          chunk_end = prefix.bytesize + (chunk ? chunk.text.bytesize : 0)
        end
      end
      extend_to.call(Float::INFINITY)
      close.call
      with_tree(replace_chunks(changes))
    end

    def cluster_continues?(text, following)
      return false if text.empty? || (text[-1] + following[0]).match?(CLUSTER_BOUNDARY)
      cluster = text.grapheme_clusters.last
      (cluster + following[/\X/]).grapheme_clusters.first != cluster
    end

    # A new tree costs a summary for each chunk, and a replacement one for each entry of its path.
    def replace_chunks(changes)
      if changes.length > 1 && changes.length * 32 > tree.size
        old = tree.to_a
        kept = 0
        items = changes.each_with_object([]) do |(from, upto, values), result|
          result.concat(old[kept...from], values)
          kept = upto
        end
        return Tree.new(items.concat(old[kept..]), summary: TextSummary, branching: tree.branching)
      end
      # Working backwards keeps the indexes of the remaining changes valid.
      changes.reverse_each.reduce(tree) do |updated, (from, upto, values)|
        next updated.replace_at(from, values) if upto - from <= 1
        updated.slice(0, from).append(values).append(updated.slice(upto, updated.size - upto))
      end
    end

    # Pieces are sized evenly: filling each to chunk_size would leave a sliver behind every edit of a full chunk.
    def chunks(text)
      result = []
      offset = 0
      while (remaining = text.bytesize - offset) > chunk_size
        pieces = (remaining + chunk_size - 1) / chunk_size
        length = cluster_prefix(text, offset, (remaining + pieces - 1) / pieces)
        result << Chunk.new(text.byteslice(offset, length).freeze)
        offset += length
      end
      return result if remaining.zero?
      # A slice reaching the end of a string shares its buffer, which would retain the whole source.
      text = (String.new(capacity: remaining, encoding: Encoding::UTF_8) << text.byteslice(offset, remaining)).freeze if offset.positive?
      result << Chunk.new(text)
    end

    # Bytes of whole grapheme clusters from offset that fit in limit, or of one cluster if none fits.
    def cluster_prefix(text, offset, limit)
      if text.ascii_only?
        crlf = text.getbyte(offset + limit - 1) == 13 && text.getbyte(offset + limit) == 10
        return crlf ? limit - 1 : limit
      end
      return $~.pre_match.bytesize if complete_slice(text, offset, limit).rindex(CLUSTER_BOUNDARY)
      span = limit
      loop do
        span *= 2
        length = 0
        complete_slice(text, offset, span).each_grapheme_cluster do |cluster|
          return length if length.positive? && length + cluster.bytesize > limit
          length += cluster.bytesize
        end
        return length if offset + span >= text.bytesize
      end
    end

    def complete_slice(text, offset, length)
      length -= 1 while offset + length < text.bytesize && (text.getbyte(offset + length) & 0xc0) == 0x80
      text.byteslice(offset, length)
    end

    def byte_bounds(range)
      raise TypeError, "expected a Range of byte offsets" unless range.is_a?(Range)
      start = range.begin || 0
      finish = range.end.nil? ? bytesize : range.end + (range.exclude_end? ? 0 : 1)
      unless start.is_a?(Integer) && finish.is_a?(Integer) && start >= 0 && finish >= start && finish <= bytesize
        raise RangeError, "byte range out of bounds"
      end
      [start, finish]
    end

    def locate_byte_offset(offset)
      raise RangeError, "byte offset out of bounds" unless offset.is_a?(Integer) && offset.between?(0, bytesize)
      result = tree.locate(offset, :bytesize)
      chunk = result[1]
      raise_if_splitting(chunk, offset - result[2].bytesize)
      result
    end

    def raise_if_splitting(chunk, local)
      byte = chunk&.text&.getbyte(local)
      raise RangeError, "byte offset splits a UTF-8 character" if byte && (byte & 0xc0) == 0x80
    end

    def summary_before(offset)
      _, chunk, prefix = locate_byte_offset(offset)
      chunk ? prefix + TextSummary.from_text(chunk.text.byteslice(0, offset - prefix.bytesize)) : prefix
    end

    def read_bytes(offset, length)
      return "" if length.zero?
      index, chunk, prefix = locate_byte_offset(offset)
      local = offset - prefix.bytesize
      return chunk.text.byteslice(local, length) if local + length <= chunk.text.bytesize
      text = String.new(capacity: length, encoding: Encoding::UTF_8)
      while chunk && text.bytesize < length
        text << chunk.text.byteslice(local, [length - text.bytesize, chunk.text.bytesize - local].min)
        local = 0
        index += 1
        chunk = tree[index]
      end
      text
    end
  end
end
