module core

import builtin.closure
import sync

$if windows {
	#include <windows.h>
	fn C.GetCurrentThreadId() u32
} $else {
	#include "@VMODROOT/core/closure_thread.h"
	fn C.polly_closure_thread_id() u64
}

@[c: 'closure__closure_try_destroy']
fn C.polly_v_closure_try_destroy(ptr voidptr)

@[heap]
struct ThreadClosureScopes {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	active map[u64]&closure.Lifetime
}

const thread_closure_scopes = &ThreadClosureScopes{}

fn current_closure_thread_id() u64 {
	$if windows {
		return u64(C.GetCurrentThreadId())
	} $else {
		return C.polly_closure_thread_id()
	}
}

// run_in_closure_scope executes work inside a thread-local closure.Lifetime
// frame and immediately reclaims all closures created inside it on return.
// Nested calls reuse the enclosing scope so only the outermost frame disposes.
pub fn run_in_closure_scope(work fn ()) {
	tid := current_closure_thread_id()
	mut scopes := thread_closure_scopes
	mut mu := scopes.mutex
	mu.@lock()
	already_active := tid in scopes.active
	if already_active {
		mu.unlock()
		work()
		return
	}
	mut lt := &closure.Lifetime{}
	unsafe {
		*lt = closure.new_lifetime()
	}
	scopes.active[tid] = lt
	mu.unlock()
	defer {
		mu.@lock()
		scopes.active.delete(tid)
		mu.unlock()
		lt.dispose() or {}
		// The outer wrapper closure `work` was created before lt.frame(work)
		// started tracking, so reclaim it explicitly once the frame exits.
		destroy_closure(voidptr(work))
	}
	lt.frame(work) or { work() }
}

// without_closure_tracking temporarily suspends closure lifetime tracking on
// the current thread so long-lived closures (e.g. global caches) are not freed
// when an enclosing request scope exits.
pub fn without_closure_tracking(work fn ()) {
	tid := current_closure_thread_id()
	mut scopes := thread_closure_scopes
	mut mu := scopes.mutex
	mu.@lock()
	existing := scopes.active[tid] or {
		mu.unlock()
		defer {
			destroy_closure(voidptr(work))
		}
		work()
		return
	}
	mu.unlock()
	mut lt := existing
	lt.suspend(work) or { work() }
}

// destroy_closure releases a single managed V closure slot from any thread.
// Safe to call on non-closure function pointers or nil (the runtime ignores them).
pub fn destroy_closure(ptr voidptr) {
	if ptr == unsafe { nil } {
		return
	}
	C.polly_v_closure_try_destroy(ptr)
}
