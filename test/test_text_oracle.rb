# frozen_string_literal: true

require "test_helper"
require "tempfile"

# Compares every offset, range, row, and column of small texts with plain String operations.
class TextOracleTest < Minitest::Test
  LINE_BREAK = /\r\n|[\r\n\u2028\u2029]/
  TEXTS = [
    "", "a", "\n", "\r", "\r\n", "\r\r\n\n", "abc\r\nde", "aé日😀\r\nb\u2028\u2029c\rd\n",
    "\u007F", "ab\u07FF", "a\u07FF\u0800\uFFFF\u{10000}\u{10FFFF}", "日本語\u007F\r"
  ].freeze

  # Yields the same text as ropes with several chunk sizes, as an unedited file, and as a view with edits.
  def each_rope(text, eager: true)
    [4, 7, 1024].each { |size| yield Denebola::Rope.new(text, chunk_size: size), "Rope, chunk_size #{size}" } if eager
    [4, 7, 1024].each do |size|
      with_file(text) do |path|
        lazy = Denebola::LazyRope.open(path, chunk_size: size, cache_chunks: 1)
        yield lazy, "LazyRope, chunk_size #{size}"
      ensure
        lazy&.close
      end
      with_file("<#{text}>") do |path|
        lazy = Denebola::LazyRope.open(path, chunk_size: size)
        yield lazy.delete(0...1).delete(text.bytesize..), "trimmed LazyRope, chunk_size #{size}"
        half = text[0, text.length / 2]
        yield lazy.replace(0..., "").insert(0, text[half.length..]).insert(0, half), "rewritten LazyRope, chunk_size #{size}"
      ensure
        lazy&.close
      end
    end
  end

  def with_file(text)
    Tempfile.create("denebola-oracle") do |file|
      file.binmode
      file.write(text)
      file.flush
      yield file.path
    end
  end

  def boundaries(text) = text.each_char.inject([0]) { |offsets, char| offsets << offsets.last + char.bytesize }
  def utf16(text) = text.encode(Encoding::UTF_16LE).bytesize / 2

  def test_offsets_of_every_kind_match_string
    TEXTS.each do |text|
      offsets = boundaries(text)
      each_rope(text) do |rope, label|
        assert_equal [text, text.bytesize, text.length, text.length, utf16(text), text.empty?],
          [rope.to_s, rope.bytesize, rope.length, rope.size, rope.utf16_length, rope.empty?], label
        (-1..text.bytesize + 1).each do |offset|
          note = "#{label}, #{text.inspect} at #{offset}"
          unless offsets.include?(offset)
            %i[point_at utf16_point_at utf16_offset_at character_offset_at anchor].each do |method|
              assert_raises(RangeError, "#{method}: #{note}") { rope.public_send(method, offset) }
            end
            next
          end
          before = text.byteslice(0, offset)
          split_crlf = before.end_with?("\r") && text.byteslice(offset, 1) == "\n"
          column = split_crlf ? "" : before[/[^\r\n\u2028\u2029]*\z/]
          row = before.scan(LINE_BREAK).length
          assert_equal Denebola::Point.new(row, column.length), rope.point_at(offset), note
          assert_equal Denebola::Point.new(row, utf16(column)), rope.utf16_point_at(offset), note
          assert_equal [before.length, utf16(before)], [rope.character_offset_at(offset), rope.utf16_offset_at(offset)], note
          assert_equal offset, rope.offset_at_character(before.length), note
          assert_equal offset, rope.offset_at_utf16(utf16(before)), note
          assert_equal [offset, :left], [rope.anchor(offset, bias: :left).offset, rope.anchor(offset, bias: :left).bias], note
        end
        pairs = text.each_char.inject([0]) { |units, char| units << units.last + utf16(char) }
        ((-1..utf16(text) + 1).to_a - pairs).each { |units| assert_raises(RangeError, label) { rope.offset_at_utf16(units) } }
        [-1, text.length + 1, 0.0].each { |index| assert_raises(RangeError, label) { rope.offset_at_character(index) } }
        assert_raises(RangeError, label) { rope.offset_at_utf16(0.0) }
      end
    end
  end

  def test_rows_and_columns_match_string
    TEXTS.each do |text|
      lines = text.split(LINE_BREAK, -1)
      lines = [""] if lines.empty?
      starts = [0]
      text.b.scan(/\r\n|[\r\n]|\xE2\x80[\xA8\xA9]/n) { starts << $~.end(0) }
      each_rope(text) do |rope, label|
        # Reading backwards needs rows that no earlier call has looked up.
        (0...lines.length).reverse_each do |row|
          line, start = lines[row], starts[row]
          note = "#{label}, row #{row} of #{text.inspect}"
          assert_equal [line, start], [rope.line(row), rope.line_start(row)], note
          assert_equal start + line.bytesize, rope.line_end(row), note if rope.respond_to?(:line_end)
          boundaries(line).each_with_index do |offset, column|
            assert_equal start + offset, rope.offset_at(Denebola::Point.new(row, column)), note
            units = utf16(line[0, column])
            assert_equal start + offset, rope.offset_at_utf16_point(Denebola::Point.new(row, units)), note
          end
          assert_raises(RangeError, note) { rope.offset_at(Denebola::Point.new(row, line.length + 1)) }
          assert_raises(RangeError, note) { rope.offset_at_utf16_point(Denebola::Point.new(row, utf16(line) + 1)) }
        end
        assert_equal lines.length, rope.is_a?(Denebola::Rope) ? rope.line_count : rope.line_count(exact: true), label
        [-1, lines.length, 0.0, nil].each do |row|
          %i[line line_start].each { |method| assert_raises(RangeError, "#{method}(#{row.inspect}): #{label}") { rope.public_send(method, row) } }
        end
      end
    end
  end

  def test_slices_and_edits_of_every_range_match_string
    ["", "\n", "a\r\nb", "é日\r😀z"].each do |text|
      offsets = boundaries(text)
      each_rope(text) do |rope, label|
        lazy = !rope.is_a?(Denebola::Rope)
        assert_equal text, rope.byteslice(0).to_s, label
        assert_equal text, rope.byteslice(nil..nil).to_s, label
        (-1..text.bytesize + 1).each do |start|
          (-1..text.bytesize + 1).each do |finish|
            note = "#{label}, #{start}...#{finish} of #{text.inspect}"
            if start <= finish && offsets.include?(start) && offsets.include?(finish)
              slice = text.byteslice(start...finish)
              assert_equal slice, rope.byteslice(start...finish).to_s, note
              assert_equal slice, rope.byteslice(start, finish - start).to_s, note
              assert_equal slice, rope.byteslice(start..finish - 1).to_s, note
              assert_equal text.byteslice(start..), rope.byteslice(start).to_s, note
              assert_equal text.byteslice(start..), rope.byteslice(start..).to_s, note
              assert_equal text.byteslice(0, finish), rope.byteslice(..finish - 1).to_s, note if finish.positive?
              edited = text.byteslice(0, start) + "\nß" + text.byteslice(finish..)
              result = rope.apply_edits([[start...finish, "\nß"]])
              assert_equal edited, result.to_s, note
              assert_equal edited.length, result.length, note
              next if lazy

              assert_equal edited, rope.replace(start...finish, "\nß").to_s, note
              assert_equal text.byteslice(0, start) + text.byteslice(finish..), rope.delete(start...finish).to_s, note
            else
              assert_raises(RangeError, note) { rope.byteslice(start...finish) }
              assert_raises(RangeError, note) { rope.byteslice(start, finish - start) }
              assert_raises(RangeError, note) { rope.replace(start...finish, "x") }
              assert_raises(RangeError, note) { rope.apply_edits([[start...finish, "x"]]) }
            end
          end
        end
        assert_equal text, rope.to_s, "#{label}: a refused edit changes nothing"
      end
    end
  end

  def test_rejects_values_that_are_not_offsets_ranges_or_text
    each_rope("abc") do |rope, label|
      [nil, 1.0, "1"].each do |offset|
        assert_raises(RangeError, label) { rope.point_at(offset) }
        assert_raises(RangeError, label) { rope.anchor(offset) }
      end
      assert_raises(RangeError, label) { rope.replace(0.0...1, "x") }
      assert_raises(RangeError, label) { rope.replace(0...1.5, "x") }
      [1, nil, [0, 1]].each do |range|
        assert_raises(TypeError, label) { rope.replace(range, "x") }
        assert_raises(TypeError, label) { rope.apply_edits([[range, "x"]]) }
      end
      assert_raises(TypeError, label) { rope.insert(0, nil) }
      assert_raises(TypeError, label) { rope.apply_edits([[0...0, :x]]) }
      assert_raises(ArgumentError, label) { rope.insert(0, "\xFF") }
      assert_raises(ArgumentError, label) { rope.apply_edits([[0...0, "\xFF"]]) }
      assert_raises(ArgumentError, label) { rope.apply_edits([[0...2, "x"], [1...3, "y"]]) }
      assert_same rope, rope.apply_edits([]), label
      assert_equal "日abc", rope.insert(0, "日".encode(Encoding::UTF_16LE)).to_s, label
    end
  end

  def test_split_at_keeps_both_sides
    TEXTS.each do |text|
      [4, 7, 1024].each do |size|
        rope = Denebola::Rope.new(text, chunk_size: size)
        boundaries(text).each do |offset|
          left, right = rope.split_at(offset)
          assert_equal [text.byteslice(0, offset), text.byteslice(offset..)], [left.to_s, right.to_s]
          [left, right].each do |part|
            assert_equal size, part.chunk_size
            assert part.check_invariants!
          end
          assert_equal text, rope.to_s
        end
        ((-1..text.bytesize + 1).to_a - boundaries(text)).each { |offset| assert_raises(RangeError) { rope.split_at(offset) } }
      end
    end
  end

  def test_chunks_are_frozen_and_enumerable
    each_rope("a日\r\n😀b" * 3) do |rope, label|
      parts = []
      assert_same rope, rope.each_chunk { |chunk| parts << chunk }, label
      assert_equal parts, rope.each_chunk.to_a, label
      assert_equal rope.to_s, parts.join, label
      assert_empty rope.delete(0..).each_chunk.to_a, label
      assert parts.all?(&:valid_encoding?), label
    end
    rope = Denebola::Rope.new("abc")
    assert_empty rope.byteslice(1, 0).each_chunk.to_a
    assert rope.each_chunk.all?(&:frozen?)
  end

  def test_grapheme_clusters_stay_whole_wherever_chunks_and_edits_end
    clusters = ["\r\n", "e\u0301", "👩‍💻", "🇯🇵🇫🇷"]
    clusters.product((0..5).to_a) do |cluster, shift|
      assert_clusters(Denebola::Rope.new("abcdefgh"[0, shift] + cluster + "ijklmnop" + cluster + "q", chunk_size: 4))
    end

    random = Random.new(5)
    parts = clusters.flat_map(&:chars) + ["a", "日"]
    40.times do
      rope = Denebola::Rope.new(Array.new(30) { parts.sample(random: random) }.join, chunk_size: 8)
      10.times do
        text = rope.to_s
        starts = Array.new(2) { random.rand(text.length) }.uniq.sort
        edits = starts.map do |index|
          start = text[0, index].bytesize
          [start...start + (random.rand(2) * text[index].bytesize), parts.sample(random: random)]
        end
        expected = edits.reverse.inject(text) do |result, (range, part)|
          result.byteslice(0, range.begin) + part + result.byteslice(range.end..)
        end
        rope = rope.apply_edits(edits)
        assert_equal expected, rope.to_s
        assert_clusters(rope)
      end
    end
  end

  def assert_clusters(rope)
    expected = rope.to_s.each_grapheme_cluster.inject([0]) { |offsets, cluster| offsets << offsets.last + cluster.bytesize }
    actual = [0]
    while (following = rope.next_grapheme_offset(actual.last))
      actual << following
    end
    assert_equal expected, actual, rope.to_s.inspect
    assert rope.check_invariants!
  end

  def test_line_windows_show_whole_characters_from_any_offset
    lines = ["aé日😀z", "", "\u07FF\u0800"]
    each_rope(lines.join("\r\n"), eager: false) do |rope, label|
      lines.each_with_index do |line, row|
        offsets = boundaries(line)
        (-2..line.bytesize + 2).each do |from|
          start = offsets.reverse.find { |offset| offset <= from.clamp(0, line.bytesize) }
          (0..line.bytesize + 1).each do |bytes|
            finish = offsets.reverse.find { |offset| offset <= start + bytes }
            expected = [line.byteslice(start...finish), start]
            assert_equal expected, rope.line_window(row, from: from, max_bytes: bytes), "#{label}, row #{row}, #{from}, #{bytes}"
          end
        end
        assert_equal [line, 0], rope.line_window(row), label
      end
    end
  end
end
