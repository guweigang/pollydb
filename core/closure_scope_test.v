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
