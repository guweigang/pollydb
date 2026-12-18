module storage

import sync
import time

// One GC worker covers the entire mounted prefix. A write spanning the start
// of a scan, or arriving during it, must survive even if it has already
// released its transaction pins by the time the worker reaches DELETE.
@[heap]
struct BlobFence {
	mutex &sync.Mutex = sync.new_mutex()
mut:
	enabled  bool
	scanning bool
	active   map[string]int
	touched  map[string]bool
	deleting string
}

const blob_fence = &BlobFence{}

pub struct BlobPins {
mut:
	digests map[string]bool
}

fn (mut pins BlobPins) protect(digest string) {
	if digest in pins.digests { return }
	mut fence := blob_fence
	mut mutex := fence.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if !fence.enabled { return }
	// A reserved DELETE must finish before a conditional PUT can deduplicate.
	for fence.deleting == digest {
		mutex.unlock()
		time.sleep(5 * time.millisecond)
		mutex.@lock()
	}
	fence.active[digest]++
	if fence.scanning { fence.touched[digest] = true }
	pins.digests[digest] = true
}

pub fn (mut pins BlobPins) release() {
	if pins.digests.len == 0 { return }
	mut fence := blob_fence
	mut mutex := fence.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	for digest, _ in pins.digests {
		fence.active[digest]--
		if fence.active[digest] == 0 { fence.active.delete(digest) }
	}
	pins.digests.clear()
}

fn (mut fence BlobFence) begin_scan() {
	mut mutex := fence.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	fence.scanning = true
	for digest, _ in fence.active { fence.touched[digest] = true }
}

fn (mut fence BlobFence) reserve(digest string) bool {
	mut mutex := fence.mutex
	mutex.@lock()
	defer { mutex.unlock() }
	if digest in fence.touched { return false }
	fence.deleting = digest
	return true
}

fn (mut fence BlobFence) finish_delete() {
	mut mutex := fence.mutex
	mutex.@lock()
	fence.deleting = ''
	mutex.unlock()
}

fn (mut fence BlobFence) end_scan() {
	mut mutex := fence.mutex
	mutex.@lock()
	fence.scanning = false
	fence.touched.clear()
	mutex.unlock()
}
