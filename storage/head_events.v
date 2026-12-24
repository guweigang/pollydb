module storage

import sync

// Coalesce bursts without blocking the publisher while it holds repository locks.
// A consumer must reread published heads, never infer ordering from notifications.
struct MainEvents {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	enabled  bool
	metadata string
	queue    chan bool = chan bool{cap: 1}
}

const main_events = &MainEvents{}

// The Meta repository records connection audits. Feeding those records
// back into Studio would recursively generate more authentication traffic.
pub fn enable_main_events(metadata string) {
	mut events := main_events
	mut mutex := events.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	events.metadata = metadata.trim_right('/\\')
	events.enabled = true
}

fn notify_main_change(root string, branch string, before string, after string) {
	if branch !in ['main', 'legacy_personal'] || before == after { return }
	mut mutex := main_events.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if !main_events.enabled || root.trim_right('/\\') == main_events.metadata { return }
	ch := main_events.queue
	select {
		ch <- true {
		}
		else {
		}
	}
}

pub fn wait_for_main_change() bool {
	return <-main_events.queue
}
