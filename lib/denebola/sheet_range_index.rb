# frozen_string_literal: true

module Denebola
  class Sheet
    # A persistent row segment tree whose nodes cache a persistent column segment
    # tree. Point edits touch log(row extent) * log(column extent) index nodes.
    class RangeIndex
      class ValueNode
        attr_reader :key, :count, :left, :right, :height, :minimum, :maximum, :sum

        def initialize(key, count, left, right)
          @key, @count, @left, @right = key, count, left, right
          @height = 1 + [left&.height || 0, right&.height || 0].max
          @minimum = left ? left.minimum : key
          @maximum = right ? right.maximum : key
          @sum = key * count
          @sum += left.sum if left
          @sum += right.sum if right
          freeze
        end
      end

      module ValueTree
        module_function

        def update(root, key, delta)
          if root.nil?
            raise "missing value in range index" unless delta.positive?
            return ValueNode.new(key, delta, nil, nil)
          end

          comparison = key <=> root.key
          raise ArgumentError, "numeric cell values are not mutually comparable" unless comparison

          if comparison.zero?
            count = root.count + delta
            return remove_root(root) if count.zero?
            raise "negative value count in range index" if count.negative?
            return ValueNode.new(root.key, count, root.left, root.right)
          end

          if comparison.negative?
            balance(ValueNode.new(root.key, root.count, update(root.left, key, delta), root.right))
          else
            balance(ValueNode.new(root.key, root.count, root.left, update(root.right, key, delta)))
          end
        end

        def merge(first, second)
          return first || second unless first && second

          left, right = entries(first), entries(second)
          merged = []
          until left.empty? || right.empty?
            comparison = left.last[0] <=> right.last[0]
            raise ArgumentError, "numeric cell values are not mutually comparable" unless comparison
            key, count = comparison.negative? ? right.pop : left.pop
            count += right.pop[1] if comparison.zero?
            merged << [key, count]
          end
          merged.concat(left.reverse!, right.reverse!).reverse!
          balanced(merged, 0, merged.length)
        end

        def entries(root, result = [])
          entries(root.left, result) if root.left
          result << [root.key, root.count]
          entries(root.right, result) if root.right
          result
        end

        def balanced(entries, first, finish)
          return nil if first == finish

          middle = (first + finish) / 2
          key, count = entries[middle]
          ValueNode.new(key, count, balanced(entries, first, middle), balanced(entries, middle + 1, finish))
        end

        def remove_root(root)
          return root.right unless root.left
          return root.left unless root.right

          successor = root.right
          successor = successor.left while successor.left
          right = update(root.right, successor.key, -successor.count)
          balance(ValueNode.new(successor.key, successor.count, root.left, right))
        end

        def balance(root)
          factor = height(root.left) - height(root.right)
          if factor > 1
            left = root.left
            left = rotate_left(left) if height(left.left) < height(left.right)
            return rotate_right(ValueNode.new(root.key, root.count, left, root.right))
          elsif factor < -1
            right = root.right
            right = rotate_right(right) if height(right.right) < height(right.left)
            return rotate_left(ValueNode.new(root.key, root.count, root.left, right))
          end
          root
        end

        def rotate_left(root)
          pivot = root.right
          left = ValueNode.new(root.key, root.count, root.left, pivot.left)
          ValueNode.new(pivot.key, pivot.count, left, pivot.right)
        end

        def rotate_right(root)
          pivot = root.left
          right = ValueNode.new(root.key, root.count, pivot.right, root.right)
          ValueNode.new(pivot.key, pivot.count, pivot.left, right)
        end

        def height(node) = node&.height || 0
      end

      class ValueBag
        attr_reader :summary, :count

        # Sums are rebuilt from the remaining values, never by subtraction: removing a NaN,
        # an infinity or a much larger float could not be undone. `unordered` counts the
        # numerics that have no place in the ordered `numbers`.
        def initialize(count: 0, types: {}, numbers: nil, unordered: {})
          @count, @types, @numbers, @unordered = count, types.freeze, numbers, unordered.freeze
          sum = @unordered.sum(numbers ? numbers.sum : 0) { |value, repeats| value * repeats }
          @summary = Sheet::Summary.new(count: count, sum: sum,
            min: numbers&.minimum, max: numbers&.maximum, types: @types)
          freeze
        end

        ZERO = new

        def self.zero = ZERO

        def replace(old_value, new_value)
          bag = old_value.nil? ? self : update(old_value, -1)
          new_value.nil? ? bag : bag.update(new_value, 1)
        end

        def update(value, delta)
          return self if delta.zero?

          types = tally(@types, value.class, delta)
          numbers, unordered = @numbers, @unordered
          if comparable_number?(value)
            numbers = ValueTree.update(numbers, value, delta)
          elsif value.is_a?(Numeric)
            unordered = tally(unordered, value == value ? value : Float::NAN, delta)
          end
          self.class.new(count: @count + delta, types: types, numbers: numbers, unordered: unordered)
        end

        def merge(other)
          self.class.new(count: count + other.count, types: @types.merge(other.types) { |_, left, right| left + right },
            numbers: ValueTree.merge(@numbers, other.numbers),
            unordered: @unordered.merge(other.unordered) { |_, left, right| left + right })
        end

        def empty? = count.zero?

        protected

        attr_reader :types, :numbers, :unordered

        private

        def tally(counts, key, delta)
          count = counts.fetch(key, 0) + delta
          raise "negative count in range index" if count.negative?
          count.zero? ? counts.except(key) : counts.merge(key => count)
        end

        def comparable_number?(value)
          value.is_a?(Numeric) && !(value <=> value).nil?
        end
      end

      class ColumnNode
        attr_reader :left, :right, :bag, :summary

        def initialize(left: nil, right: nil, bag: nil)
          @left, @right, @bag = left, right, bag
          @summary = bag ? bag.summary : summary_of(left) + summary_of(right)
          freeze
        end

        # Cells are [column, value] pairs in column order.
        def self.build(cells, first, finish)
          return nil if cells.empty?
          return new(bag: ValueBag.zero.update(cells[0][1], 1)) if finish - first == 1

          middle = (first + finish) / 2
          split = cells.bsearch_index { |column, _| column >= middle } || cells.length
          new(left: build(cells.take(split), first, middle), right: build(cells.drop(split), middle, finish))
        end

        def self.merge(first, second)
          return first || second unless first && second
          return new(bag: first.bag.merge(second.bag)) if first.bag

          new(left: merge(first.left, second.left), right: merge(first.right, second.right))
        end

        private

        def summary_of(node) = node&.summary || Sheet::Summary.zero
      end

      class ColumnIndex
        attr_reader :root, :capacity

        def initialize(root: nil, capacity: 1)
          @root, @capacity = root, capacity
          freeze
        end

        def update(column, old_value, new_value)
          root, capacity = @root, @capacity
          while column >= capacity
            root = ColumnNode.new(left: root, right: nil) if root
            capacity *= 2
          end
          root = update_node(root, 0, capacity, column, old_value, new_value)
          self.class.new(root: root, capacity: capacity)
        end

        def summary(left, right)
          return Sheet::Summary.zero unless @root && left < @capacity

          query(@root, 0, @capacity, left, [right + 1, @capacity].min)
        end

        def empty? = @root.nil?

        def check_invariants!
          check_node(@root, 0, @capacity) if @root
          true
        end

        private

        def update_node(node, first, finish, column, old_value, new_value)
          if finish - first == 1
            bag = (node&.bag || ValueBag.zero).replace(old_value, new_value)
            return nil if bag.empty?

            return ColumnNode.new(bag: bag)
          end

          middle = (first + finish) / 2
          left, right = node&.left, node&.right
          if column < middle
            left = update_node(left, first, middle, column, old_value, new_value)
          else
            right = update_node(right, middle, finish, column, old_value, new_value)
          end
          return nil unless left || right

          ColumnNode.new(left: left, right: right)
        end

        def query(node, first, finish, left, right)
          return Sheet::Summary.zero unless node && left < finish && first < right
          return node.summary if left <= first && finish <= right

          middle = (first + finish) / 2
          query(node.left, first, middle, left, right) + query(node.right, middle, finish, left, right)
        end

        def check_node(node, first, finish)
          if finish - first == 1
            raise "invalid column-index leaf" unless node.bag && !node.left && !node.right && node.summary == node.bag.summary
            return node.summary
          end
          raise "invalid column-index branch" if node.bag
          middle = (first + finish) / 2
          summary = (node.left ? check_node(node.left, first, middle) : Sheet::Summary.zero) +
            (node.right ? check_node(node.right, middle, finish) : Sheet::Summary.zero)
          raise "incorrect column-index summary" unless node.summary == summary
          summary
        end
      end

      class RowNode
        attr_reader :left, :right, :columns

        def initialize(left, right, columns)
          @left, @right, @columns = left, right, columns
          freeze
        end
      end

      attr_reader :root, :capacity

      def initialize(root: nil, capacity: 1)
        @root, @capacity = root, capacity
        freeze
      end

      def update(row, column, old_value, new_value)
        return self if old_value.eql?(new_value)

        root, capacity = @root, @capacity
        while row >= capacity
          root = RowNode.new(root, nil, root.columns) if root
          capacity *= 2
        end
        root = update_row(root, 0, capacity, row, column, old_value, new_value)
        self.class.new(root: root, capacity: capacity)
      end

      def summary(top, left, bottom, right)
        return Sheet::Summary.zero unless @root && top < @capacity

        query(@root, 0, @capacity, top, [bottom + 1, @capacity].min, left, right)
      end

      # Merging children bottom-up visits each value once per tree level, unlike an update per cell.
      def self.from_rows(rows, row_axis, column_axis)
        capacity = 1 << [column_axis.next_index - 1, 0].max.bit_length
        entries = []
        row = 0
        rows.each do |item|
          if item.is_a?(Gap)
            row += item.length
            next
          end
          column = 0
          cells = []
          item.columns.each do |cell|
            if cell.is_a?(Gap)
              column += cell.length
            else
              cells << [column_axis.index_at(column), cell.value]
              column += 1
            end
          end
          entries << [row_axis.index_at(row), ColumnNode.build(cells.sort_by!(&:first), 0, capacity)]
          row += 1
        end
        return new if entries.empty?

        entries.sort_by!(&:first)
        row_capacity = 1 << entries.last[0].bit_length
        new(root: build(entries, 0, row_capacity, capacity), capacity: row_capacity)
      end

      def self.build(entries, first, finish, column_capacity)
        return nil if entries.empty?
        return RowNode.new(nil, nil, ColumnIndex.new(root: entries[0][1], capacity: column_capacity)) if finish - first == 1

        middle = (first + finish) / 2
        split = entries.bsearch_index { |row, _| row >= middle } || entries.length
        left = build(entries.take(split), first, middle, column_capacity)
        right = build(entries.drop(split), middle, finish, column_capacity)
        columns = left && right ? ColumnIndex.new(root: ColumnNode.merge(left.columns.root, right.columns.root), capacity: column_capacity) : (left || right).columns
        RowNode.new(left, right, columns)
      end
      private_class_method :build

      def check_invariants!
        check_row(@root, 0, @capacity) if @root
        true
      end

      private

      def update_row(node, first, finish, row, column, old_value, new_value)
        columns = (node&.columns || ColumnIndex.new).update(column, old_value, new_value)
        if finish - first == 1
          return nil if columns.empty?
          return RowNode.new(nil, nil, columns)
        end

        middle = (first + finish) / 2
        left, right = node&.left, node&.right
        if row < middle
          left = update_row(left, first, middle, row, column, old_value, new_value)
        else
          right = update_row(right, middle, finish, row, column, old_value, new_value)
        end
        return nil if columns.empty?

        RowNode.new(left, right, columns)
      end

      def query(node, first, finish, top, bottom, left, right)
        return Sheet::Summary.zero unless node && top < finish && first < bottom
        return node.columns.summary(left, right) if top <= first && finish <= bottom

        middle = (first + finish) / 2
        query(node.left, first, middle, top, bottom, left, right) +
          query(node.right, middle, finish, top, bottom, left, right)
      end

      def check_row(node, first, finish)
        node.columns.check_invariants!
        return if finish - first == 1

        middle = (first + finish) / 2
        check_row(node.left, first, middle) if node.left
        check_row(node.right, middle, finish) if node.right
      end
    end

    # An index that nobody has needed yet. Rows and columns keep their numbers in the
    # axes, so a sheet with rows or columns inserted later can share it.
    class PendingIndex
      # Building takes about as long as reading every cell this many times.
      SCANS = 100
      attr_reader :built

      def initialize(rows, row_axis, column_axis)
        @source = [rows, row_axis, column_axis]
        @unread = rows.summary.values.count * SCANS
      end

      # Whether a summary should read the cells instead. Few summaries cost less without an
      # index, so it is built once they have spent as long on reading.
      def scan?(cells)
        return false if @built || cells > @unread

        @unread -= cells
        true
      end

      def build
        source = @source
        return @built if @built

        @built = RangeIndex.from_rows(*source)
        @source = nil
        @built
      end
    end

    private_constant :RangeIndex, :PendingIndex
  end
end
