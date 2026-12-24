module vsql

import sync

const yy_stack_pool_max_items = 4
const yy_stack_pool_init_len = 16
const yy_stack_pool_max_retain_len = 64

@[heap]
struct YYStackPool {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	stacks [][]YYSymType
}

const yy_stack_pool = &YYStackPool{}

fn acquire_yy_stack() []YYSymType {
	mut pool := yy_stack_pool
	mut mu := pool.mutex
	mu.@lock()
	if pool.stacks.len > 0 {
		stack := pool.stacks.pop()
		mu.unlock()
		return stack
	}
	mu.unlock()
	init_len := if yy_initial_stack_size > yy_stack_pool_init_len {
		yy_initial_stack_size
	} else {
		yy_stack_pool_init_len
	}
	return []YYSymType{len: init_len}
}

fn grow_yy_stack(src []YYSymType) []YYSymType {
	mut dst := []YYSymType{len: src.len * 2}
	gocopy(mut dst, src)
	return dst
}

fn release_yy_stack(mut stack []YYSymType, max_used int) {
	if stack.len == 0 || stack.len > yy_stack_pool_max_retain_len {
		return
	}
	mut clear_count := max_used + 1
	if clear_count > stack.len {
		clear_count = stack.len
	}
	empty := YYSymType{}
	for i in 0 .. clear_count {
		stack[i] = empty
	}
	mut pool := yy_stack_pool
	mut mu := pool.mutex
	mu.@lock()
	if pool.stacks.len < yy_stack_pool_max_items {
		pool.stacks << stack
	}
	mu.unlock()
}

pub fn clear_parser_stack_pool() {
	mut pool := yy_stack_pool
	mut mu := pool.mutex
	mu.@lock()
	pool.stacks = [][]YYSymType{}
	mu.unlock()
}
