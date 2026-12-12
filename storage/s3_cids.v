module storage

import crypto.sha256
import math
import os

fn validate_s3_cid_inventory(inventory map[string]string, kind SyncObjectKind) ! {
	for cid, digest in inventory {
		if !valid_s3_cid(cid, kind) || !valid_s3_digest(digest) {
			return error('invalid S3 ${kind} CID or object digest')
		}
	}
}

fn valid_s3_cid(cid string, kind SyncObjectKind) bool {
	if kind == .commit {
		return valid_s3_digest(cid)
	}
	return cid.len == 32 && cid.bytes().all(it.is_digit() || (it >= `a` && it <= `f`))
}

fn s3_cid_inventory(path string, kind SyncObjectKind) !map[string]string {
	if !os.exists(path) {
		return map[string]string{}
	}
	mut inventory := map[string]string{}
	visit_chunk_store_payloads(path, fn [kind, mut inventory] (payload ChunkPayload) ! {
		cid := payload.cid.bytestr()
		data := s3_sync_payload(kind, cid, payload.data)!
		digest := sha256.sum(data).hex()
		if cid in inventory && inventory[cid] != digest {
			return error('conflicting local ${kind} records for CID ${cid}')
		}
		inventory[cid] = digest
	})!
	// File record order need not match across caches. Emit a stable index.
	mut sorted := map[string]string{}
	for cid in inventory.keys().sorted() {
		sorted[cid] = inventory[cid]
	}
	return sorted
}

fn s3_sync_payload(kind SyncObjectKind, cid string, data []u8) ![]u8 {
	if kind == .node {
		if cid_for_bytes(data) != cid {
			return error('S3 node payload does not match CID ${cid}')
		}
		return data
	}
	commit := Commit.from_data(data)!
	if commit.cid != cid {
		return error('S3 commit payload does not match CID ${cid}')
	}
	// Polly-Sync emits the current encoding, including for older local records.
	return commit.data()
}

fn s3_object_path(root string, kind SyncObjectKind) string {
	return if kind == .node { repository_nodes_path(root) } else { repository_commits_path(root) }
}

fn upload_s3_cids(mut store S3PublicationStore, publisher S3RepositoryPublisher, root string, index S3SeedIndex, base S3SeedIndex) ! {
	upload_s3_cid_inventory(mut store, publisher, root, .node, index.nodes, base.nodes)!
	upload_s3_cid_inventory(mut store, publisher, root, .commit, index.commits, base.commits)!
}

fn upload_s3_cid_inventory(mut store S3PublicationStore, publisher S3RepositoryPublisher, root string, kind SyncObjectKind, inventory map[string]string, base map[string]string) ! {
	if inventory.keys().all(inventory[it] == base[it]) {
		return
	}
	mut chunks := ChunkStore.open(s3_object_path(root, kind))!
	defer { chunks.close_without_checkpoint() }
	for cid, digest in inventory {
		if base[cid] == digest {
			continue
		}
		data := s3_sync_payload(kind, cid, chunks.get(cid.bytes())!)!
		if sha256.sum(data).hex() != digest {
			return error('S3 publication payload changed for CID ${cid}')
		}
		publisher.upload_object(mut store, data)!
	}
}

fn stage_known_s3_cids(previous string, staged string, kind SyncObjectKind, wanted map[string]string) !SyncCidSet {
	mut known := map[string]bool{}
	if previous == '' || wanted.len == 0 {
		return SyncCidSet{ known: known }
	}
	path := s3_object_path(previous, kind)
	if !os.is_file(path) || os.is_link(path) {
		return SyncCidSet{ known: known }
	}
	cached := s3_cid_inventory(path, kind) or { return SyncCidSet{ known: known } }
	target := s3_object_path(staged, kind)
	if cached.keys().all(cached[it] == wanted[it]) {
		os.cp(path, target)!
		for cid in cached.keys() {
			known[cid] = true
		}
		return SyncCidSet{ known: known }
	}
	// A different history may share some CIDs. Keep just the verified intersection.
	mut chunks := ChunkStore.open(target)!
	defer { chunks.close_without_checkpoint() }
	visit_chunk_store_payloads(path, fn [kind, cached, wanted, mut known, mut chunks] (payload ChunkPayload) ! {
		cid := payload.cid.bytestr()
		if cid !in known && wanted[cid] == cached[cid] {
			data := s3_sync_payload(kind, cid, payload.data)!
			chunks.put(payload.cid, data)!
			known[cid] = true
		}
	})!
	chunks.checkpoint()!
	return SyncCidSet{ known: known }
}

fn restore_s3_cids(mut store S3PublicationStore, publisher S3RepositoryPublisher, staged string, previous string, index S3SeedIndex) ! {
	known_nodes := stage_known_s3_cids(previous, staged, .node, index.nodes)!
	known_commits := stage_known_s3_cids(previous, staged, .commit, index.commits)!
	missing := sync_missing_from_inventory(index.commits.keys(), index.nodes.keys(), known_commits,
		known_nodes)
	mut nodes := PersistentNodeStore.open(repository_nodes_path(staged))!
	defer { nodes.close_without_checkpoint() }
	mut commits := PersistentCommitStore.open(repository_commits_path(staged))!
	defer { commits.close_without_checkpoint() }
	apply_s3_cids(mut store, publisher, .node, index.nodes, missing.missing_node_cids,
		mut nodes, mut commits)!
	apply_s3_cids(mut store, publisher, .commit, index.commits, missing.missing_commit_cids,
		mut nodes, mut commits)!
	nodes.checkpoint()!
	commits.checkpoint()!
}

fn apply_s3_cids(mut store S3PublicationStore, publisher S3RepositoryPublisher, kind SyncObjectKind, inventory map[string]string, missing []string, mut nodes PersistentNodeStore, mut commits PersistentCommitStore) ! {
	for start := 0; start < missing.len; start += 64 {
		mut packets := []DataPacket{cap: 64}
		for cid in missing[start..math.min(start + 64, missing.len)] {
			data := publisher.read_object(mut store, inventory[cid])!
			if kind == .node && cid_for_bytes(data) != cid {
				return error('S3 node payload does not match CID ${cid}')
			}
			packets << DataPacket{ kind: kind, cid: cid, data: data }
		}
		apply_sync_packets(mut nodes, mut commits, packets)!
		nodes.flush_pending()!
		commits.flush_pending()!
		nodes.clear_journal_records()
		commits.clear_journal_records()
	}
}
