module vsql

// Only fuse adjacent operations. In particular a GROUP, DISTINCT or
// window operation between ORDER BY and FETCH must see all input rows.
fn (plan Plan) order_window(at int) !(i64, i64, int) {
	next := at + 1
	if next < plan.operations.len {
		mut limit := plan.operations[next]
		if mut limit is LimitOperation {
			offset, fetch := limit.bounds()!
			if count := fetch {
				if count == 0 { return 0, 0, next + 1 }
				if count <= max_i64 - offset { return offset, offset + count, next + 1 }
			}
			return offset, max_i64, next + 1
		}
	}
	return 0, max_i64, next
}

struct OrderedRow {
	row      Row
	keys     []Value
	position i64
}

// The worst retained row is at the root. Grow on demand because the
// requested window may be much larger than the number of matches.
struct OrderHeap {
	specs []SortSpecification
	keep  i64
mut:
	items []OrderedRow
}

fn (mut h OrderHeap) sift_down(size int) ! {
	mut parent := 0
	for parent < size / 2 {
		mut child := parent * 2 + 1
		if child + 1 < size && compare_order_keys(h.items[child], h.items[child + 1], h.specs)! < 0 {
			child++
		}
		if compare_order_keys(h.items[parent], h.items[child], h.specs)! >= 0 { break }
		h.items[parent], h.items[child] = h.items[child], h.items[parent]
		parent = child
	}
}

fn (mut h OrderHeap) offer(item OrderedRow) ! {
	if h.items.len == h.keep {
		if h.keep > 0 && compare_order_keys(item, h.items[0], h.specs)! < 0 {
			h.items[0] = item
			h.sift_down(h.items.len)!
		}
		return
	}
	mut child := h.items.len
	h.items << item
	for child > 0 {
		parent := (child - 1) / 2
		if compare_order_keys(h.items[parent], h.items[child], h.specs)! >= 0 { break }
		h.items[parent], h.items[child] = h.items[child], h.items[parent]
		child = parent
	}
}

fn (mut h OrderHeap) finish(offset i64) ![]Row {
	if offset >= h.items.len { return []Row{} }
	mut out := []Row{len: h.items.len - int(offset)}
	for i := h.items.len - 1; i >= int(offset); i-- {
		out[i - int(offset)] = h.items[0].row
		if i > offset {
			h.items[0] = h.items[i]
			h.sift_down(i)!
		}
	}
	return out
}

fn (mut o OrderOperation) sorted(rows []Row, source ?&RowScanPipeline, offset i64, keep i64) ![]Row {
	mut compiler := Compiler{ conn: o.conn, params: o.params, tables: o.tables }
	mut keys := []CompileResult{cap: o.order.len}
	for spec in o.order {
		keys << spec.key_expr().compile(mut compiler)!
	}
	if keep == 0 { return []Row{} }
	mut heap := OrderHeap{ specs: o.order, keep: keep }
	mut position := i64(0)
	mut input := source
	for {
		mut row := Row{}
		if mut pipeline := input {
			value, found := pipeline.next()!
			if !found { break }
			row = value
		} else {
			if position >= rows.len { break }
			row = rows[position]
		}
		mut values := []Value{cap: keys.len}
		for key in keys {
			values << key.run(mut o.conn, row, o.params)!
		}
		heap.offer(OrderedRow{row, values, position})!
		position++
	}
	return heap.finish(offset)
}
