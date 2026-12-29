# frozen_string_literal: true

require_relative "test_helper"
require "objspace"
require "tempfile"

class LazyRopeTest < Minitest::Test
  def with_file(text)
    Tempfile.create("denebola-lazy") do |file|
      file.binmode
      file.write(text)
      file.flush
      rope = Denebola::LazyRope.open(file.path, chunk_size: 4, cache_chunks: 2)
      yield file, rope
    ensure
      rope&.close
    end
  end

  def test_reads_pages_lazily_with_a_bounded_lru
    with_file("abcdefghijklmnop") do |_file, rope|
      assert rope.lazy?
      assert_equal 16, rope.bytesize
      assert_equal "abcd", rope.byteslice(0, 4).to_s
      assert_equal "ijkl", rope.byteslice(8, 4).to_s
      assert_operator rope.cached_bytes, :<=, 8
      assert_equal ["abcd", "efgh", "ijkl", "mnop"], rope.each_chunk.to_a
      assert_operator rope.cached_bytes, :<=, 8
    end
  end

  def test_skips_a_utf8_bom
    with_file("\xEF\xBB\xBFhello".b) do |_file, rope|
      assert_equal 5, rope.bytesize
      assert_equal "hello", rope.to_s
    end
  end

  def test_indexes_all_supported_line_endings_across_chunks
    source = "a\r\nb\rc\nd\u2028e\u2029"
    with_file(source) do |_file, rope|
      assert_operator rope.line_count, :>=, 2
      assert_equal 6, rope.line_count(exact: true)
      assert_equal ["a", "b", "c", "d", "e", ""], (0...6).map { |row| rope.line(row) }
      assert_equal [0, 3, 5, 7, 11, 15], (0...6).map { |row| rope.line_start(row) }
      assert_raises(RangeError) { rope.line(6) }
    end
  end

  def test_rejects_invalid_options
    with_file("a") do |file, _rope|
      [3, 4.5, nil, "8"].each { |size| assert_raises(ArgumentError) { Denebola::LazyRope.open(file.path, chunk_size: size) } }
      [0, -1, 1.5, nil].each { |count| assert_raises(ArgumentError) { Denebola::LazyRope.open(file.path, cache_chunks: count) } }
      assert_raises(ArgumentError) { Denebola::LazyRope.open(file.path, encoding: Encoding::UTF_16LE) }
    end
    with_file("abc") do |_file, rope|
      assert_raises(TypeError) { rope.byteslice(1.0) }
      assert_raises(TypeError) { rope.byteslice(nil, 1) }
      assert_raises(RangeError) { rope.byteslice(0, 1.0) }
    end
  end

  def test_only_a_leading_bom_is_skipped
    { "\uFEFF" => "", "\uFEFF\uFEFFa" => "\uFEFFa", "a\uFEFF" => "a\uFEFF", "日" => "日" }.each do |content, text|
      with_file(content) do |_file, rope|
        assert_equal [text, text.bytesize, text.empty?], [rope.to_s, rope.bytesize, rope.empty?]
        assert_equal text.length, rope.length
      end
    end
  end

  def test_each_question_can_be_the_first_one
    text = "abcdefgh\r\n日本😀\r\n\r\nxyz"
    eager = Denebola::Rope.new(text)
    questions = (0..3).flat_map { |row| [[:line, row], [:line_start, row]] }
    boundaries = text.each_char.inject([0]) { |offsets, char| offsets << offsets.last + char.bytesize }
    questions += boundaries.product(%i[point_at utf16_point_at utf16_offset_at character_offset_at]).map(&:reverse)
    questions += (0..text.length).map { |index| [:offset_at_character, index] }
    questions += [[:length], [:utf16_length], [:offset_at_utf16, 14], [:offset_at, Denebola::Point.new(1, 2)],
                  [:offset_at_utf16_point, Denebola::Point.new(1, 4)]]
    questions.each do |question|
      with_file(text) { |_file, rope| assert_equal eager.public_send(*question), rope.public_send(*question), question.inspect }
    end
    with_file(text) { |_file, rope| assert_equal 8, rope.line_end(0) }
    with_file(text) { |_file, rope| assert_equal ["fgh", 5], rope.line_window(0, from: 5) }
  end

  def test_estimates_lines_from_the_first_chunk
    { "abc\n" * 50 => 51, "abc\r" * 50 => 51, "abcdefgh\n" => 1, "a\nbcdefgh" => 3, "a\n" => 2, "" => 1 }.each do |text, count|
      with_file(text) { |_file, rope| assert_equal count, rope.line_count, text.inspect }
    end
  end

  def test_reports_invalid_utf8_wherever_it_is
    ["\xFF", "abcd\xFF\xFEefgh", "abc\xE3\x81", "\xF0\x9F\x98", "ab\x80\x80\x80\x80\x80cd"].each do |bytes|
      with_file(bytes.b) do |_file, rope|
        assert_raises(Denebola::Error) { rope.to_s }
        assert_raises(Denebola::Error) { rope.line_count(exact: true) }
        assert_raises(Denebola::Error) { rope.length }
      end
    end
  end

  def test_edits_after_indexing_keep_rows_right_at_every_position
    text = "ab\n\rcdef\r\n\rgh\r\r\nij\n"
    (0..text.length).each do |start|
      ["\n", "\r", "x"].product([0, 1, 9]) do |inserted, removed|
        finish = [start + removed, text.length].min
        expected = text[0, start] + inserted + text[finish..]
        with_file(text) do |_file, rope|
          rope.line_count(exact: true)
          changed = rope.apply_edits([[start...finish, inserted], [text.length...text.length, "end"]])
          assert_rows(expected + "end", changed)
          assert_rows(text, rope)
          assert_rows(expected, rope.edit(start...finish, inserted))
        end
      end
    end
  end

  def assert_rows(text, rope)
    eager = Denebola::Rope.new(text)
    assert_equal text, rope.to_s
    assert_equal (0...eager.line_count).map { |row| [eager.line_start(row), eager.line(row)] },
      (0...rope.line_count(exact: true)).map { |row| [rope.line_start(row), rope.line(row)] }, text.inspect
    assert rope.check_invariants!
  end

  def test_reads_across_inserted_text_of_many_chunks
    inserted = "0123456789日" * 400
    with_file("abcdef") do |_file, rope|
      rope.insert(3, inserted).insert(1, "").insert(5, "")
      text = "abc" + inserted + "def"
      [[0, text.bytesize], [2, 3000], [1500, 3000], [1024 + 3, 1024], [4000, 1203]].each do |start, length|
        length -= 1 until text.byteslice(start, length).valid_encoding?
        assert_equal text.byteslice(start, length), rope.byteslice(start, length).to_s
      end
      assert rope.check_invariants!
    end
  end

  def test_counts_the_bytes_that_each_view_keeps_in_memory
    with_file("abcdefghij") do |_file, rope|
      assert_equal 0, rope.cached_bytes
      rope.byteslice(0, 3)
      assert_equal 4, rope.cached_bytes
      changed = rope.apply_edits([[10...10, "!"]])
      assert_equal 0, changed.cached_bytes
      changed.byteslice(0, 3)
      assert_equal 4, changed.cached_bytes
      rope.to_s
      assert_equal 6, rope.cached_bytes
      assert_equal 4, changed.cached_bytes
    end
  end

  def test_indexed_views_notice_closing_and_replacement
    skip "Windows cannot retarget links or remove open files freely" if Gem.win_platform?
    Dir.mktmpdir("denebola-link") do |directory|
      %w[first second].each { |name| File.binwrite(File.join(directory, name), "a\nb") }
      link = File.join(directory, "link")
      File.symlink("first", link)
      rope = Denebola::LazyRope.open(link)
      assert_equal 2, rope.line_count(exact: true)
      assert_equal "b", rope.line(1)
      File.delete(link)
      assert_raises(Denebola::Error) { rope.line(1) }
      File.symlink("second", link)
      assert_raises(Denebola::Error) { rope.line(1) }
      rope.close
      assert_raises(IOError) { rope.line(1) }
    ensure
      rope&.close
    end
  end

  def test_line_ends_and_bounded_utf8_windows
    source = "\u03B1\u03B2\u03B3\u{1F600}delta\r\nx\u2028last"
    with_file(source) do |_file, rope|
      first_end = source.b.index("\r\n")
      assert_equal first_end, rope.line_end(0)
      assert_equal source.b.index("\u2028".b), rope.line_end(1)
      assert_equal source.bytesize, rope.line_end(2)

      value, offset = rope.line_window(0, from: 3, max_bytes: 5)
      assert_equal ["\u03B2\u03B3", 2], [value, offset]
      assert value.valid_encoding?
      assert_operator value.bytesize, :<=, 5
      assert_equal ["", first_end], rope.line_window(0, from: 1_000, max_bytes: 8)
      assert_equal ["", 0], rope.line_window(0, max_bytes: 0)
      assert_raises(TypeError) { rope.line_window(0, from: 1.5) }
      assert_raises(ArgumentError) { rope.line_window(0, max_bytes: -1) }
    end
  end

  def test_estimated_line_count_includes_a_cr_at_the_index_boundary
    with_file("abc\rdefgh") do |_file, rope|
      assert_operator rope.line_count, :>=, 2
      assert_equal 2, rope.line_count(exact: true)
    end
  end

  def test_byte_character_and_utf16_positions_match_rope
    source = "a😀\r\n日本\nend"
    eager = Denebola::Rope.new(source, chunk_size: 4)
    boundaries = [0]
    source.each_char { |character| boundaries << boundaries.last + character.bytesize }

    with_file(source) do |_file, lazy|
      boundaries.each do |offset|
        assert_equal eager.point_at(offset), lazy.point_at(offset), "point at byte #{offset}"
        assert_equal eager.utf16_offset_at(offset), lazy.utf16_offset_at(offset), "UTF-16 at byte #{offset}"
        assert_equal eager.utf16_point_at(offset), lazy.utf16_point_at(offset), "UTF-16 point at byte #{offset}"
        characters = eager.character_offset_at(offset)
        assert_equal characters, lazy.character_offset_at(offset), "character at byte #{offset}"
        assert_equal offset, lazy.offset_at_character(characters)
      end
      [-1, eager.length + 1, 1.0].each { |invalid| assert_raises(RangeError) { lazy.offset_at_character(invalid) } }
      (0..eager.utf16_length).each do |units|
        expected = begin
          eager.offset_at_utf16(units)
        rescue RangeError
          :invalid
        end
        if expected == :invalid
          assert_raises(RangeError) { lazy.offset_at_utf16(units) }
        else
          assert_equal expected, lazy.offset_at_utf16(units)
        end
      end
      (0...eager.line_count).each do |row|
        eager_line = eager.line(row)
        (0..eager_line.length).each do |column|
          point = Denebola::Point.new(row, column)
          assert_equal eager.offset_at(point), lazy.offset_at(point)
        end
        utf16_width = eager_line.encode(Encoding::UTF_16LE).bytesize / 2
        (0..utf16_width).each do |column|
          point = Denebola::Point.new(row, column)
          expected = begin
            eager.offset_at_utf16_point(point)
          rescue RangeError
            :invalid
          end
          if expected == :invalid
            assert_raises(RangeError) { lazy.offset_at_utf16_point(point) }
          else
            assert_equal expected, lazy.offset_at_utf16_point(point)
          end
        end
      end
    end
  end

  def test_edits_only_materialize_replaced_ranges_and_reindex_the_suffix
    source = "zero\none😀\ntwo\nthree"
    with_file(source) do |_file, rope|
      assert_equal 4, rope.line_count(exact: true)
      indexed_before = rope.instance_variable_get(:@indexed_offset)

      start = source.index("one")
      finish = start + "one😀".bytesize
      assert_same rope, rope.edit(start...finish, "ONE\nextra")
      expected = "zero\nONE\nextra\ntwo\nthree"
      assert_equal expected, rope.to_s
      assert_equal 5, rope.line_count(exact: true)
      assert_equal (0...5).map { |row| Denebola::Rope.new(expected).line(row) }, (0...5).map { |row| rope.line(row) }
      assert_operator indexed_before, :>, 0
      assert rope.check_invariants!
    end
  end

  def test_random_edits_keep_all_indexes_consistent
    random = Random.new(12_345)
    expected = "alpha\r\n😀 beta\n日本語\u2028omega"
    replacements = ["", "x", "😀", "A\nB", "\r\n", "界"]

    with_file(expected) do |_file, rope|
      100.times do
        boundaries = [0]
        expected.each_char { |character| boundaries << boundaries.last + character.bytesize }
        left_index = random.rand(boundaries.length)
        right_index = random.rand(left_index...boundaries.length)
        start = boundaries[left_index]
        finish = boundaries[right_index]
        replacement = replacements.sample(random: random)
        rope.edit(start...finish, replacement)
        expected = expected.byteslice(0, start) + replacement + expected.byteslice(finish, expected.bytesize - finish)
        eager = Denebola::Rope.new(expected, chunk_size: 4)

        assert_equal expected, rope.to_s
        assert_equal eager.bytesize, rope.bytesize
        assert_equal eager.length, rope.length
        assert_equal eager.utf16_length, rope.utf16_length
        assert_equal eager.line_count, rope.line_count(exact: true)
        expected_boundaries = [0]
        expected.each_char { |character| expected_boundaries << expected_boundaries.last + character.bytesize }
        expected_boundaries.sample([expected_boundaries.length, 4].min, random: random).each do |offset|
          assert_equal eager.point_at(offset), rope.point_at(offset)
          assert_equal eager.utf16_offset_at(offset), rope.utf16_offset_at(offset)
        end
        assert rope.check_invariants!
      end
    end
  end

  def test_insert_delete_and_materialize
    with_file("hello\nworld") do |_file, rope|
      rope.insert(5, ", Ruby").delete(0...1).replace(0...1, "H")
      assert_equal "Hllo, Ruby\nworld", rope.materialize.to_s
      assert_equal "Ruby", rope.materialize(6...10).to_s
      assert_equal 2, rope.line_count(exact: true)
    end
  end

  def test_batched_edits_return_independent_snapshots
    source = "a\u{1F600}\r\nbeta\nomega"
    with_file(source) do |_file, rope|
      changed = rope.apply_edits([
        [1...5, "\u754C"],
        [7...11, "B"],
        [12...12, "!"],
        [12...12, "?"]
      ])

      assert_equal source, rope.to_s
      assert_equal "a\u754C\r\nB\n!?omega", changed.to_s
      refute_same rope, changed

      changed.edit(0...1, "A")
      rope.edit(0...1, "z")
      assert_equal "A\u754C\r\nB\n!?omega", changed.to_s
      assert_equal "z\u{1F600}\r\nbeta\nomega", rope.to_s
      assert_raises(ArgumentError) { rope.apply_edits([[7...11, "x"], [8...8, "y"]]) }
      assert_raises(RangeError) { rope.apply_edits([[2...2, "x"]]) }
    ensure
      changed&.close
    end
  end

  def test_closing_source_or_derived_closes_the_snapshot_family
    with_file("hello") do |_file, rope|
      changed = rope.apply_edits([[0...1, "H"]])
      handle = rope.instance_variable_get(:@file)
      changed.close
      assert changed.closed?
      assert rope.closed?
      assert handle.closed?
      assert_raises(IOError) { changed.to_s }
      assert_raises(IOError) { rope.to_s }
    end

    with_file("hello") do |_file, rope|
      changed = rope.apply_edits([[0...1, "H"]])
      handle = rope.instance_variable_get(:@file)
      rope.close
      assert rope.closed?
      assert changed.closed?
      assert handle.closed?
      assert_raises(IOError) { changed.to_s }
    end
  end

  def test_repeated_snapshots_share_one_file_descriptor
    with_file("hello") do |_file, rope|
      snapshots = [rope]
      50.times { snapshots << snapshots.last.apply_edits([[0...0, "x"]]) }
      handles = snapshots.map { |snapshot| snapshot.instance_variable_get(:@file) }
      assert_equal 1, handles.map(&:object_id).uniq.length
      assert_equal "x" * 50 + "hello", snapshots.last.to_s

      snapshots.last.close
      assert handles.first.closed?
      assert snapshots.all?(&:closed?)
    ensure
      snapshots&.each(&:close)
    end
  end

  def test_retained_history_is_readable_until_the_current_snapshot_closes
    with_file("hello") do |_file, rope|
      history = [rope]
      3.times { |index| history << history.last.apply_edits([[index...index, index.to_s]]) }
      assert_equal ["hello", "0hello", "01hello", "012hello"], history.map(&:to_s)

      history.last.close
      assert history.all?(&:closed?)
      assert history.first.instance_variable_get(:@file).closed?
      history.each { |snapshot| assert_raises(IOError) { snapshot.to_s } }
    ensure
      history&.each(&:close)
    end
  end

  def test_concurrent_family_close_is_idempotent
    with_file("hello") do |_file, rope|
      history = [rope]
      9.times { history << history.last.apply_edits([[0...0, "x"]]) }
      errors = []
      lock = Mutex.new
      threads = 20.times.map do |index|
        Thread.new do
          100.times { history[index % history.length].close }
        rescue StandardError => error
          lock.synchronize { errors << error }
        end
      end
      threads.each(&:join)

      assert_empty errors
      assert history.all?(&:closed?)
      assert history.first.instance_variable_get(:@file).closed?
    ensure
      history&.each(&:close)
    end
  end

  def test_snapshot_construction_failure_leaves_the_owner_open
    with_file("hello") do |_file, rope|
      handle = rope.instance_variable_get(:@file)
      rope.define_singleton_method(:dup) { raise "copy failed" }
      begin
        assert_raises(RuntimeError) { rope.apply_edits([[0...1, "H"]]) }
      ensure
        rope.singleton_class.remove_method(:dup)
      end
      refute rope.closed?
      refute handle.closed?
      assert_equal "hello", rope.to_s
      rope.close
      assert handle.closed?
    end
  end

  def test_shared_file_allows_rename_while_snapshots_are_open
    Dir.mktmpdir("denebola-rename") do |directory|
      path = File.join(directory, "source.txt")
      moved = File.join(directory, "moved.txt")
      File.binwrite(path, "hello")
      rope = Denebola::LazyRope.open(path)
      changed = rope.apply_edits([[0...1, "H"]])

      File.rename(path, moved)
      File.rename(moved, path)
      refute rope.closed?
      refute changed.closed?
    ensure
      changed&.close
      rope&.close
    end
  end

  def test_batched_edits_keep_a_500_mib_sparse_file_lazy
    size = 500 << 20
    Tempfile.create("denebola-large-batch") do |file|
      file.binmode
      file.truncate(size)
      file.seek(size - 5)
      file.write("tail\n")
      file.flush
      rope = Denebola::LazyRope.open(file.path, chunk_size: 65_536, cache_chunks: 2)
      changed = rope.apply_edits([[0...1, "HEAD"], [(size - 5)...size, "tail\u{1F600}\n"]])

      assert_equal size, rope.bytesize
      assert_equal size + 7, changed.bytesize
      assert_equal "\0", rope.byteslice(0, 1).to_s
      assert_equal "tail\n", rope.byteslice(size - 5, 5).to_s
      assert_equal "HEAD", changed.byteslice(0, 4).to_s
      assert_equal "tail\u{1F600}\n", changed.byteslice(changed.bytesize - 9, 9).to_s
      assert_operator rope.cached_bytes, :<=, 131_072
      assert_operator changed.cached_bytes, :<=, 131_072
    ensure
      changed&.close
      rope&.close
    end
  end

  def test_small_changes_do_not_materialize_a_large_text_overlay
    with_file("") do |_file, rope|
      rope.edit(0...0, "x" * (4 * 1024 * 1024))
      GC.start
      GC.disable
      allocated_before = ObjectSpace.memsize_of_all(String)
      rope.insert(rope.bytesize, "y")
      assert_equal "x", rope.byteslice(0, 1).to_s
      allocated = ObjectSpace.memsize_of_all(String) - allocated_before
      assert_operator allocated, :<, 1024 * 1024
    ensure
      GC.enable
    end
  end

  def test_detects_external_changes_even_when_a_page_is_cached
    with_file("unchanged") do |file, rope|
      assert_equal "unch", rope.byteslice(0, 4).to_s
      file.rewind
      file.write("changed!!")
      file.flush
      future = Time.now + 2
      File.utime(future, future, file.path)
      error = assert_raises(Denebola::Error) { rope.byteslice(0, 4) }
      assert_match(/changed on disk/, error.message)
    end
  end

  def test_opening_a_sparse_gibibyte_keeps_a_constant_page_cache
    Tempfile.create("denebola-gib") do |file|
      file.binmode
      file.truncate(1 << 30)
      file.flush
      rope = Denebola::LazyRope.open(file.path, chunk_size: 65_536, cache_chunks: 2)
      assert_equal 1 << 30, rope.bytesize
      assert_equal "\0" * 8, rope.byteslice((1 << 30) - 8, 8).to_s
      assert_operator rope.cached_bytes, :<=, 131_072
    ensure
      rope&.close
    end
  end

  def test_close_is_idempotent
    with_file("text") do |_file, rope|
      assert_nil rope.close
      assert_nil rope.close
      assert rope.closed?
      assert_raises(IOError) { rope.bytesize }
    end
  end

  def test_large_files_match_rope_around_every_index_step
    step = 65_536
    sources = ["x" * (step - 1) + "\r\n" + "日😀\r" * 12_000, "a\u2028é\r\n" * 24_000]
    sources.each do |source|
      Tempfile.create("denebola-lazy") do |file|
        file.binmode
        file.write(source)
        file.flush
        lazy = Denebola::LazyRope.open(file.path)
        eager = Denebola::Rope.new(source)
        assert_same_positions(eager, lazy)
        [[1, 1, "\n"], [0, 1, "\r\n日"], [eager.line_count - 5, eager.line_count - 2, "end\r"]].each do |from, to, text|
          range = eager.line_start(from)...eager.line_start(to)
          eager = eager.replace(range, text)
          lazy.edit(range, text)
          assert_same_positions(eager, lazy)
        end
        batch = [[0...0, "z\n"], [eager.line_start(9)...eager.line_start(12), "\n"]]
        assert_same_positions(eager.apply_edits(batch), lazy.apply_edits(batch))
        assert_same_positions(eager, lazy)
        lazy.check_invariants!
      ensure
        lazy&.close
      end
    end
  end

  def assert_same_positions(eager, lazy)
    assert_equal eager.to_s, lazy.to_s
    assert_equal eager.line_count, lazy.line_count(exact: true)
    assert_equal eager.utf16_length, lazy.utf16_length
    (0...eager.line_count).step(997).chain([1, 2, eager.line_count - 1]).each do |row|
      start = eager.line_start(row)
      units = eager.utf16_offset_at(start)
      assert_equal eager.line(row), lazy.line(row)
      assert_equal start, lazy.line_start(row)
      assert_equal units, lazy.utf16_offset_at(start)
      assert_equal start, lazy.offset_at_utf16(units)
      assert_equal eager.utf16_point_at(start), lazy.utf16_point_at(start)
    end
  end
end
