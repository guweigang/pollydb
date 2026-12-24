module main

import crypto.rand
import net.http
import os
import storage
import time

// One-time loopback capability. No data or database names leave the daemon.
fn (bridge StudioBridge) wake_reviews() ! {
	if !os.is_dir(bridge.state_dir) { return }
	dir := os.join_path(bridge.state_dir, 'review-events')
	os.mkdir_all(dir, mode: 0o700)!
	key := rand.bytes(32)!.hex()
	path := os.join_path(dir, key + '.json')
	os.write_file(path, '{"until":' + (time.now().unix() + 60).str() + '}')!
	defer { os.rm(path) or {} }
	result := http.fetch(
		method:         .post
		url:            'http://127.0.0.1:${bridge.port}/internal/review-events'
		data:           key
		allow_redirect: false
	)!
	if result.status_code != 200 { return error('Studio unavailable') }
}

fn (bridge StudioBridge) review_events() {
	for {
		for delay in [100, 500, 2000, 5000] {
			time.sleep(delay * time.millisecond)
			bridge.wake_reviews() or { continue }
			break
		}
		if !storage.wait_for_main_change() { return }
	}
}
