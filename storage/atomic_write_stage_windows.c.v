module storage

import time

#include <windows.h>

fn C.FlushFileBuffers(file voidptr) bool
fn C.CloseHandle(object voidptr) bool
fn C.GetLastError() u32

struct WindowsAtomicStageWriter {
mut:
	handle voidptr
}

fn WindowsAtomicStageWriter.open(path string) !WindowsAtomicStageWriter {
	mut handle := voidptr(0)
	mut last_error := u32(0)
	for attempt in 0 .. 200 {
		handle = C.CreateFileW(path.to_wide(), C.GENERIC_WRITE, 0, unsafe { nil }, C.CREATE_ALWAYS,
			C.FILE_ATTRIBUTE_NORMAL, unsafe { nil })
		if handle != C.INVALID_HANDLE_VALUE && handle != unsafe { nil } {
			break
		}
		last_error = C.GetLastError()
		if (last_error != 5 && last_error != 32) || attempt == 199 {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	if handle == C.INVALID_HANDLE_VALUE || handle == unsafe { nil } {
		return error('failed to create Windows staging file: ${last_error}')
	}
	return WindowsAtomicStageWriter{
		handle: handle
	}
}

fn (mut w WindowsAtomicStageWriter) write_all(data []u8) ! {
	mut cursor := 0
	for cursor < data.len {
		remaining := data.len - cursor
		chunk_size := u32(remaining)
		mut written := u32(0)
		start := unsafe { &u8(voidptr(uint(data.data) + uint(cursor))) }
		if !C.WriteFile(w.handle, start, chunk_size, &written, unsafe { nil }) {
			return error('failed to write Windows staging file: ${C.GetLastError()}')
		}
		if written == 0 {
			return error('Windows staging write made no progress')
		}
		cursor += int(written)
	}
}

fn (mut w WindowsAtomicStageWriter) flush_and_close() ! {
	if w.handle == unsafe { nil } || w.handle == C.INVALID_HANDLE_VALUE {
		return
	}
	ok := C.FlushFileBuffers(w.handle)
	err_code := if ok { u32(0) } else { C.GetLastError() }
	C.CloseHandle(w.handle)
	w.handle = unsafe { nil }
	if !ok {
		return error('failed to flush Windows staging file: ${err_code}')
	}
}

fn (mut w WindowsAtomicStageWriter) close_quiet() {
	if w.handle != unsafe { nil } && w.handle != C.INVALID_HANDLE_VALUE {
		C.CloseHandle(w.handle)
		w.handle = unsafe { nil }
	}
}

fn write_atomic_stage_windows(path string, data []u8) ! {
	mut writer := WindowsAtomicStageWriter.open(path)!
	defer {
		writer.close_quiet()
	}
	writer.write_all(data)!
	writer.flush_and_close()!
}
