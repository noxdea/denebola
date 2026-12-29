# frozen_string_literal: true

require "test_helper"

class TreeTest < Minitest::Test
  Sum = Struct.new(:value) do
    def self.zero = new(0).freeze
    def +(other) = self.class.new(value + other.value).freeze
  end
  Item = Struct.new(:value) do
    def summary = Sum.new(value).freeze
  end

  def tree(values, branching: 4)
    Denebola::Tree.new(values.map { |value| Item.new(value).freeze }, summary: Sum, branching: branching)
  end

  def test_bulk_build_split_append_and_invariants
    [4, 8, 16, 32, 64].each do |branching|
      source = tree((1..257).to_a, branching: branching)
      source.check_invariants!
      258.times do |index|
        left, right = source.split_at(index)
        assert_equal (1..index).to_a, left.map(&:value)
        assert_equal ((index + 1)..257).to_a, right.map(&:value)
        joined = left.append(right)
        [left, right, joined].each(&:check_invariants!)
        assert_equal source.to_a, joined.to_a
      end
    end
  end

  def test_cursor_dimensions_bias_and_movement
    source = tree([2, 3, 5, 7])
    cursor = source.cursor(:value).seek(5)
    assert_equal 5, cursor.item.value
    assert_equal 5, cursor.summary.value
    assert_equal 7, cursor.next.value
    assert_equal 5, cursor.prev.value
    assert_equal 3, cursor.seek(5, bias: :left).item.value
    assert_equal [3, 5], cursor.read_until(10).map(&:value)
    assert_equal 7, cursor.item.value
    dimension = Class.new { def self.from_summary(summary) = summary.value }
    assert_equal 3, source.cursor(dimension).seek(2).item.value
  end

  def test_a_new_cursor_starts_at_the_first_item_and_stops_at_both_ends
    cursor = tree([2, 3]).cursor(:value)
    assert_equal [0, 2, 0], [cursor.index, cursor.item.value, cursor.summary.value]
    assert_nil cursor.prev
    assert_equal [0, 2, 0], [cursor.index, cursor.item.value, cursor.summary.value]
    assert_equal 3, cursor.next.value
    assert_equal [1, 2], [cursor.index, cursor.summary.value]
    2.times do
      assert_nil cursor.next
      assert_equal [2, nil, 5], [cursor.index, cursor.item, cursor.summary.value]
    end
    assert_equal 3, cursor.prev.value
    assert_equal [1, 2], [cursor.index, cursor.summary.value]
    assert_empty cursor.read_until(2).to_a
    assert_equal 3, cursor.item.value
    assert_raises(RangeError) { cursor.read_until(1) }
    assert_equal 3, cursor.item.value, "a refused read does not move the cursor"
    assert_nil tree([]).cursor(:value).item
  end

  def test_text_dimensions_measure_summaries
    line = Struct.new(:text, :summary)
    lines = ["a\n", "日\n", "😀\n"].map { |text| line.new(text, Denebola::TextSummary.from_text(text)).freeze }
    source = Denebola::Tree.new(lines, summary: Denebola::TextSummary)
    { BYTES: [2, 6], CHARACTERS: [2, 4], UTF16: [2, 4], LINE_BREAKS: [1, 2] }.each do |name, (second, third)|
      dimension = Denebola::Dimensions.const_get(name)
      assert_equal "a\n", source.cursor(dimension).seek(second - 1).item.text, name
      assert_equal "日\n", source.cursor(dimension).seek(second).item.text, name
      assert_equal "😀\n", source.cursor(dimension).seek(third).item.text, name
    end
  end

  def test_push_shares_untouched_branches
    source = tree((1..1000).to_a, branching: 8)
    changed = source.push(Item.new(1001).freeze)
    assert_same source.send(:root).entries.first, changed.send(:root).entries.first
    assert_equal 1000, source.size
    assert_equal 1001, changed.size
    assert_equal 1000 * 1001 / 2, source.summary.value
    changed.check_invariants!
  end

  def test_random_tree_operations
    random = Random.new(732)
    expected = []
    actual = tree(expected)
    2000.times do
      case random.rand(3)
      when 0
        value = random.rand(100)
        actual = actual.push(Item.new(value).freeze)
        expected << value
      when 1
        index = random.rand(expected.length + 1)
        values = Array.new(random.rand(20)) { random.rand(100) }
        actual = actual.replace_at(index, values.map { |value| Item.new(value).freeze })
        expected[index, index == expected.length ? 0 : 1] = values
      when 2
        start = random.rand(expected.length + 1)
        length = random.rand(expected.length - start + 1)
        actual = actual.slice(start, length)
        expected = expected.slice(start, length)
      end
      assert_equal expected, actual.map(&:value)
      actual.check_invariants!
    end
  end
end
