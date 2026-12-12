module storage

import os
import time

// Sweep only session-owned staging. Published blobs and the multipart
// receipts live outside those prefixes and remain readable after GC.
pub fn (mut repository S3MultipartRepository) sweep_multipart_uploads() ! {
	mut receipts := map[string]S3MultipartReceipt{}
	mut ids := []string{}
	if mut remote := repository.remote {
		if remote.store !is AwsS3Store {
			return error('multipart sweeping requires an S3 listing store')
		}
		store := remote.store as AwsS3Store
		prefix := remote.publisher.root + '/multipart/uploads/'
		ids = store.list_upload_session_keys(prefix)!.map(it[prefix.len..it.len - 5])
		if ids.len == 0 {
			return
		}
		base := remote.publisher.read_snapshot(mut remote.store, none)!
		data := remote.publisher.read_object(mut remote.store, base.manifest.catalog)!
		_, _, _, metadata := catalog_from_data(data)!
		receipts = metadata.multipart_receipts
	} else {
		directory := os.dir(repository.session_path('placeholder'))
		if !os.is_dir(directory) {
			return
		}
		for filename in os.ls(directory)! {
			if filename.len == 37 && filename.ends_with('.json')
				&& filename[..32].bytes().all(it.is_hex_digit()) {
				ids << filename[..32]
			}
		}
		mut db := PersistentDatabase.open_published(repository.root, 'main')!
		defer { db.close_without_checkpoint() }
		receipts = db.catalog_metadata.multipart_receipts
	}
	now := time.utc().unix()
	for id in ids {
		session := repository.expire_open_upload(id, now) or {
			if err.code() == 404 {
				continue
			}
			return err
		}
		mut terminal := id in receipts
		if !terminal && session.state == 'completing' && session.completing_until > 0
			&& session.completing_until <= now {
			terminal = repository.fence_expired_completion(session) or {
				if err.code() == 40001 {
					continue
				}
				return err
			}
		}
		if session.session_staging && (session.state in ['aborted', 'expired'] || terminal) {
			repository.remove_multipart_staging(id)!
		}
	}
}

fn (mut repository S3MultipartRepository) expire_open_upload(id string, now i64) !S3MultipartSession {
	if repository.remote == none {
		mut guard := acquire_repository_lock(repository_lock_path(repository.root, 'multipart.lock')!)!
		defer { guard.release() }
		return repository.expire_open_upload_locked(id, now)
	}
	return repository.expire_open_upload_locked(id, now)
}

fn (mut repository S3MultipartRepository) expire_open_upload_locked(id string, now i64) !S3MultipartSession {
	mut session, etag := repository.read_session(id)!
	if !session.has_expired(now) {
		return session
	}
	session.state = 'expired'
	session.parts.clear()
	if repository.save_session(session, etag)! {
		return session
	}
	// A part or Complete changed the session. The next sweep can retry.
	current, _ := repository.read_session(id)!
	return current
}

fn (mut repository S3MultipartRepository) remove_multipart_staging(id string) ! {
	if mut remote := repository.remote {
		if remote.store !is AwsS3Store {
			return error('multipart sweeping requires an S3 listing store')
		}
		store := remote.store as AwsS3Store
		for key in store.list_multipart_keys(remote.multipart_staging_prefix(id))! {
			store.delete_multipart_staging_key(key)!
		}
	} else {
		path := os.dir(s3_multipart_staging_path(repository.root, id, 'placeholder'))
		if os.is_dir(path) {
			os.rmdir_all(path)!
		}
	}
}

// Fence a lost Complete worker before deleting its staging. The same catalog
// CAS protects both the terminal receipt and the worker's object commit.
fn (mut repository S3MultipartRepository) fence_expired_completion(session S3MultipartSession) !bool {
	if mut remote := repository.remote {
		base := remote.publisher.read_snapshot(mut remote.store, none)!
		existing := remote.multipart_receipt(base, session.id)!
		if existing.id != '' {
			return true
		}
		root := restore_s3_snapshot(mut remote.store, remote.publisher, base, remote.cache)!
		checkout := remote.checkout(root)!
		defer { os.rmdir_all(checkout) or {} }
		if persist_expired_s3_upload(checkout, base.manifest.default_branch, session)! {
			remote.publish_checkout(checkout, base, map[string][]u8{})!
		}
		return true
	}
	persist_expired_s3_upload(repository.root, 'main', session)!
	return true
}

fn persist_expired_s3_upload(root string, default_branch string, session S3MultipartSession) !bool {
	mut db := PersistentDatabase.open_with_journal(root, default_branch)!
	defer { db.close_without_checkpoint() }
	if session.id in db.catalog_metadata.multipart_receipts {
		return false
	}
	head := db.head()!
	updated := catalog_with_multipart_receipt(db.catalog_revision, S3MultipartReceipt{
		id:      session.id
		request: session.request
		expired: true
	})!
	db.engine.repository.publish_branch_head(head.name, head.commit_cid, head.commit_cid,
		CatalogPublication{ expected: db.catalog_revision, updated: updated })!
	return true
}
