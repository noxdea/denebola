# frozen_string_literal: true

require "test_helper"

# Compares sheets with a plain grid of arrays, before and after the index for partial summaries is built.
class SheetOracleTest < Minitest::Test
  VALUES = [0, 1, 1.0, -3, 2.5, 7, 7, 1r / 4, Complex(1, 1), "text", :symbol, true].freeze
  Money = Class.new(Numeric) do
    attr_reader :amount
    def initialize(amount) = @amount = amount
    def +(other) = self.class.new(amount + (other.is_a?(self.class) ? other.amount : other))
    def coerce(other) = [self.class.new(other), self]
  end

  def point(row, column) = Denebola::Point.new(row, column)

  # Enough partial summaries make a sheet build its index.
  def index(sheet)
    101.times { sheet.summary(0, 0, sheet.row_count, sheet.column_count - 2) } if sheet.column_count > 1 && sheet.row_count.positive?
    sheet
  end

  def assert_sheet(grid, width, sheet, random, note)
    cells = grid.each_with_index.flat_map do |line, row|
      line.each_with_index.filter_map { |value, column| [point(row, column), value] unless value.nil? }
    end
    assert_equal [grid.length, width, cells.length], [sheet.row_count, sheet.column_count, sheet.cell_count], note
    assert_equal cells, sheet.each_in(0, 0, grid.length, width).to_a, note
    cells.sample(5, random: random).each { |at, value| assert_equal value, sheet[at.row, at.column], note }
    [[grid.length, 0], [0, width]].each { |row, column| assert_nil sheet[row, column], note }
    6.times do
      top, bottom = Array.new(2) { random.rand(grid.length + 2) }.minmax
      left, right = Array.new(2) { random.rand(width + 2) }.minmax
      inside = cells.select { |at, _| at.row.between?(top, bottom) && at.column.between?(left, right) }
      assert_equal inside, sheet.each_in(top, left, bottom, right).to_a, note
      assert_summary inside.map(&:last), sheet.summary(top, left, bottom, right), "#{note}, #{[top, left, bottom, right]}"
    end
    assert sheet.check_invariants!, note
  end

  def assert_summary(values, summary, note = nil)
    numbers = values.grep(Numeric)
    ordered = numbers.select { |number| number <=> number }
    assert_equal [values.length, numbers.sum, values.group_by(&:class).transform_values(&:length)],
      [summary.count, summary.sum, summary.types], note
    assert ordered.min == summary.min && ordered.max == summary.max, "#{note}: #{[ordered.minmax, summary.min, summary.max]}"
  end

  def edit(grid, width, sheet, random)
    row, column = random.rand(grid.length + 2), random.rand(width + 2)
    count = random.rand(4)
    case random.rand(8)
    when 0, 1
      value = VALUES.sample(random: random)
      [*put(grid, width, [[row, column, value]]), sheet.set(row, column, value)]
    when 2
      [*put(grid, width, [[row, column, nil]]), random.rand(2).zero? ? sheet.delete(row, column) : sheet.set(row, column, nil)]
    when 3
      changes = Array.new([1, 2, 25].sample(random: random)) do
        [random.rand(grid.length + 3), random.rand(width + 3), [nil, *VALUES].sample(random: random)]
      end
      [*put(grid, width, changes), sheet.set_many(changes)]
    when 4
      row = [row, grid.length].min
      [grid[0, row] + Array.new(count) { [nil] * width } + grid[row..], width, sheet.insert_rows(row, count)]
    when 5
      row = [row, grid.length].min
      [grid[0, row] + (grid[row + count..] || []), width, sheet.delete_rows(row, count)]
    when 6
      column = [column, width].min
      [grid.map { |line| line[0, column] + [nil] * count + line[column..] }, width + count, sheet.insert_columns(column, count)]
    when 7
      column = [column, width].min
      [grid.map { |line| line[0, column] + (line[column + count..] || []) }, width - [count, width - column].min, sheet.delete_columns(column, count)]
    end
  end

  def put(grid, width, changes)
    changes = changes.to_h { |row, column, value| [[row, column], value] }
    filled = changes.reject { |_, value| value.nil? }.keys
    height = [grid.length, *filled.map { |row, _| row + 1 }].max
    width = [width, *filled.map { |_, column| column + 1 }].max
    result = Array.new(height) { |row| Array.new(width) { |column| changes.fetch([row, column]) { (grid[row] || [])[column] } } }
    [result, width]
  end

  def test_every_kind_of_edit_matches_a_grid
    15.times do |seed|
      random = Random.new(seed)
      grid, width, sheet = [], 0, Denebola::Sheet.new(branching: 4)
      30.times do |step|
        index(sheet) if random.rand(3).zero?
        before = [grid, width, sheet]
        grid, width, sheet = edit(*before, random)
        note = "seed #{seed}, step #{step}"
        assert_sheet(grid, width, sheet, random, note)
        assert_sheet(*before, random, "#{note}: the older snapshot")
      end
    end
  end

  def test_wide_and_long_sheets_match_a_grid
    random = Random.new(3)
    grid, width = put([], 0, Array.new(400) { [random.rand(70), random.rand(90), VALUES.sample(random: random)] })
    cells = grid.each_with_index.flat_map { |line, row| line.each_with_index.map { |value, column| [row, column, value] } }
    sheet = index(Denebola::Sheet.new.set_many(cells))
    12.times do |step|
      5.times { assert_sheet(grid, width, sheet, random, "indexed") } if step.zero?
      grid, width, sheet = edit(grid, width, sheet, random)
      assert_sheet(grid, width, sheet, random, "step #{step}")
    end
    [32, 33, 34].each { |left| assert_equal grid[5][left, 3].compact, sheet.each_in(5, left, 5, left + 2).map(&:last) }
  end

  def test_an_index_follows_numbers_arriving_and_leaving_in_any_order
    numbers = (1..60).to_a
    orders = [numbers, numbers.reverse, numbers.shuffle(random: Random.new(1)), numbers.partition(&:odd?).inject { |odd, even| odd.zip(even.reverse).flatten }]
    orders.product(orders) do |arriving, leaving|
      sheet = index(Denebola::Sheet.new.set(0, 0, 0).set(0, 1, "x"))
      arriving.each { |number| sheet = sheet.set(number, 0, number).set(number, 1, number * 100) }
      left = numbers.dup
      leaving.each do |number|
        sheet = sheet.delete(number, 0)
        left -= [number]
        assert_summary [0, *left], sheet.summary(0, 0, 60, 0)
      end
    end
  end

  def test_an_index_recovers_from_numbers_without_an_order
    nan = 0.0 / 0.0
    sheet = index(Denebola::Sheet.new.set_many([[0, 0, 1.0], [0, 1, 2], [1, 1, 3]]))
    changed = sheet.set(1, 0, nan).set(2, 0, 0.0 * Float::INFINITY).set(3, 0, Complex(1, 2)).set(4, 0, Complex(1, 2))
    summary = changed.summary(1, 0, 2, 0)
    assert_equal [2, nil, nil, { Float => 2 }], [summary.count, summary.min, summary.max, summary.types]
    assert_predicate summary.sum, :nan?
    assert_equal Complex(2, 4), changed.summary(3, 0, 4, 0).sum
    assert_summary [1.0, Complex(1, 2), Complex(1, 2)], changed.delete(1, 0).delete(2, 0).summary(0, 0, 4, 0)
    assert_summary [1.0], changed.delete_rows(1, 4).summary(0, 0, 4, 0)
  end

  def test_whole_rows_sum_numbers_that_cannot_be_compared
    summary = Denebola::Sheet.new.set(0, 0, 1).set(1, 0, Money.new(4)).summary(0, 0, 1, 0)
    assert_equal [2, 5, nil, nil], [summary.count, summary.sum.amount, summary.min, summary.max]
  end

  def test_empty_sheets_and_axes
    sheet = Denebola::Sheet.new
    assert_equal [0, 0, 0], [sheet.row_count, sheet.column_count, sheet.cell_count]
    assert_equal Denebola::Sheet::Summary.zero, sheet.summary(0, 0, 5, 5)
    assert_empty sheet.each_in(0, 0, 5, 5).to_a
    assert_same sheet, sheet.each_in(0, 0, 5, 5) { flunk }
    [sheet, sheet.insert_rows(0, 2), sheet.insert_columns(0, 2), sheet.insert_rows(0, 2).insert_columns(0, 2)].each do |empty|
      assert empty.check_invariants!
      assert_summary [5], empty.set(1, 1, 5).summary(0, 1, 9, 1)
      assert_same empty, empty.set_many([])
    end
    filled = sheet.set(0, 0, 1).set(1, 1, 2)
    assert_same filled, filled.each_in(0, 0, 1, 1) { nil }
    [[0, 1], [0, 2], [2, 0], [5, 5]].each { |row, column| assert_same filled, filled.delete(row, column) }
  end

  def test_rejects_invalid_arguments
    sheet = Denebola::Sheet.new.set(1, 1, 5)
    [2, 3, 5, 0, -4, 4.0, nil, "8"].each { |branching| assert_raises(ArgumentError) { Denebola::Sheet.new(branching: branching) } }
    assert_equal 5, Denebola::Sheet.new(branching: 4).set(0, 0, 5)[0, 0]
    [[-1, 0], [0, -1], [1.0, 0], [0, 1.0], [nil, 0], [0, nil]].each do |row, column|
      note = "#{row.inspect}, #{column.inspect}"
      assert_raises(ArgumentError, note) { sheet[row, column] }
      assert_raises(ArgumentError, note) { sheet.set(row, column, 1) }
      assert_raises(ArgumentError, note) { sheet.delete(row, column) }
      assert_raises(ArgumentError, note) { sheet.set_many([[row, column, 1]]) }
      %i[summary each_in].each do |method|
        assert_raises(ArgumentError, note) { sheet.public_send(method, row, column, 1, 1) { nil } }
        assert_raises(ArgumentError, note) { sheet.public_send(method, 0, 0, row, column) { nil } }
      end
    end
    %i[summary each_in].each do |method|
      [[1, 0, 0, 0], [0, 1, 0, 0]].each { |range| assert_raises(ArgumentError) { sheet.public_send(method, *range) { nil } } }
    end
    %i[insert_rows delete_rows insert_columns delete_columns].each do |method|
      [[-1, 1], [3, 1], [0.0, 1], [nil, 1], [0, -1], [0, 1.0], [0, nil]].each do |at, count|
        assert_raises(ArgumentError, "#{method} #{at.inspect}, #{count.inspect}") { sheet.public_send(method, at, count) }
      end
      [0, 1, 2].each { |at| assert_same sheet, sheet.public_send(method, at, 0) }
    end
    assert_same sheet, sheet.delete_rows(2, 1)
    assert_same sheet, sheet.delete_columns(2, 1)
  end

  def test_summaries_are_values
    first, second = Array.new(2) { Denebola::Sheet.new.set(0, 0, 2).set(0, 1, "a").summary(0, 0, 0, 1) }
    assert_equal first, second
    assert_equal :found, { first => :found }[second]
    refute_equal first, Denebola::Sheet::Summary.zero
    refute_equal first, [2, 2, 2, 2]
    assert_predicate first.types, :frozen?
  end
end
