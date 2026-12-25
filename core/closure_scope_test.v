module core

@[heap]
struct ScopeTestBox {
mut:
	calls int
	saved ?fn () int
}

fn test_closure_scope_nested_and_untracked() {
	mut box := &ScopeTestBox{}
	run_in_closure_scope(fn [mut box] () {
		short_lived := fn [mut box] () int {
			box.calls++
			return box.calls
		}
		assert short_lived() == 1
		// Nested scope reuses the active lifetime without error.
		run_in_closure_scope(fn [mut box] () {
			inner := fn [mut box] () int {
				box.calls++
				return box.calls
			}
			assert inner() == 2
		})
		// Untracked closures survive after the outer scope exits.
		without_closure_tracking(fn [mut box] () {
			box.saved = fn [mut box] () int {
				box.calls += 10
				return box.calls
			}
		})
	})
	assert box.calls == 2
	saved := box.saved or { panic('missing untracked closure') }
	assert saved() == 12
	destroy_closure(voidptr(saved))
}

$if gcboehm ? {
	@[c_extern]
	fn C.GC_get_heap_usage_safe(pheap_size &uint, pfree_bytes &uint, punmapped_bytes &uint, pbytes_since_gc &uint, ptotal_bytes &uint)
}

fn test_closure_scope_reclaims_outer_wrapper_closures() {
	mut box := &ScopeTestBox{}
	for i in 0 .. 20_000 {
		payload := []u8{len: 4096, init: u8(i & 0xff)}
		run_in_closure_scope(fn [payload, mut box] () {
			if payload.len == 4096 {
				box.calls++
			}
		})
	}
	assert box.calls == 20_000
	$if gcboehm ? {
		gc_collect()
		gc_collect()
		mut heap_size := uint(0)
		mut free_bytes := uint(0)
		mut unmapped := uint(0)
		mut bytes_since_gc := uint(0)
		mut total_bytes := uint(0)
		C.GC_get_heap_usage_safe(&heap_size, &free_bytes, &unmapped, &bytes_since_gc, &total_bytes)
		live := if heap_size >= free_bytes { heap_size - free_bytes } else { uint(0) }
		// 20,000 x 4 KiB = 80 MiB if wrapper closures leaked.
		assert live < 16 * 1024 * 1024, 'expected outer wrapper closures to be reclaimed, live=${live}'
	}
}
