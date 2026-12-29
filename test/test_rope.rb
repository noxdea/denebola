# frozen_string_literal: true

require "test_helper"
require "objspace"
require "rbconfig"

class RopeTest < Minitest::Test
  def test_public_api_and_persistence
    rope = Denebola::Rope.new("hello\nworld", chunk_size: 4)
    assert_equal 11, rope.bytesize
    assert_equal 2, rope.line_count
    assert_equal "world", rope.line(1)
    assert_equal "hello", rope.byteslice(0, 5).to_s
    assert_equal "hello, there\nworld", rope.insert(5, ", there").to_s
    assert_equal "\nworld", rope.delete(0..4).to_s
    assert_equal "Xlo\nwoYd", rope.apply_edits([[0..2, "X"], [8..9, "Y"]]).to_s
    assert_equal Denebola::Point.new(1, 1), rope.point_at(7)
    assert_equal 7, rope.offset_at(Denebola::Point.new(row: 1, column: 1))
    assert_equal "hello\nworld", rope.to_s
    rope.check_invariants!
  end

  def test_all_line_breaks_across_chunk_and_edit_boundaries
    text = "a\r\nb\rc\nd\u2028e\u2029"
    rope = Denebola::Rope.new(text, chunk_size: 4)
    assert_equal ["a", "b", "c", "d", "e", ""], Array.new(rope.line_count) { |row| rope.line(row) }
    6.times do |row|
      offset = rope.line_start(row)
      assert_equal Denebola::Point.new(row, 0), rope.point_at(offset)
      assert_equal offset, rope.offset_at(Denebola::Point.new(row, 0))
    end
    split_crlf = Denebola::Rope.new("abc\r", chunk_size: 4).insert(4, "\nxyz")
    assert_equal 2, split_crlf.line_count
    assert_equal "xyz", split_crlf.line(1)
    assert_equal 5, split_crlf.line_start(1)
    assert_equal "abc\nxyz", split_crlf.delete(3...4).to_s
    split_crlf.check_invariants!
  end

  def test_unicode_bytes_points_utf16_and_grapheme_chunks
    text = "é👩‍💻e\u0301\r\n日本😀"
    rope = Denebola::Rope.new(text, chunk_size: 4)
    assert_equal text.scan(/\X/), rope.each_chunk.to_a.flat_map { |chunk| chunk.scan(/\X/) }
    offset = units = 0
    text.each_codepoint do |codepoint|
      assert_equal units, rope.utf16_offset_at(offset)
      assert_equal offset, rope.offset_at_utf16(units)
      assert_raises(RangeError) { rope.offset_at_utf16(units + 1) } if codepoint > 0xffff
      offset += codepoint.chr(Encoding::UTF_8).bytesize
      units += codepoint > 0xffff ? 2 : 1
    end
    assert_equal offset, rope.offset_at_utf16(units)
    assert_equal Denebola::Point.new(1, 2), rope.point_at(rope.bytesize - 4)
    assert_equal Denebola::Point.new(1, 4), rope.utf16_point_at(rope.bytesize)
    assert_equal rope.bytesize, rope.offset_at_utf16_point(Denebola::Point.new(1, 4))
  end

  def test_invalid_boundaries_and_ranges
    rope = Denebola::Rope.new("a😀b")
    assert_raises(RangeError) { rope.insert(2, "x") }
    assert_raises(RangeError) { rope.delete(1...3) }
    assert_raises(RangeError) { rope.byteslice(-1, 2) }
    assert_raises(RangeError) { rope.line(1) }
    assert_raises(RangeError) { rope.offset_at(Denebola::Point.new(0, 4)) }
    assert_raises(ArgumentError) { Denebola::Rope.new("\xff".b.force_encoding("UTF-8")) }
    assert_raises(ArgumentError) { rope.apply_edits([[0...3, "x"], [2...5, "y"]]) }
  end

  def test_anchors_across_insertions_deletions_and_batch_edits
    rope = Denebola::Rope.new("abcdef")
    assert_equal 2, rope.anchor(2, bias: :left).transform([[2...2, "XYZ"]]).offset
    assert_equal 5, rope.anchor(2).transform([[2...2, "XYZ"]]).offset
    assert_equal 1, rope.anchor(3, bias: :left).transform([[1...5, "X"]]).offset
    assert_equal 2, rope.anchor(3).transform([[1...5, "X"]]).offset
    assert_equal 7, rope.anchor(6).transform([[0...1, "XY"], [3...4, "Z"]]).offset
  end

  def test_batch_edit_order_and_anchor_bias_share_a_contract
    rope = Denebola::Rope.new("abcd")
    edits = [[2...2, "X"], [2...2, "Y"], [2...3, "R"]]

    assert_equal "abXYRd", rope.apply_edits(edits).to_s
    assert_equal 2, rope.anchor(2, bias: :left).transform(edits).offset
    assert_equal 5, rope.anchor(2, bias: :right).transform(edits).offset

    reversed_insertions = [[2...2, "Y"], [2...2, "X"], [2...3, "R"]]
    assert_equal "abYXRd", rope.apply_edits(reversed_insertions).to_s
    assert_equal 5, rope.anchor(2).transform(reversed_insertions).offset
  end

  def test_insert_and_replacement_at_the_same_offset_are_order_independent
    rope = Denebola::Rope.new("abcd")
    insertion = [1...1, "XY"]
    deletion = [1...3, ""]
    replacement = [1...3, "Q"]

    [[insertion, deletion], [deletion, insertion]].each do |edits|
      assert_equal "aXYd", rope.apply_edits(edits).to_s
      assert_equal 1, rope.anchor(1, bias: :left).transform(edits).offset
      assert_equal 3, rope.anchor(1, bias: :right).transform(edits).offset
    end

    [[insertion, replacement], [replacement, insertion]].each do |edits|
      assert_equal "aXYQd", rope.apply_edits(edits).to_s
      assert_equal 3, rope.anchor(2, bias: :left).transform(edits).offset
      assert_equal 4, rope.anchor(2, bias: :right).transform(edits).offset
    end
  end

  def test_random_batches_of_edits_match_a_string
    random = Random.new(7)
    pieces = ["a", "bc", "\r", "\n", "\r\n", "é", "e\u0301", "日本", "👨‍👩‍👧", " "]
    [4, 16, 64].each do |chunk_size|
      200.times do
        text = Array.new(random.rand(80)) { pieces.sample(random: random) }.join
        starts = (0..text.length).map { |index| text[0, index].bytesize }
        cuts = Array.new(2 * random.rand(1..20)) { starts.sample(random: random) }.sort
        edits = cuts.each_slice(2).map { |from, upto| [from...upto, random.rand(3).zero? ? "" : pieces.sample(random: random)] }
        expected = text.b
        edits.reverse_each { |range, replacement| expected[range] = replacement.b }
        rope = Denebola::Rope.new(text, chunk_size: chunk_size, branching: 4)
        updated = rope.apply_edits(edits)
        assert_equal expected.force_encoding(Encoding::UTF_8), updated.to_s
        assert updated.check_invariants!
        assert_equal text, rope.to_s
      end
    end
    assert_raises(RangeError) { Denebola::Rope.new("aé").apply_edits([[0...1, "b"], [2...3, ""]]) }
  end

  def test_batch_edit_order_uses_utf8_byte_offsets_and_round_trips_inverse_edits
    rope = Denebola::Rope.new("a😀b")
    edits = [[1...1, "é"], [1...1, "界"], [1...5, "🙂"]]
    assert_equal "aé界🙂b", rope.apply_edits(edits).to_s
    assert_equal 1, rope.anchor(1, bias: :left).transform(edits).offset
    assert_equal 10, rope.anchor(1, bias: :right).transform(edits).offset

    insertion = [[1...1, "日本"]]
    inverse = [[1...7, ""]]
    changed = rope.apply_edits(insertion)
    assert_equal rope.to_s, changed.apply_edits(inverse).to_s
    %i[left right].each do |bias|
      anchor = rope.anchor(1, bias: bias).transform(insertion).transform(inverse)
      assert_equal 1, anchor.offset
    end
  end

  def test_exact_equal_nonempty_ranges_remain_overlapping
    rope = Denebola::Rope.new("abcd")
    edits = [[1...3, "X"], [1...3, "Y"]]
    assert_raises(ArgumentError) { rope.apply_edits(edits) }
    assert_raises(ArgumentError) { rope.anchor(1).transform(edits) }
    assert_raises(ArgumentError) { rope.anchor(0).transform([[1...3, "X"], [2...4, "Y"]]) }

    assert_equal rope.apply_edits([[1...3, "X"]]).to_s, rope.apply_edits([[1..2, "X"]]).to_s
    %i[left right].each do |bias|
      exclusive = rope.anchor(2, bias: bias).transform([[1...3, "X"]]).offset
      assert_equal exclusive, rope.anchor(2, bias: bias).transform([[1..2, "X"]]).offset
    end
  end

  def test_anchor_normalizes_edit_text_like_rope
    rope = Denebola::Rope.new("abcd")
    utf16 = "A".encode(Encoding::UTF_16LE)
    windows = "あ".encode(Encoding::Windows_31J)

    assert_equal "aAbcd", rope.apply_edits([[1...1, utf16]]).to_s
    assert_equal 2, rope.anchor(1).transform([[1...1, utf16]]).offset
    assert_equal 3, rope.anchor(4).transform([[1...3, utf16]]).offset

    assert_equal "aあbcd", rope.apply_edits([[1...1, windows]]).to_s
    assert_equal 4, rope.anchor(1).transform([[1...1, windows]]).offset
    assert_equal 7, rope.anchor(4).transform([[1...1, windows]]).offset

    invalid = "\xff".b.force_encoding(Encoding::UTF_8)
    rope_error = assert_raises(ArgumentError) { rope.apply_edits([[1...1, invalid]]) }
    anchor_error = assert_raises(ArgumentError) { rope.anchor(1).transform([[1...1, invalid]]) }
    assert_equal rope_error.message, anchor_error.message

    rope_error = assert_raises(TypeError) { rope.apply_edits([[1...1, Object.new]]) }
    anchor_error = assert_raises(TypeError) { rope.anchor(1).transform([[1...1, Object.new]]) }
    assert_equal rope_error.message, anchor_error.message
  end

  def test_anchor_tables
    # The same edits, given out of order: "bc" becomes "XYZ", "!" goes before "e", and "g" goes away.
    edits = [[4...4, "!"], [6..6, ""], [1..2, "XYZ"]]
    left = [0, 1, 1, 1, 5, 7, 8, 8, 9]
    right = [0, 4, 4, 4, 6, 7, 8, 8, 9]
    9.times do |offset|
      assert_equal left[offset], Denebola::Anchor.new(offset, bias: :left).transform(edits).offset, "left #{offset}"
      moved = Denebola::Anchor.new(offset).transform(edits)
      assert_equal [right[offset], :right], [moved.offset, moved.bias], "right #{offset}"
    end
    assert_equal 5, Denebola::Anchor.new(5).transform([]).offset
    # An insertion after a replaced range, listed first.
    listed = [[2...2, "x"], [0...2, "y"]]
    assert_equal "yxc", Denebola::Rope.new("abc").apply_edits(listed).to_s
    assert_equal 2, Denebola::Anchor.new(2).transform(listed).offset
  end

  def test_anchor_rejects_invalid_arguments
    [-1, 1.0, nil].each { |offset| assert_raises(ArgumentError) { Denebola::Anchor.new(offset) } }
    assert_equal 0, Denebola::Anchor.new(0).offset
    assert_raises(ArgumentError) { Denebola::Anchor.new(0, bias: :middle) }
    anchor = Denebola::Anchor.new(1)
    assert_raises(TypeError) { anchor.transform([[1, "x"]]) }
    [0.0...1, 0...1.5, -1...1, 2...1].each { |range| assert_raises(ArgumentError, range.inspect) { anchor.transform([[range, "x"]]) } }
    assert_raises(ArgumentError) { anchor.transform([[0...3, "x"], [2...4, "y"]]) }
  end

  def test_points_are_checked_values
    point = Denebola::Point.new(1, 2)
    assert_equal point, Denebola::Point.new(row: 1, column: 2)
    assert_equal [1, 2], point.to_a
    assert_equal "#<Denebola::Point row=1 column=2>", point.inspect
    assert_equal :found, { point => :found }[Denebola::Point.new(1, 2)]
    [Denebola::Point.new(1, 3), Denebola::Point.new(0, 2), [1, 2], nil].each { |other| refute_equal point, other }
    [[-1, 0], [0, -1], [1.0, 0], [0, 1.0], [nil, 0]].each { |values| assert_raises(ArgumentError) { Denebola::Point.new(*values) } }
  end

  def test_text_summaries_are_values
    summary = Denebola::TextSummary.from_text("ab\nc")
    assert_equal :found, { summary => :found }[Denebola::TextSummary.from_text("ab\nc")]
    [Denebola::TextSummary.from_text("ab\rcd"), "ab\nc", nil].each { |other| refute_equal summary, other }
  end

  def test_rejects_invalid_chunk_sizes
    [3, 4.5, nil, "8"].each { |size| assert_raises(ArgumentError) { Denebola::Rope.new("a", chunk_size: size) } }
  end

  def test_internal_edit_helpers_load_with_public_subfiles
    code = 'raise unless Denebola.const_defined?(:Edit, false)'
    assert system(RbConfig.ruby, "-Ilib", "-e", "require 'denebola/rope'; #{code}")
    assert system(RbConfig.ruby, "-Ilib", "-e",
                  "require 'denebola/anchor'; #{code}; raise unless Denebola::Anchor.new(1).transform([[1...1, 'A']]).offset == 2")
  end

  def test_empty_rope
    rope = Denebola::Rope.new
    assert_equal "", rope.line(0)
    assert_equal "x", rope.insert(0, "x").to_s
    assert_equal "", rope.byteslice(0, 0).to_s
    assert_equal Denebola::Point.new(0, 0), rope.point_at(0)
  end

  def test_grapheme_clusters_are_preserved_at_edited_chunk_boundaries
    source = Denebola::Rope.new("abcde12345678", chunk_size: 4)
    [source.insert(4, "\u0301"), source.apply_edits([[4...4, "\u0301"], [10...10, "é"]])].each do |rope|
      assert_equal rope.to_s.scan(/\X/), rope.each_chunk.flat_map { |chunk| chunk.scan(/\X/) }
      rope.check_invariants!
    end
  end

  def test_repeated_insertions_into_a_full_chunk_do_not_fragment_the_rope
    ["abcdefg\n" * 1000, "日本語\n" * 800].each do |text|
      source = Denebola::Rope.new(text)
      at = source.line_start(400)
      rope = 1000.times.reduce(source) { |edited, _| edited.insert(at, "x") }
      typed = 1000.times.reduce(source) { |edited, index| edited.insert(at + index, "x") }

      [rope, typed].each do |edited|
        assert_equal text.byteslice(0, at) + "x" * 1000 + text.byteslice(at..), edited.to_s
        assert_operator edited.each_chunk.count, :<=, source.each_chunk.count + 3
        edited.check_invariants!
      end
    end
  end

  def test_chunks_split_text_without_ascii_or_letters_at_grapheme_boundaries
    ["👩‍💻", "🇯🇵", "\u0915\u094d\u0937", "e" + "\u0301" * 40, "각", "\r\n", "あe\u0301"].each do |cluster|
      text = cluster * 60
      rope = Denebola::Rope.new(text, chunk_size: 32)
      assert_equal text.grapheme_clusters, rope.each_chunk.flat_map(&:grapheme_clusters), cluster.dump
      assert_operator rope.each_chunk.map(&:bytesize).max, :<=, [32, cluster.bytesize].max
    end
  end

  def test_a_rope_does_not_retain_its_source_string
    source = "abcdefghi\n" * 200_000 + "x" * 900
    rope = Denebola::Rope.new(source)
    chunk = rope.each_chunk.to_a.last
    dump = ObjectSpace.dump(chunk)
    refute_includes dump, '"shared":true'
    assert_equal source.bytesize, rope.bytesize
  end

  def test_character_offsets_count_codepoints_like_string_indexes
    text = "aé日😀\r\n👩‍💻e\u0301z"
    rope = Denebola::Rope.new(text, chunk_size: 4)
    offset = 0
    text.each_char.with_index do |char, index|
      assert_equal index, rope.character_offset_at(offset)
      assert_equal offset, rope.offset_at_character(index)
      offset += char.bytesize
    end
    assert_equal text.length, rope.character_offset_at(offset)
    assert_equal offset, rope.offset_at_character(text.length)
    [-1, text.length + 1, 1.0, nil].each { |invalid| assert_raises(RangeError) { rope.offset_at_character(invalid) } }
    assert_raises(RangeError) { rope.character_offset_at(2) }
  end

  def test_grapheme_offsets_step_over_whole_clusters
    text = "a👩‍💻\r\ne\u0301🇯🇵🇫🇷日"
    boundaries = text.each_grapheme_cluster.inject([0]) { |offsets, cluster| offsets << offsets.last + cluster.bytesize }
    [4, 1024].each do |chunk_size|
      rope = Denebola::Rope.new(text, chunk_size: chunk_size)
      offset = 0
      text.each_char do |char|
        assert_equal boundaries.find { |boundary| boundary > offset }, rope.next_grapheme_offset(offset)
        offset += char.bytesize
        assert_equal boundaries.reverse.find { |boundary| boundary < offset }, rope.previous_grapheme_offset(offset)
      end
      assert_nil rope.next_grapheme_offset(text.bytesize)
      assert_nil rope.previous_grapheme_offset(0)
      assert_raises(RangeError) { rope.next_grapheme_offset(2) }
    end
    assert_nil Denebola::Rope.new.next_grapheme_offset(0)
    assert_nil Denebola::Rope.new.previous_grapheme_offset(0)
  end
end
