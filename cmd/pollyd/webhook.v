module main

import crypto.sha256
import json2
import net.http
import net.s3
import net.urllib
import os
import storage
import pollymeta
import time

struct HookEntry {
	action string
	user   string
	at     i64
	thread string
}

struct HookJournal {
	branch string
	head   string
	events []HookEntry
}

struct HookEvent {
	event   string
	action  string
	branch  string
	before  string
	after   string
	pull_id string
	version int
	sender  string
	thread  string
	at      i64
}

struct HookDelivery {
	delivery string
	database string
	payload  HookEvent
}

struct HookState {
mut:
	heads   map[string]string
	reviews map[string]int
	seq     i64
	queue   []HookDelivery
	delivered []HookDelivery
}

struct StudioHook {
	registry pollymeta.Registry
	managed_dir string
	entry_id string
	db      string
	url     string
	secret  string
	meta    string
	reviews string
	file    string
}

fn (h StudioHook) save(s HookState) ! {
	os.write_file(h.file + '.tmp', json2.encode(s))!
	os.rename(h.file + '.tmp', h.file)!
}

fn (h StudioHook) enqueue(mut s HookState, e HookEvent) {
	s.seq++
	s.queue << HookDelivery{ database: h.db, payload: e, delivery: sha256.hexhash(h.db + ':' + s.seq.str() + ':' + json2.encode(e)) }
}

struct HubStorageActivation {
	version  int
	database string
	oid      string
}

fn hook_row_string(row storage.TypedSchemaRow, column string) !string {
	value := row.data.get(column)!
	return match value {
		string { value }
		else { error('invalid PollyHub record') }
	}
}

fn (h StudioHook) review_journals() !map[string]HookJournal {
	marker := os.join_path(os.dir(h.reviews), 'hub-storage.json')
	mut journals := map[string]HookJournal{}
	if !os.exists(marker) {
		if !os.is_dir(h.reviews) { return journals }
		for file in os.ls(h.reviews)! {
			id := file.all_before('.')
			if !file.ends_with('.json') || !hub_commit_id(id) { continue }
			journals[id] = json2.decode[HookJournal](os.read_file(os.join_path(h.reviews, file))!)!
		}
		return journals
	}
	active := json2.decode[HubStorageActivation](os.read_file(marker)!)!
	if active.version != 1 || active.database != 'pollyhub_internal' {
		return error('invalid PollyHub storage activation')
	}
	entries := h.registry.connectable_databases()!
	entry := entries[active.database] or { return error('PollyHub storage unavailable') }
	if entry.pg_oid.str() != active.oid || entry.is_s3() {
		return error('PollyHub storage identity changed')
	}
	mut db := storage.PersistentDatabase.open_published(entry.location, 'main')!
	defer { db.close() or {} }
	session := db.begin_session(storage.SessionOptions.for_branch('main'))!
	for row in session.scan_table(mut db, 'HUB_RECORDS', 0)! {
		if hook_row_string(row, 'BUCKET')! != os.base(h.reviews) { continue }
		id := hook_row_string(row, 'RECORD_KEY')!
		journals[id] = json2.decode[HookJournal](hook_row_string(row, 'PAYLOAD')!)!
	}
	return journals
}

// Snapshot published heads and consume each append-only review history.
// Persist the cursor and pending deliveries in a single atomic replacement.
fn (h StudioHook) scan(mut s HookState, initial bool) !bool {
	repo := storage.Repository.open_published(h.meta)!
	mut heads := map[string]string{}
	old_seq := s.seq
	for name in repo.branch_names() {
		sha := repo.branch(name)!.commit_cid
		heads[name] = sha
		if initial { continue }
		if name !in s.heads {
			h.enqueue(mut s, HookEvent{ event: 'create', action: 'created', branch: name, after: sha })
		} else if s.heads[name] != sha {
			h.enqueue(mut s, HookEvent{ event: 'push', action: 'updated', branch: name, before: s.heads[name], after: sha })
		}
	}
	for name, sha in s.heads {
		if name !in heads {
			h.enqueue(mut s, HookEvent{ event: 'delete', action: 'deleted', branch: name, before: sha })
		}
	}
	s.heads = heads.move()
	for id, journal in h.review_journals()! {
		if !initial {
			for i in s.reviews[id] .. journal.events.len {
				entry := journal.events[i]
				kind := match entry.action {
					'comment', 'reply', 'resolve', 'reopen' { 'pull_request_review_comment' }
					'approved', 'rejected', 'changes' { 'pull_request_review' }
					else { 'pull_request' }
				}
				h.enqueue(mut s, HookEvent{ event: kind, action: entry.action, branch: journal.branch, after: journal.head, pull_id: id, version: i + 1, sender: entry.user, thread: entry.thread, at: entry.at })
			}
		}
		s.reviews[id] = journal.events.len
	}
	return initial || s.seq != old_seq
}

