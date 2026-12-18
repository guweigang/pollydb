module storage

#include <CommonCrypto/CommonDigest.h>

@[typedef]
struct C.CC_SHA256_CTX {}

fn C.CC_SHA256_Init(ctx &C.CC_SHA256_CTX) int
fn C.CC_SHA256_Update(ctx &C.CC_SHA256_CTX, data voidptr, len u32) int
fn C.CC_SHA256_Final(out &u8, ctx &C.CC_SHA256_CTX) int

// CommonCrypto uses the system SHA acceleration. Each update is at most
// one storage block, even when the complete file exceeds 4 GiB.
struct DarwinBlobHash {
mut:
	ctx C.CC_SHA256_CTX
}

fn new_darwin_blob_hash() !DarwinBlobHash {
	mut h := DarwinBlobHash{}
	if C.CC_SHA256_Init(&h.ctx) != 1 { return error('SHA-256 init failed') }
	return h
}

fn (mut h DarwinBlobHash) write(data []u8) !int {
	if C.CC_SHA256_Update(&h.ctx, data.data, u32(data.len)) != 1 {
		return error('SHA-256 update failed')
	}
	return data.len
}

fn (mut h DarwinBlobHash) finish() !string {
	mut out := []u8{len: 32}
	if C.CC_SHA256_Final(out.data, &h.ctx) != 1 { return error('SHA-256 final failed') }
	return out.hex()
}
