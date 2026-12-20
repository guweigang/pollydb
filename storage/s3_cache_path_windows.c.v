module storage

import os

#include <windows.h>

fn C.GetFullPathNameW(file_name &u16, buffer_length u32, buffer &u16, file_part &&u16) u32
fn C.CreateDirectoryW(path &u16, security voidptr) int

fn extended_storage_path(path string) !string {
	native := os.from_slash(if path == '' { '.' } else { path })
	if native.starts_with(r'\\?\') || native.starts_with(r'\\.\') {
		return native
	}
	// Resolve relative components and the current drive before disabling
	// Win32 path normalization. GetFullPathNameW also works before creation.
	wide := native.to_wide()
	defer { unsafe { free(wide) } }
	mut buf := []u16{len: 512}
	for {
		n := C.GetFullPathNameW(wide, u32(buf.len), buf.data, unsafe { nil })
		if n == 0 {
			return error('cannot resolve storage path ${path}: Windows error ${C.GetLastError()}')
		}
		if n >= u32(buf.len) {
			buf = []u16{len: int(n) + 1}
			continue
		}
		absolute := unsafe { string_from_wide2(buf.data, int(n)) }
		if absolute.starts_with(r'\\') {
			return r'\\?\UNC\' + absolute[2..]
		}
		return r'\\?\' + absolute
	}
}

// os.mkdir strips the extended prefix through real_path, and mkdir_all
// splits the leading double separator. Preserve it through the native call.
fn create_storage_directory(path string) ! {
	wide := path.to_wide()
	defer { unsafe { free(wide) } }
	if C.CreateDirectoryW(wide, unsafe { nil }) == 0 {
		code := C.GetLastError()
		return error_with_code('cannot create ${path}: Windows error ${code}', int(code))
	}
}

fn mkdir_extended_storage_path(path string) ! {
	if os.is_dir(path) {
		return
	}
	parent := os.dir(path)
	if parent.len >= 7 && parent.len < path.len {
		mkdir_extended_storage_path(parent)!
	}
	create_storage_directory(path) or {
		if !os.is_dir(path) {
			return err
		}
	}
}
