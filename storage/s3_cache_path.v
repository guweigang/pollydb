module storage

import os

// Keep both full digests in the cache layout. On Windows even the existence
// probes must use extended paths or a checkout can silently omit chunks.
fn s3_cache_path(cache string) !string {
	$if windows {
		return extended_storage_path(cache)
	}
	return cache
}

fn mkdir_s3_staging(path string) ! {
	$if windows {
		if path.starts_with(r'\\?\') {
			create_storage_directory(path)!
			return
		}
	}
	os.mkdir(path, mode: 0o700)!
}

fn mkdir_storage_path(path string, params os.MkdirParams) ! {
	$if windows {
		if path.starts_with(r'\\?\') {
			mkdir_extended_storage_path(path)!
			return
		}
	}
	os.mkdir_all(path, params)!
}
