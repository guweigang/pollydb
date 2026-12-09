module storage

import crypto.sha256

struct TestS3PublicationStore {
mut:
	objects            map[string][]u8
	lose_head_response bool
	fail_before_head   bool
	manifest_reads     int
}

fn (mut store TestS3PublicationStore) get(key string, if_none_match string) !S3ObjectRead {
	if key.contains('/manifests/') {
		store.manifest_reads++
	}
	data := store.objects[key] or { return S3ObjectRead{ status: .missing } }
	etag := sha256.sum(data).hex()
	if etag == if_none_match {
		return S3ObjectRead{ status: .not_modified }
	}
	return S3ObjectRead{
		status: .found
		etag:   etag
		data:   data
	}
}

fn (mut store TestS3PublicationStore) put(key string, data []u8, if_match string) !S3WriteStatus {
	if current := store.objects[key] {
		if if_match == '' || sha256.sum(current).hex() != if_match {
			return .condition_failed
		}
	} else if if_match != '' {
		return .condition_failed
	}
	if key.ends_with('/HEAD') && store.fail_before_head {
		return error('request timed out')
	}
	store.objects[key] = data.clone()
	if key.ends_with('/HEAD') && store.lose_head_response {
		return error('response lost')
	}
	return .written
}

fn test_s3_publication_prevents_stale_head_updates_and_reuses_snapshot() ! {
	mut store := TestS3PublicationStore{}
	publisher := S3RepositoryPublisher.new('orders')!
	object := publisher.upload_object(mut store, 'catalog bytes'.bytes())!
	assert publisher.read_object(mut store, object)! == 'catalog bytes'.bytes()
	publisher.publish(mut store, none, S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'first'
		}
		catalog:        object
	})!
	base := publisher.read_snapshot(mut store, none)!
	reads := store.manifest_reads
	cached := publisher.read_snapshot(mut store, base)!
	assert cached.etag == base.etag
	assert reads == store.manifest_reads
	winner := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'winner'
		}
		catalog:        object
	}
	publisher.publish(mut store, base, winner)!
	publisher.publish(mut store, base, S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': 'loser'
		}
		catalog:        object
	}) or {
		assert err.code() == 40001
		latest := publisher.read_snapshot(mut store, base)!
		assert latest.manifest.branches['main'] == 'winner'
		assert latest.manifest.parent == base.digest
		return
	}
	assert false, 'stale HEAD was accepted'
}

fn test_s3_publication_resolves_lost_response_only_if_head_references_manifest() ! {
	mut store := TestS3PublicationStore{ lose_head_response: true }
	publisher := S3RepositoryPublisher.new('orders')!
	update := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': ''
		}
	}
	publication := publisher.publish(mut store, none, update)!
	base := publisher.read_snapshot(mut store, none)!
	assert base.manifest.publication_id == publication.publication_id
	store.fail_before_head = true
	publisher.publish(mut store, base, update) or {
		assert err.code() == 40003
		latest := publisher.read_snapshot(mut store, base)!
		assert latest.digest == base.digest
		assert store.objects.keys().filter(it.contains('/manifests/')).len == 2
		return
	}
	assert false, 'an unreachable manifest was reported as published'
}

fn test_s3_database_binding_publishes_only_initialized_repository_and_is_idempotent() ! {
	mut store := TestS3PublicationStore{}
	first := S3RepositoryPublisher.new('first')!
	second := S3RepositoryPublisher.new('second')!
	mut missing := false
	first.bind_database(mut store, 'orders') or {
		assert err.code() == 404
		missing = true
	}
	assert missing
	update := S3RepositoryUpdate{
		default_branch: 'main'
		branches:       {
			'main': ''
		}
	}
	first.publish(mut store, none, update)!
	second.publish(mut store, none, update)!
	first.bind_database(mut store, 'orders')!
	first.bind_database(mut store, 'orders')!
	second.bind_database(mut store, 'orders') or {
		assert err.code() == 409
		binding := lookup_s3_database(mut store, 'orders')!
		assert binding.repository_id == 'first'
		return
	}
	assert false, 'an existing name was rebound to a different repository'
}
