module storage

$if linux || darwin {
	#include "@VMODROOT/storage/chunk_index_stat.h"

	@[typedef]
	struct C.polly_chunk_index_stat {
		device u64
		inode u64
		size u64
		mtime_sec i64
		mtime_nsec i64
		ctime_sec i64
		ctime_nsec i64
	}

	fn C.polly_read_chunk_index_stat(fd int, out &C.polly_chunk_index_stat) int
}

fn chunk_index_file_version(fd int) ?ChunkIndexVersion {
	$if linux || darwin {
		mut stamp := C.polly_chunk_index_stat{}
		if C.polly_read_chunk_index_stat(fd, &stamp) != 0 {
			return none
		}
		return ChunkIndexVersion{
			device: stamp.device
			inode: stamp.inode
			size: stamp.size
			mtime_sec: stamp.mtime_sec
			mtime_nsec: stamp.mtime_nsec
			ctime_sec: stamp.ctime_sec
			ctime_nsec: stamp.ctime_nsec
		}
	} $else {
		return none
	}
}
