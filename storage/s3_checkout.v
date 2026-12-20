module storage

import json2
import os
import rand

pub struct S3MountedRepository {
	publisher S3RepositoryPublisher
	cache     string
mut:
	store S3PublicationStore
}

pub fn S3MountedRepository.new(repository_id string, cache string, store S3PublicationStore) !S3MountedRepository {
	return S3MountedRepository{
		publisher: S3RepositoryPublisher.new(repository_id)!
		cache:     s3_cache_path(cache)!
		store:     store
	}
}

pub fn (mut remote S3MountedRepository) refresh(previous ?S3RepositorySnapshot) !(S3RepositorySnapshot, string) {
	snapshot := remote.publisher.read_snapshot(mut remote.store, previous)!
	if old := previous {
		if old.digest == snapshot.digest {
			root := os.join_path(remote.cache, remote.publisher.repository_id, snapshot.digest)
			if os.is_file(repository_metadata_path(root)) {
				return snapshot, root
			}
		}
	}
	root := restore_s3_snapshot(mut remote.store, remote.publisher, snapshot, remote.cache)!
	return snapshot, root
}

pub fn (remote S3MountedRepository) checkout(root string) !string {
	path := os.join_path(remote.cache, remote.publisher.repository_id, '.transaction-${rand.uuid_v4()}')
	mkdir_s3_staging(path)!
	stage_s3_seed(root, path) or {
		os.rmdir_all(path) or {}
		return err
	}
	return path
}

// publish_checkout permits concurrent sequence advances, preserving the latest
// counters. Any other intervening publication invalidates the checkout.
pub fn (mut remote S3MountedRepository) publish_checkout(path string, base S3RepositorySnapshot, counter_checks map[string][]u8) ! {
	remote.publish_checkout_with_known_objects(path, base, counter_checks, map[string]bool{})!
}

fn (mut remote S3MountedRepository) publish_checkout_with_known_objects(path string, base S3RepositorySnapshot, counter_checks map[string][]u8, known_objects map[string]bool) ! {
	if base.manifest.repository_id != remote.publisher.repository_id {
		return error('S3 checkout belongs to another repository')
	}
	replay_checkpoint_journal(path)!
	repo := load_repository_heads(repository_metadata_path(path), base.manifest.default_branch)!
	index := index_s3_seed(path, s3_cid_index_version)!
	base_index := remote.read_seed_index(base)!
	mut known := known_objects.clone()
	known[base.manifest.catalog] = true
	for file in base_index.files {
		for digest in file.parts {
			known[digest] = true
		}
	}
	cat_digest, index_digest := upload_s3_seed(mut remote.store, remote.publisher, path, index,
		json2.encode(index).bytes(), known, base_index)!
	mut branches := repo.branches.clone()
	if repo.default_branch !in branches {
		branches[repo.default_branch] = ''
	}
	for attempt in 0 .. s3_publication_attempts {
		head := remote.publisher.read_snapshot(mut remote.store, base)!
		latest := head.manifest
		if latest.object_index != base.manifest.object_index || latest.catalog != base.manifest.catalog
			|| latest.branches != base.manifest.branches || latest.default_branch != base.manifest.default_branch {
			return error_with_code('S3 repository changed during the transaction', 40001)
		}
		for id, expected in counter_checks {
			if remote.read_sequence(head, base_index, id)! != expected {
				return error_with_code('SQL sequence advanced during ALTER SEQUENCE', 40001)
			}
		}
		remote.publisher.publish(mut remote.store, head, S3RepositoryUpdate{
			default_branch: repo.default_branch
			branches:       branches
			catalog:        cat_digest
			object_index:   index_digest
			sequences:      latest.sequences
		}) or {
			if err.code() != 40001 {
				return err
			}
			s3_sequence_conflict_delay(attempt)
			continue
		}
		return
	}
	return error_with_code('S3 repository changed too often during publication', 40001)
}

fn (mut remote S3MountedRepository) read_seed_index(snapshot S3RepositorySnapshot) !S3SeedIndex {
	return read_s3_seed_index(mut remote.store, remote.publisher, snapshot)
}

fn read_s3_seed_index(mut store S3PublicationStore, publisher S3RepositoryPublisher, snapshot S3RepositorySnapshot) !S3SeedIndex {
	data := publisher.read_object(mut store, snapshot.manifest.object_index)!
	index := json2.decode[S3SeedIndex](data.bytestr())!
	validate_s3_seed_index(index)!
	return index
}
