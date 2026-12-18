module storage

import crypto.hmac
import crypto.rand
import crypto.sha256
import encoding.hex
import os
import time

// Only the process that read the SQL value can attest to a stored reference.
// A bare digest is never a read capability. Restarting pollyd rotates the key.
const blob_download_secret = rand.bytes(32) or { panic(err) }

fn (store BlobStore) download_mac(commit string, payload string) string {
	message := os.real_path(store.root) + '\x00' + commit + '\x00' + payload
	return hmac.new(blob_download_secret, message.bytes(), sha256.sum256, sha256.block_size).hex()
}

pub fn (store BlobStore) download_ticket(ref BlobRef, commit string) !string {
	if !valid_s3_digest(commit) { return error('invalid download commit') }
	payload := ref.encode()!.hex() + '.' + (time.utc().unix() + 600).str()
	return payload + '.' + store.download_mac(commit, payload)
}

pub fn (store BlobStore) download_ref(ticket string, commit string) !BlobRef {
	parts := ticket.split('.')
	if parts.len != 3 || !valid_s3_digest(commit) || parts[0].len != blob_ref_size * 2
		|| parts[1].i64() <= time.utc().unix() || !hmac.equal(parts[2].bytes(),
		store.download_mac(commit, parts[0] + '.' + parts[1]).bytes()) {
		return error('invalid or expired download')
	}
	return decode_blob_ref(hex.decode(parts[0])!)
}
