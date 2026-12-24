module storage

import crypto.sha256
import time

// Publish a reviewed catalog with its matching data tree. A divergent sync can
// use either side only when that choice leaves the other side's data intact.
pub fn sync_reviewed_catalog(mut source PersistentRepository, source_branch string, mut target PersistentRepository, target_branch string, review string) !Branch {
	if review.starts_with('{') {
		return apply_cross_merge(mut source, source_branch, mut target, target_branch, review)
	}
	parts := review.split(':')
	if parts.len != 5 || parts[0] !in ['source', 'target'] {
		return error_with_code('invalid catalog review', 22023)
	}
	source_head := source.branch(source_branch)!
	target_head := target.branch(target_branch)!
	if source_head.commit_cid == '' || target_head.commit_cid == ''
		|| source_head.commit_cid != parts[1] || target_head.commit_cid != parts[2] {
		return error_with_code('catalog review heads changed', 40001)
	}
	incoming := sync_repository_catalog(source, source_head)!
	existing := sync_repository_catalog(target, target_head)!
	if sha256.hexhash(incoming.bytestr()) != parts[3]
		|| sha256.hexhash(existing.bytestr()) != parts[4] {
		return error_with_code('reviewed catalogs changed', 40001)
	}
	use_source := parts[0] == 'source'
	mut publication := CatalogPublication{ expected: existing }
	if use_source && incoming != existing {
		tables, projectors, capabilities, mut metadata := catalog_from_data(incoming)!
		_, _, _, previous := catalog_from_data(existing)!
		if metadata.sql_sequences.len > 0 || previous.sql_sequences.len > 0 {
			return error_with_code('catalog sync requires separate sequence state migration', 55000)
		}
		metadata.multipart_receipts = previous.multipart_receipts
		publication = CatalogPublication{
			expected: existing
			updated: catalog_data(tables, projectors, capabilities, metadata)
			single_branch: true
		}
	}
	theirs := source.checkout(source_branch)!
	ours := target.checkout(target_branch)!
	session := SyncSession.for_commit(SyncRequest{
		branch_name: target_branch
		local_root_hash: theirs.root_cid
	}, ours.cid, theirs.cid)
	offer := session.offer(mut source.commit_store)!
	exchange := full_sync_exchange_for_offer(mut source, offer)!
	mut pins := BlobPins{}
	defer { pins.release() }
	sync_local_sidecars(repository_root_dir_from_metadata_path(source.path),
		repository_root_dir_from_metadata_path(target.path), exchange, mut pins)!
	import_sync_exchange_objects(mut target, exchange)!
	base := target.repo.merge_base_commit(ours.cid, theirs.cid, mut target.commit_store)!
	chosen := if use_source { theirs } else { ours }
	other := if use_source { ours } else { theirs }
	if other.root_cid != chosen.root_cid && other.root_cid != base.root_cid {
		return error_with_code('catalog choice would discard divergent data', 55000)
	}
	next := if use_source && base.cid == ours.cid {
		theirs
	} else {
		parents := if base.cid == theirs.cid { [ours.cid] } else { [ours.cid, theirs.cid] }
		Commit.new_with_virtual_roots(chosen.root_cid, parents, CommitMeta{
			author: 'pollydb'
			message: 'Synchronize upstream with reviewed schema [upstream-schema:${theirs.cid}:${parts[3]}]'
			timestamp: time.now().unix()
		}, chosen.virtual_roots)
	}
	target.commit_store.put(next)!
	// Source can advance while content is copied. The selected revision must
	// still be current when we start publishing to the destination.
	if sync_repository_catalog(source, source_head)! != incoming {
		return error_with_code('source catalog changed during synchronization', 40001)
	}
	return target.publish_branch_head(target_branch, ours.cid, next.cid, publication)
}