fn (h StudioHook) send(item HookDelivery) ! {
	body := json2.encode(item)
	mut header := http.new_header(key: .content_type, value: 'application/json')
	header.add_custom('X-GitHub-Event', item.payload.event)!
	header.add_custom('X-GitHub-Delivery', item.delivery)!
	header.add_custom('X-Hub-Signature-256', 'sha256=' + s3.hmac_sha256(h.secret.bytes(), body.bytes()).hex())!
	res := http.fetch(
		url:            h.url
		method:         .post
		header:         header
		data:           body
		allow_redirect: false
		read_timeout:   5 * time.second
	)!
	if res.status_code < 200 || res.status_code >= 300 { return error('Delivery not acknowledged') }
}

fn (h StudioHook) tick(deliver bool) ! {
	if h.managed_dir != '' {
		current := studio_database(h.registry,h.managed_dir,h.db) or { return }
		if current.id != h.entry_id { return }
	}
	mut state := json2.decode[HookState](os.read_file(h.file)!)!
	if h.scan(mut state, false)! { h.save(state)! }
	if !deliver { return }
	for _ in 0 .. 32 {
		if state.queue.len == 0 { break }
		h.send(state.queue[0])!
		state.delivered << state.queue[0]
		if state.delivered.len > 100 { state.delivered.delete(0) }
		state.queue.delete(0)
		h.save(state)!
	}
}

fn (h StudioHook) run() {
	mut failures := 0
	mut retry := i64(0)
	for {
		time.sleep(time.second)
		deliver := time.now().unix() >= retry
		h.tick(deliver) or {
			if deliver {
				failures++
				delay := if failures < 6 { 1 << failures } else { 60 }
				retry = time.now().unix() + delay
				eprintln('pollyd: webhook unavailable, retry in ${delay}s')
			}
			continue
		}
		if deliver { failures = 0 }
	}
}

fn start_studio_hook(handler RepositoryHttpHandler) ! {
	config := handler.studio
	for hook in config.webhooks {
		if config.database == hook.database && config.webhook_url != '' { return error('duplicate webhook database') }
		start_database_hook(handler, StudioBridge{...config, database:hook.database, webhook_url:hook.url, webhook_secret_env:hook.secret_env})!
	}
	start_database_hook(handler, config)!
}

fn start_database_hook(handler RepositoryHttpHandler, b StudioBridge) ! {
	if b.webhook_url == '' && b.webhook_secret_env == '' { return }
	if handler.security == none { return error('webhooks require authenticated Studio') }
	url := urllib.parse(b.webhook_url)!
	if url.host == '' || b.webhook_url.all_after('://').all_before('/').contains('@') || url.fragment != '' || (url.scheme != 'https' && !(url.scheme == 'http' && url.hostname() in [
		'127.0.0.1',
		'::1',
		'localhost',
	])) {
		return error('webhook requires HTTPS or HTTP on loopback')
	}
	secret := os.getenv(b.webhook_secret_env)
	if secret.len < 32 { return error('webhook secret requires at least 32 bytes') }
	mut root := ''
	if single := handler.single_entry {
		if b.database == single.connection_name { root = single.location }
	} else {
		endpoint, ok := handler.repository_endpoint(b.database)!
		if ok { root = endpoint.root_dir }
	}
	if root == '' || !os.is_dir(b.state_dir) {
		return error('webhook repository or Studio directory unavailable')
	}
	dir := os.join_path(b.state_dir, 'webhooks')
	os.mkdir_all(dir, mode: 0o700)!
	security := handler.security or { return error('webhook requires security') }
	mut journal := 'reviews'
	mut managed_dir := ''
	mut entry_id := ''
	if b.database != handler.studio.database || (handler.managed_dir != '' && b.database !in handler.entries) {
		entry := handler.entries[b.database] or {
			studio_database(security, handler.managed_dir, b.database) or { return error('unknown webhook database') }
		}
		if b.database != handler.studio.database { journal += '-' + entry.pg_oid.str() }
		if b.database !in handler.entries {
			managed_dir = handler.managed_dir
			entry_id = entry.id
		}
	}
	h := StudioHook{registry:security, managed_dir:managed_dir, entry_id:entry_id, db: b.database, url: b.webhook_url, secret: secret, meta: os.join_path(root, '.pollydb', 'repo.meta'), reviews: os.join_path(b.state_dir, journal), file: os.join_path(dir, sha256.hexhash(entry_id + b.database + ':' + b.webhook_url) + '.json') }
	if !os.exists(h.file) {
		mut s := HookState{}
		h.scan(mut s, true)!
		h.save(s)!
	}
	spawn h.run()
}
