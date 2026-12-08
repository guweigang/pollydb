module storage

import encoding.base64
import json2
import memory
import rand

struct ReflectMemoryOptions {
pub:
	neighbor_limit int = 8
	max_jobs       int = 1
	min_evidence   int = 1
	title          string
	topic_key      string
	cfg            ChunkConfig = ChunkConfig.default()
	meta           CommitMeta
}

struct ReflectMemoryCandidate {
	table_name  string
	primary_key []u8
	column_name string
}

type ReflectorScheduleOptions = memory.ReflectorScheduleOptions
type ReflectorScheduleDecision = memory.ReflectorScheduleDecision
type ReflectorState = memory.ReflectorState
type ReflectorScheduler = memory.ReflectorScheduler

fn maybe_reflect_with_scheduler(mut scheduler memory.ReflectorScheduler, mut database PersistentDatabase, branch_name string, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator) ![]memory.PersistedReflection {
	decision := scheduler.decision()
	if !decision.should_reflect {
		return []memory.PersistedReflection{}
	}
	persisted := database.reflect_memory_once(branch_name, mut embedding_engine, mut generator,
		ReflectMemoryOptions{
		neighbor_limit: scheduler.options.neighbor_limit
		max_jobs:       scheduler.options.max_jobs
		min_evidence:   scheduler.options.min_evidence
	})!
	scheduler.reset_after_reflect(persisted.len)
	return persisted
}

fn maybe_reflect_persistent_with_scheduler(mut scheduler memory.ReflectorScheduler, mut database PersistentDatabase, branch_name string, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator, cfg ChunkConfig, meta CommitMeta) ![]memory.PersistedReflection {
	state := database.load_reflector_state(branch_name)!
	mut live_scheduler := memory.ReflectorScheduler.from_state(scheduler.options, state)
	persisted := maybe_reflect_with_scheduler(mut live_scheduler, mut database, branch_name, mut
		embedding_engine, mut generator)!
	decision := live_scheduler.decision()
	last_root := if persisted.len > 0 {
		persisted[persisted.len - 1].derived_from_root_hash
	} else {
		state.last_reflected_root_hash
	}
	last_at := if persisted.len > 0 {
		persisted[persisted.len - 1].created_at
	} else {
		state.last_reflected_at
	}
	database.save_reflector_state(memory.ReflectorState{
		branch_name:              branch_name
		pending_writes:           decision.pending_writes
		last_reflected_root_hash: last_root
		last_reflected_at:        last_at
	}, cfg, meta)!
	return persisted
}

fn (mut database PersistentDatabase) run_reflector(mut scheduler memory.ReflectorScheduler, branch_name string, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator) ![]memory.PersistedReflection {
	return maybe_reflect_with_scheduler(mut scheduler, mut database, branch_name, mut
		embedding_engine, mut generator)
}

fn (mut database PersistentDatabase) run_reflector_persistent(mut scheduler memory.ReflectorScheduler, branch_name string, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator, cfg ChunkConfig, meta CommitMeta) ![]memory.PersistedReflection {
	return maybe_reflect_persistent_with_scheduler(mut scheduler, mut database, branch_name, mut
		embedding_engine, mut generator, cfg, meta)
}

pub fn (mut database PersistentDatabase) reflect_memory_persistent(branch_name string, pending_writes int, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator, options memory.ReflectorScheduleOptions, cfg ChunkConfig, meta CommitMeta) ![]memory.PersistedReflection {
	if pending_writes > 0 {
		database.record_reflector_writes(branch_name, pending_writes, cfg, meta)!
	}
	state := database.load_reflector_state(branch_name)!
	mut scheduler := memory.ReflectorScheduler.from_state(options, state)
	return maybe_reflect_persistent_with_scheduler(mut scheduler, mut database, branch_name, mut
		embedding_engine, mut generator, cfg, meta)
}

fn memory_reflections_spec() !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new('memory_reflections', [
		ColumnDef.new('reflection_id', .string_, false)!,
		ColumnDef.new('reflection_kind', .string_, false)!,
		ColumnDef.new('title', .string_, false)!,
		ColumnDef.new('summary_md', .markdown_, false)!,
		ColumnDef.new('insight_md', .markdown_, true)!,
		ColumnDef.new('source_refs', .json_, false)!,
		ColumnDef.new('parent_ref', .string_, true)!,
		ColumnDef.new('topic_key', .string_, true)!,
		ColumnDef.new('derived_from_root_hash', .string_, false)!,
		ColumnDef.new('supersedes_reflection_id', .string_, true)!,
		ColumnDef.datetime_with_current_timestamp('created_at', false, false)!,
	], ['reflection_id'])!, [
		SchemaIndexDef.new('reflection_kind_idx', 'reflection_kind')!,
		SchemaIndexDef.new('topic_key_idx', 'topic_key')!,
		SchemaIndexDef.new('derived_from_root_hash_idx', 'derived_from_root_hash')!,
		SchemaIndexDef.fts_with_options('memory_reflections_title_fts_idx', 'title', FtsIndexOptions{
			tokenizer:      'unicode61 remove_diacritics 2'
			prefix_lengths: [2, 3, 4]
		})!,
		SchemaIndexDef.fts_markdown_with_options('memory_reflections_summary_fts_idx',
			'summary_md', .visible_text, FtsIndexOptions{
			tokenizer:      'unicode61 remove_diacritics 2'
			prefix_lengths: [2, 3, 4]
		})!,
	])!
}

fn memory_reflector_state_spec() !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new('memory_reflector_state', [
		ColumnDef.new('branch_name', .string_, false)!,
		ColumnDef.new('pending_writes', .i64_, false)!,
		ColumnDef.new('last_reflected_root_hash', .string_, true)!,
		ColumnDef.new('last_reflected_at', .datetime_, true)!,
		ColumnDef.datetime_with_current_timestamp('updated_at', false, true)!,
	], ['branch_name'])!, [
		SchemaIndexDef.new('updated_at_idx', 'updated_at')!,
	])!
}

fn memory_links_spec() !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new('memory_links', [
		ColumnDef.new('link_id', .string_, false)!,
		ColumnDef.new('link_kind', .string_, false)!,
		ColumnDef.new('from_table_name', .string_, false)!,
		ColumnDef.new('from_primary_key_b64', .string_, false)!,
		ColumnDef.new('from_column_name', .string_, true)!,
		ColumnDef.new('to_table_name', .string_, false)!,
		ColumnDef.new('to_primary_key_b64', .string_, false)!,
		ColumnDef.new('to_column_name', .string_, true)!,
		ColumnDef.new('metadata_json', .json_, false)!,
		ColumnDef.new('derived_from_root_hash', .string_, false)!,
		ColumnDef.datetime_with_current_timestamp('created_at', false, false)!,
	], ['link_id'])!, [
		SchemaIndexDef.new('link_kind_idx', 'link_kind')!,
		SchemaIndexDef.new('from_table_idx', 'from_table_name')!,
		SchemaIndexDef.new('to_table_idx', 'to_table_name')!,
		SchemaIndexDef.new('derived_from_root_hash_idx', 'derived_from_root_hash')!,
	])!
}

fn scene_blocks_spec() !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new('scene_blocks', [
		ColumnDef.new('scene_id', .string_, false)!,
		ColumnDef.new('repo', .string_, true)!,
		ColumnDef.new('cwd', .string_, true)!,
		ColumnDef.new('topic', .string_, true)!,
		ColumnDef.new('workflow', .string_, true)!,
		ColumnDef.new('time_start', .string_, false)!,
		ColumnDef.new('time_end', .string_, false)!,
		ColumnDef.new('atomic_memory_ids', .json_, false)!,
		ColumnDef.new('metadata_json', .json_, true)!,
		ColumnDef.datetime_with_current_timestamp('created_at', false, false)!,
		ColumnDef.datetime_with_current_timestamp('updated_at', false, true)!,
	], ['scene_id'])!, [
		SchemaIndexDef.new('repo_idx', 'repo')!,
		SchemaIndexDef.new('cwd_idx', 'cwd')!,
	])!
}

fn persona_profiles_spec() !TypedTableSpec {
	return TypedTableSpec.new(TableDef.new('persona_profiles', [
		ColumnDef.new('persona_id', .string_, false)!,
		ColumnDef.new('preference_kind', .string_, false)!,
		ColumnDef.new('content', .string_, false)!,
		ColumnDef.datetime_with_current_timestamp('created_at', false, false)!,
	], ['persona_id'])!, [
		SchemaIndexDef.new('preference_kind_idx', 'preference_kind')!,
	])!
}

pub fn (mut database PersistentDatabase) ensure_memory_reflections_table() ! {
	database.register_or_update_table(memory_reflections_spec()!)!
}

pub fn (mut database PersistentDatabase) ensure_scene_blocks_table() ! {
	database.register_or_update_table(scene_blocks_spec()!)!
}

pub fn (mut database PersistentDatabase) ensure_persona_profiles_table() ! {
	database.register_or_update_table(persona_profiles_spec()!)!
}

fn (mut database PersistentDatabase) ensure_memory_reflector_state_table() ! {
	if database.has_table('memory_reflector_state') {
		return
	}
	database.register_table(memory_reflector_state_spec()!)!
}

fn (mut database PersistentDatabase) ensure_memory_links_table() ! {
	if database.has_table('memory_links') {
		return
	}
	database.register_table(memory_links_spec()!)!
}

fn (database PersistentDatabase) reflection_capabilities() []MemoryCapabilityDef {
	mut out := []MemoryCapabilityDef{}
	for key in sorted_memory_capability_keys(database.memory_capabilities) {
		capability := database.memory_capabilities[key] or { continue }
		out << capability
	}
	return out
}

fn (database PersistentDatabase) reflection_capabilities_for_table(table_name string) []MemoryCapabilityDef {
	return database.memory_capabilities_for_table(table_name)
}

fn (mut database PersistentDatabase) load_reflector_state(branch_name string) !memory.ReflectorState {
	if branch_name.len == 0 {
		return error('reflector state requires branch_name')
	}
	database.ensure_memory_reflector_state_table()!
	session := database.open_session(branch_name)!
	row := session.get_row(mut database, 'memory_reflector_state', branch_name.bytes()) or {
		return memory.ReflectorState{
			branch_name:    branch_name
			pending_writes: 0
		}
	}
	return decode_reflector_state_row(row)
}

fn (mut database PersistentDatabase) save_reflector_state(state memory.ReflectorState, cfg ChunkConfig, meta CommitMeta) !memory.ReflectorState {
	if state.branch_name.len == 0 {
		return error('reflector state requires branch_name')
	}
	database.ensure_memory_reflector_state_table()!
	mut row := TypedRowData.new()
	row.set('branch_name', state.branch_name)
	row.set('pending_writes', i64(state.pending_writes))
	if state.last_reflected_root_hash.len > 0 {
		row.set('last_reflected_root_hash', state.last_reflected_root_hash)
	} else {
		row.set('last_reflected_root_hash', NullValue{})
	}
	if state.last_reflected_at.len > 0 {
		row.set('last_reflected_at', state.last_reflected_at)
	} else {
		row.set('last_reflected_at', NullValue{})
	}
	mut writes := TypedWriteSet.new()
	writes.put('memory_reflector_state', state.branch_name.bytes(), row)
	commit_meta := if meta.message.len > 0 || meta.author.len > 0 || meta.timestamp != 0 {
		meta
	} else {
		CommitMeta{
			author:  'pollydb/reflector'
			message: 'save reflector state'
		}
	}
	database.apply_typed_write_set(state.branch_name, writes, cfg, commit_meta)!
	return database.load_reflector_state(state.branch_name)!
}

fn (mut database PersistentDatabase) note_reflector_writes(branch_name string, count int, cfg ChunkConfig, meta CommitMeta) !memory.ReflectorState {
	if count <= 0 {
		return database.load_reflector_state(branch_name)!
	}
	state := database.load_reflector_state(branch_name)!
	return database.save_reflector_state(memory.ReflectorState{
		branch_name:              branch_name
		pending_writes:           state.pending_writes + count
		last_reflected_root_hash: state.last_reflected_root_hash
		last_reflected_at:        state.last_reflected_at
	}, cfg, meta)!
}

fn (mut database PersistentDatabase) record_reflector_writes(branch_name string, count int, cfg ChunkConfig, meta CommitMeta) ! {
	_ = database.note_reflector_writes(branch_name, count, cfg, meta)!
}

fn (mut database PersistentDatabase) reflect_memory_once(branch_name string, mut embedding_engine memory.EmbeddingEngine, mut generator memory.ReflectionTextGenerator, options ReflectMemoryOptions) ![]memory.PersistedReflection {
	if branch_name.len == 0 {
		return error('reflect memory requires branch_name')
	}
	max_jobs := if options.max_jobs > 0 { options.max_jobs } else { 1 }
	min_evidence := if options.min_evidence >= 0 { options.min_evidence } else { 1 }
	candidates := database.reflective_markdown_candidates(branch_name)!
	if candidates.len == 0 {
		return []memory.PersistedReflection{}
	}
	for candidate in candidates {
		database.index_reflective_markdown_fields(branch_name, candidate.table_name, candidate.primary_key, mut
			embedding_engine)!
	}
	reflected_sources := database.reflected_source_keys(branch_name)!
	mut persisted := []memory.PersistedReflection{cap: max_jobs}
	for candidate in candidates {
		candidate_key := memory.reflection_source_key(candidate.table_name, candidate.primary_key,
			candidate.column_name)
		if candidate_key in reflected_sources {
			continue
		}
		job := database.build_markdown_reflection_job(branch_name, candidate.table_name,
			candidate.primary_key, candidate.column_name, mut embedding_engine, options.neighbor_limit) or {
			continue
		}
		if job.evidence.len < min_evidence {
			continue
		}
		input := memory.generate_reflection_persist_input(job, mut generator, memory.ReflectionDistillOptions{
			title:        if options.title.len > 0 {
				options.title
			} else {
				memory.reflection_default_title(job)
			}
			topic_key:    if options.topic_key.len > 0 {
				options.topic_key
			} else {
				memory.reflection_default_topic_key(job)
			}
			max_evidence: options.neighbor_limit
		})!
		meta := if options.meta.message.len > 0 || options.meta.author.len > 0
			|| options.meta.timestamp != 0 {
			options.meta
		} else {
			CommitMeta{
				author:  'pollydb/reflector'
				message: 'reflect memory'
			}
		}
		persisted << database.persist_reflection_job(job, input, options.cfg, meta)!
		if persisted.len >= max_jobs {
			break
		}
	}
	return persisted
}

fn (mut database PersistentDatabase) reflective_markdown_candidates(branch_name string) ![]ReflectMemoryCandidate {
	mut out := []ReflectMemoryCandidate{}
	session := database.open_session(branch_name)!
	for capability in database.reflection_capabilities() {
		if !capability.options.enabled {
			continue
		}
		spec := database.table_spec(capability.table_name)!
		column := spec.table.column(capability.column_name)!
		if column.typ != .markdown_ {
			continue
		}
		rows := session.scan_table(mut database, capability.table_name, 0) or { []TypedSchemaRow{} }
		for row in rows {
			out << ReflectMemoryCandidate{
				table_name:  capability.table_name
				primary_key: row.primary_key.clone()
				column_name: capability.column_name
			}
		}
	}
	return out
}

pub fn (mut database PersistentDatabase) reflected_source_keys(branch_name string) !map[string]bool {
	mut out := map[string]bool{}
	if !database.has_table('memory_links') {
		return out
	}
	session := database.open_session(branch_name)!
	rows := session.scan_table(mut database, 'memory_links', 0) or { []TypedSchemaRow{} }
	for row in rows {
		link := decode_memory_link_row(row) or { continue }
		if link.link_kind != 'semantic_neighbor' {
			continue
		}

		out[memory.reflection_source_key(link.from_table_name, link.from_primary_key,
			link.from_column_name)] = true
	}
	return out
}

pub fn (mut database PersistentDatabase) index_reflective_markdown_fields(branch_name string, table_name string, primary_key []u8, mut engine memory.EmbeddingEngine) ![]string {
	spec := database.table_spec(table_name)!
	session := database.open_session(branch_name)!
	row := session.get_row(mut database, table_name, primary_key)!
	mut indexed_columns := []string{}
	for capability in database.memory_capabilities_for_table(table_name) {
		if !capability.options.enabled {
			continue
		}
		column := spec.table.column(capability.column_name)!
		if column.typ != .markdown_ || capability.options.embedding_index.len == 0 {
			continue
		}
		ref := get_markdown_ref_from_row(row, column, capability.column_name)!
		database.index_markdown_ref_embeddings_for_source(branch_name, table_name, primary_key,
			capability.column_name, ref, mut engine)!
		indexed_columns << capability.column_name
	}
	return indexed_columns
}

pub fn (mut database PersistentDatabase) build_markdown_reflection_job(branch_name string, table_name string, primary_key []u8, column_name string, mut engine memory.EmbeddingEngine, neighbor_limit int) !memory.ReflectionJob {
	capability := database.memory_capability(table_name, column_name) or {
		return error('memory capability not registered: ${table_name}.${column_name}')
	}
	spec := database.table_spec(table_name)!
	column := spec.table.column(column_name)!
	if column.typ != .markdown_ {
		return error('reflection job currently requires markdown column: ${column_name}')
	}
	session := database.open_session(branch_name)!
	ref := session.get_markdown_ref(mut database, table_name, primary_key, column_name)!
	targets := markdown_embedding_targets_from_ref(database, ref)!
	vector_progress('reflection job targets=${targets.len} source=${table_name}.${column_name} key=${primary_key.bytestr()}')
	if targets.len == 0 {
		return error('markdown column has no embedding targets: ${table_name}.${column_name}')
	}
	preferred_scope := reflection_preferred_scope(spec, capability)
	mut seed_targets := []memory.MarkdownEmbeddingTarget{}
	for target in targets {
		if target.scope == preferred_scope {
			seed_targets << target
		}
	}
	if seed_targets.len == 0 {
		seed_targets = targets.clone()
	}
	target_limit := vector_embedding_target_limit()
	if target_limit > 0 && seed_targets.len > target_limit {
		vector_progress('limit reflection seed targets ${seed_targets.len}->${target_limit} source=${table_name}.${column_name} key=${primary_key.bytestr()}')
		seed_targets = seed_targets[..target_limit].clone()
	}
	limit := if neighbor_limit > 0 { neighbor_limit } else { 8 }
	mut evidence_by_source := map[string]memory.ReflectionEvidence{}
	for seed_idx, seed in seed_targets {
		vector_progress('reflection seed ${seed_idx + 1}/${seed_targets.len} embed scope=${seed.scope} source=${table_name}.${column_name} key=${primary_key.bytestr()}')
		query_vector := engine.embed(seed.text)!
		vector_progress('reflection seed ${seed_idx + 1}/${seed_targets.len} query scope=${seed.scope} limit=${
			limit + 8}')
		hits := database.query_markdown_embedding_vector(query_vector, VectorSearchQuery{
			branch_name: branch_name
			limit:       limit + 8
			scope:       seed.scope
			scope_set:   true
		})!
		vector_progress('reflection seed ${seed_idx + 1}/${seed_targets.len} hits=${hits.len}')
		for hit in hits {
			if hit.table_name.len == 0 || hit.column_name.len == 0 {
				continue
			}
			if hit.table_name == table_name && hit.column_name == column_name
				&& hit.primary_key == primary_key {
				continue
			}
			key := memory.reflection_source_key(hit.table_name, hit.primary_key, hit.column_name)
			existing := evidence_by_source[key] or { memory.ReflectionEvidence{} }
			if existing.target_id.len > 0 && existing.score >= hit.score {
				continue
			}
			evidence_by_source[key] = memory.ReflectionEvidence{
				table_name:  hit.table_name
				primary_key: hit.primary_key.clone()
				column_name: hit.column_name
				target_id:   hit.target_id
				score:       hit.score
				scope:       hit.scope
				kind:        hit.kind
				anchor:      hit.anchor
				path_hint:   hit.path_hint
				text:        hit.text
			}
		}
	}
	mut evidence := []memory.ReflectionEvidence{}
	for key in evidence_by_source.keys() {
		evidence << evidence_by_source[key]
	}
	evidence.sort_with_compare(fn (a &memory.ReflectionEvidence, b &memory.ReflectionEvidence) int {
		if a.score > b.score {
			return -1
		}
		if a.score < b.score {
			return 1
		}
		a_key := memory.reflection_source_key(a.table_name, a.primary_key, a.column_name)
		b_key := memory.reflection_source_key(b.table_name, b.primary_key, b.column_name)
		if a_key < b_key {
			return -1
		}
		if a_key > b_key {
			return 1
		}
		return 0
	})
	if evidence.len > limit {
		evidence = evidence[..limit].clone()
	}
	return memory.ReflectionJob{
		branch_name:     branch_name
		table_name:      table_name
		primary_key:     primary_key.clone()
		column_name:     column_name
		reflection_kind: capability.options.reflection_kind
		seed_scope:      seed_targets[0].scope
		seed_anchor:     seed_targets[0].anchor
		seed_text:       reflection_seed_text(seed_targets)
		evidence:        evidence
	}
}

fn decode_memory_link_row(row TypedSchemaRow) !memory.MemoryLink {
	link_id := required_row_string(row, 'link_id')!
	link_kind := required_row_string(row, 'link_kind')!
	from_table_name := required_row_string(row, 'from_table_name')!
	from_primary_key_b64 := required_row_string(row, 'from_primary_key_b64')!
	from_column_name := optional_row_string(row, 'from_column_name')
	to_table_name := required_row_string(row, 'to_table_name')!
	to_primary_key_b64 := required_row_string(row, 'to_primary_key_b64')!
	to_column_name := optional_row_string(row, 'to_column_name')
	metadata_json := required_row_string(row, 'metadata_json')!
	derived_from_root_hash := required_row_string(row, 'derived_from_root_hash')!
	created_at := required_row_string(row, 'created_at')!
	return memory.MemoryLink{
		link_id:                link_id
		link_kind:              link_kind
		from_table_name:        from_table_name
		from_primary_key:       if from_primary_key_b64.len == 0 {
			[]u8{}
		} else {
			base64.decode(from_primary_key_b64)
		}
		from_column_name:       from_column_name
		to_table_name:          to_table_name
		to_primary_key:         if to_primary_key_b64.len == 0 {
			[]u8{}
		} else {
			base64.decode(to_primary_key_b64)
		}
		to_column_name:         to_column_name
		metadata_json:          metadata_json
		derived_from_root_hash: derived_from_root_hash
		created_at:             created_at
	}
}

fn required_row_string(row TypedSchemaRow, field string) !string {
	value := row.data.get(field)!
	return match value {
		string { value }
		else { error('expected string field: ${field}') }
	}
}

fn optional_row_string(row TypedSchemaRow, field string) string {
	value := row.data.get(field) or { return '' }
	return match value {
		string { value }
		else { '' }
	}
}

fn optional_row_int(row TypedSchemaRow, field string) int {
	value := row.data.get(field) or { return 0 }
	return match value {
		i64 { int(value) }
		else { 0 }
	}
}

fn decode_reflector_state_row(row TypedSchemaRow) !memory.ReflectorState {
	branch_name := required_row_string(row, 'branch_name')!
	return memory.ReflectorState{
		branch_name:              branch_name
		pending_writes:           optional_row_int(row, 'pending_writes')
		last_reflected_root_hash: optional_row_string(row, 'last_reflected_root_hash')
		last_reflected_at:        optional_row_string(row, 'last_reflected_at')
		updated_at:               optional_row_string(row, 'updated_at')
	}
}

fn decode_persisted_reflection(mut database PersistentDatabase, branch_name string, row TypedSchemaRow) !memory.ReplayReflectionHit {
	_ = branch_name
	reflection_id := required_row_string(row, 'reflection_id')!
	reflection_kind := required_row_string(row, 'reflection_kind')!
	title := required_row_string(row, 'title')!
	topic_key := optional_row_string(row, 'topic_key')
	derived_from_root_hash := required_row_string(row, 'derived_from_root_hash')!
	source_refs_raw := required_row_string(row, 'source_refs')!
	source_refs := memory.decode_reflection_source_refs(source_refs_raw)!
	summary_ref_value := row.data.get('summary_md')!
	summary_md := match summary_ref_value {
		MarkdownRef { database.load_markdown(summary_ref_value)! }
		else { return error('reflection summary_md must contain MarkdownRef payload') }
	}
	insight_value := row.data.get('insight_md') or { NullValue{} }
	insight_md := match insight_value {
		MarkdownRef { database.load_markdown(insight_value)! }
		else { '' }
	}
	return memory.ReplayReflectionHit{
		reflection_id:          reflection_id
		reflection_kind:        reflection_kind
		title:                  title
		summary_md:             summary_md
		insight_md:             insight_md
		topic_key:              topic_key
		score:                  0.0
		derived_from_root_hash: derived_from_root_hash
		source_refs:            source_refs
	}
}

pub fn (mut database PersistentDatabase) replay_query(mut engine memory.EmbeddingEngine, request memory.ReplayQueryRequest) !memory.ReplayQueryResult {
	if request.branch_name.len == 0 {
		return error('replay query requires branch_name')
	}
	if request.text.trim_space().len == 0 {
		return error('replay query requires text')
	}
	if !database.has_table('memory_links') || !database.has_table('memory_reflections') {
		return memory.ReplayQueryResult{}
	}
	seed_limit := if request.seed_limit > 0 { request.seed_limit } else { 4 }
	neighbor_limit := if request.neighbor_limit > 0 { request.neighbor_limit } else { 8 }
	reflection_limit := if request.reflection_limit > 0 { request.reflection_limit } else { 4 }
	source_hits := database.query_markdown_text_embeddings(mut engine, request.text, VectorSearchQuery{
		branch_name: request.branch_name
		limit:       seed_limit
		scope:       .path
		scope_set:   true
	})!
	// 使用 commit-scoped session 实现后视偏差隔离：如果指定了 as_of_commit_cid，
	// 只读取该 commit 时间点及之前存在的 memory_links 和 memory_reflections
	session_opts := if request.as_of_commit_cid.len > 0 {
		SessionOptions.for_commit(request.branch_name, request.as_of_commit_cid)
	} else {
		SessionOptions.for_branch(request.branch_name)
	}
	session := database.begin_session(session_opts)!
	link_rows := session.scan_table(mut database, 'memory_links', 0)!
	mut links := []memory.MemoryLink{cap: link_rows.len}
	for row in link_rows {
		links << decode_memory_link_row(row)!
	}
	mut evidence_by_key := map[string]memory.ReplayEvidenceHit{}
	mut candidate_keys := map[string]f64{}
	for hit in source_hits {
		key := memory.reflection_source_key(hit.table_name, hit.primary_key, hit.column_name)
		current := candidate_keys[key] or { -1.0 }
		if hit.score > current {
			candidate_keys[key] = hit.score
		}
		evidence_by_key[key] = memory.ReplayEvidenceHit{
			table_name:       hit.table_name
			primary_key:      hit.primary_key.clone()
			column_name:      hit.column_name
			score:            hit.score
			anchor:           hit.anchor
			path_hint:        hit.path_hint
			text:             hit.text
			via_link_kind:    'source_hit'
			source_target_id: hit.target_id
		}
	}
	for link in links {
		if link.link_kind != 'semantic_neighbor' {
			continue
		}
		from_key := memory.reflection_source_key(link.from_table_name, link.from_primary_key,
			link.from_column_name)
		base_score := candidate_keys[from_key] or { continue }
		metadata := memory.decode_memory_link_metadata(link.metadata_json) or { continue }
		to_key := memory.reflection_source_key(link.to_table_name, link.to_primary_key,
			link.to_column_name)
		score := if metadata.score > 0 { metadata.score } else { base_score }
		current := candidate_keys[to_key] or { -1.0 }
		if score > current {
			candidate_keys[to_key] = score
		}
		existing := evidence_by_key[to_key] or { memory.ReplayEvidenceHit{} }
		if existing.table_name.len > 0 && existing.score >= score {
			continue
		}
		evidence_by_key[to_key] = memory.ReplayEvidenceHit{
			table_name:       link.to_table_name
			primary_key:      link.to_primary_key.clone()
			column_name:      link.to_column_name
			score:            score
			anchor:           metadata.anchor
			path_hint:        metadata.path_hint
			text:             metadata.text
			via_link_kind:    'semantic_neighbor'
			source_target_id: metadata.target_id
		}
	}
	mut evidence_hits := []memory.ReplayEvidenceHit{}
	for key in evidence_by_key.keys() {
		evidence_hits << evidence_by_key[key]
	}
	evidence_hits.sort_with_compare(fn (a &memory.ReplayEvidenceHit, b &memory.ReplayEvidenceHit) int {
		if a.score > b.score {
			return -1
		}
		if a.score < b.score {
			return 1
		}
		a_key := memory.reflection_source_key(a.table_name, a.primary_key, a.column_name)
		b_key := memory.reflection_source_key(b.table_name, b.primary_key, b.column_name)
		if a_key < b_key {
			return -1
		}
		if a_key > b_key {
			return 1
		}
		return 0
	})
	if evidence_hits.len > neighbor_limit {
		evidence_hits = evidence_hits[..neighbor_limit].clone()
	}
	mut reflections_by_id := map[string]memory.ReplayReflectionHit{}
	mut reflection_scores := map[string]f64{}
	for link in links {
		if link.link_kind != 'derived_from' || link.from_table_name != 'memory_reflections' {
			continue
		}
		to_key := memory.reflection_source_key(link.to_table_name, link.to_primary_key,
			link.to_column_name)
		score := candidate_keys[to_key] or { continue }
		reflection_id := link.from_primary_key.bytestr()
		current_score := reflection_scores[reflection_id] or { -1.0 }
		if reflection_id !in reflections_by_id {
			row := session.get_row(mut database, 'memory_reflections', link.from_primary_key)!
			reflections_by_id[reflection_id] = decode_persisted_reflection(mut database,
				request.branch_name, row)!
		}
		if score > current_score {
			reflection_scores[reflection_id] = score
		}
	}
	mut reflections := []memory.ReplayReflectionHit{}
	for reflection_id, reflection in reflections_by_id {
		reflections << memory.ReplayReflectionHit{
			...reflection
			score: reflection_scores[reflection_id] or { 0.0 }
		}
	}
	reflections.sort_with_compare(fn (a &memory.ReplayReflectionHit, b &memory.ReplayReflectionHit) int {
		if a.score > b.score {
			return -1
		}
		if a.score < b.score {
			return 1
		}
		if a.reflection_id < b.reflection_id {
			return -1
		}
		if a.reflection_id > b.reflection_id {
			return 1
		}
		return 0
	})
	if reflections.len > reflection_limit {
		reflections = reflections[..reflection_limit].clone()
	}
	return memory.ReplayQueryResult{
		source_hits:   source_hits.map(memory.ReplaySourceHit{
			target_id:   it.target_id
			table_name:  it.table_name
			column_name: it.column_name
			primary_key: it.primary_key.clone()
			score:       it.score
			scope:       it.scope
			kind:        it.kind
			anchor:      it.anchor
			path_hint:   it.path_hint
			text:        it.text
		})
		evidence_hits: evidence_hits
		reflections:   reflections
	}
}

fn (mut database PersistentDatabase) replay_overview(mut engine memory.EmbeddingEngine, request memory.ReplayQueryRequest) !memory.ReplayOverview {
	result := database.replay_query(mut engine, request)!
	return memory.replay_overview(request.branch_name, result.evidence_hits, result.reflections)
}

pub fn (mut database PersistentDatabase) persist_markdown_reflection(branch_name string, table_name string, primary_key []u8, column_name string, mut engine memory.EmbeddingEngine, neighbor_limit int, input memory.ReflectionPersistInput, cfg ChunkConfig, meta CommitMeta) !memory.PersistedReflection {
	database.index_reflective_markdown_fields(branch_name, table_name, primary_key, mut
		engine)!
	job := database.build_markdown_reflection_job(branch_name, table_name, primary_key,
		column_name, mut engine, neighbor_limit)!
	return database.persist_reflection_job(job, input, cfg, meta)
}

pub fn (mut database PersistentDatabase) persist_prebuilt_reflection_job(job memory.ReflectionJob, input memory.ReflectionPersistInput, cfg ChunkConfig, meta CommitMeta) !memory.PersistedReflection {
	return database.persist_reflection_job(job, input, cfg, meta)
}

fn (mut database PersistentDatabase) persist_reflection_job(job memory.ReflectionJob, input memory.ReflectionPersistInput, cfg ChunkConfig, meta CommitMeta) !memory.PersistedReflection {
	if input.summary_md.trim_space().len == 0 {
		return error('reflection summary_md cannot be empty')
	}
	vector_progress('persist reflection ensure tables title=${input.title}')
	database.ensure_memory_reflections_table()!
	database.ensure_memory_links_table()!
	vector_progress('persist reflection root title=${input.title}')
	derived_from_root_hash := database.engine.root_cid_at_branch(job.branch_name)!
	vector_progress('persist reflection ingest summary title=${input.title}')
	summary_ref := database.ingest_markdown(input.summary_md)!
	insight_ref := if input.insight_md.trim_space().len > 0 {
		vector_progress('persist reflection ingest insight title=${input.title}')
		database.ingest_markdown(input.insight_md)!
	} else {
		MarkdownRef{}
	}
	reflection_id := rand.uuid_v4()
	created_at := current_datetime_string()
	source_refs := memory.reflection_job_source_refs(job)
	mut row := TypedRowData.new()
	row.set('reflection_id', reflection_id)
	reflection_kind := if input.reflection_kind.len > 0 { input.reflection_kind } else { job.reflection_kind }
	row.set('reflection_kind', reflection_kind)
	row.set('title', input.title)
	row.set('summary_md', summary_ref)
	if input.insight_md.trim_space().len > 0 {
		row.set('insight_md', insight_ref)
	} else {
		row.set('insight_md', NullValue{})
	}
	row.set('source_refs', memory.encode_reflection_source_refs(source_refs))
	if input.parent_ref.len > 0 {
		row.set('parent_ref', input.parent_ref)
	} else {
		row.set('parent_ref', NullValue{})
	}
	if input.topic_key.len > 0 {
		row.set('topic_key', input.topic_key)
	} else {
		row.set('topic_key', NullValue{})
	}
	row.set('derived_from_root_hash', derived_from_root_hash)
	if input.supersedes_reflection_id.len > 0 {
		row.set('supersedes_reflection_id', input.supersedes_reflection_id)
	} else {
		row.set('supersedes_reflection_id', NullValue{})
	}
	row.set('created_at', created_at)
	mut writes := TypedWriteSet.new()
	writes.put('memory_reflections', reflection_id.bytes(), row)
	links := memory.build_reflection_links(job, reflection_id, source_refs, derived_from_root_hash,
		created_at)
	for link in links {
		mut link_row := TypedRowData.new()
		link_row.set('link_id', link.link_id)
		link_row.set('link_kind', link.link_kind)
		link_row.set('from_table_name', link.from_table_name)
		link_row.set('from_primary_key_b64', base64.encode(link.from_primary_key))
		if link.from_column_name.len > 0 {
			link_row.set('from_column_name', link.from_column_name)
		} else {
			link_row.set('from_column_name', NullValue{})
		}
		link_row.set('to_table_name', link.to_table_name)
		link_row.set('to_primary_key_b64', base64.encode(link.to_primary_key))
		if link.to_column_name.len > 0 {
			link_row.set('to_column_name', link.to_column_name)
		} else {
			link_row.set('to_column_name', NullValue{})
		}
		link_row.set('metadata_json', link.metadata_json)
		link_row.set('derived_from_root_hash', link.derived_from_root_hash)
		link_row.set('created_at', link.created_at)
		writes.put('memory_links', link.link_id.bytes(), link_row)
	}
	vector_progress('persist reflection apply writes title=${input.title} links=${links.len}')
	database.apply_typed_write_set(job.branch_name, writes, cfg, meta)!
	vector_progress('persist reflection apply done title=${input.title} links=${links.len}')
	return memory.PersistedReflection{
		reflection_id:            reflection_id
		reflection_kind:          reflection_kind
		title:                    input.title
		summary_md:               input.summary_md
		insight_md:               input.insight_md
		source_refs:              source_refs
		parent_ref:               input.parent_ref
		topic_key:                input.topic_key
		derived_from_root_hash:   derived_from_root_hash
		supersedes_reflection_id: input.supersedes_reflection_id
		created_at:               created_at
		links:                    links
	}
}

// BatchedReflectionWrite 表示一次批量写入中的单张卡片数据
pub struct BatchedReflectionWrite {
pub:
	reflection_id  string
	reflection_row TypedRowData
	link_rows      []TypedRowData
	link_ids       []string
	cwd            string
	created_at     string
	derived_hash   string
}

// build_reflection_rows 构建卡片的 row 数据但不提交（用于批量写入）
pub fn (mut database PersistentDatabase) build_reflection_rows(job memory.ReflectionJob, input memory.ReflectionPersistInput) !BatchedReflectionWrite {
	if input.summary_md.trim_space().len == 0 {
		return error('reflection summary_md cannot be empty')
	}
	database.ensure_memory_reflections_table()!
	database.ensure_memory_links_table()!
	derived_from_root_hash := database.engine.root_cid_at_branch(job.branch_name)!
	summary_ref := database.ingest_markdown(input.summary_md)!
	insight_ref := if input.insight_md.trim_space().len > 0 {
		database.ingest_markdown(input.insight_md)!
	} else {
		MarkdownRef{}
	}
	reflection_id := rand.uuid_v4()
	created_at := current_datetime_string()
	source_refs := memory.reflection_job_source_refs(job)
	mut row := TypedRowData.new()
	row.set('reflection_id', reflection_id)
	reflection_kind := if input.reflection_kind.len > 0 { input.reflection_kind } else { job.reflection_kind }
	row.set('reflection_kind', reflection_kind)
	row.set('title', input.title)
	row.set('summary_md', summary_ref)
	if input.insight_md.trim_space().len > 0 {
		row.set('insight_md', insight_ref)
	} else {
		row.set('insight_md', NullValue{})
	}
	row.set('source_refs', memory.encode_reflection_source_refs(source_refs))
	if input.parent_ref.len > 0 {
		row.set('parent_ref', input.parent_ref)
	} else {
		row.set('parent_ref', NullValue{})
	}
	if input.topic_key.len > 0 {
		row.set('topic_key', input.topic_key)
	} else {
		row.set('topic_key', NullValue{})
	}
	row.set('derived_from_root_hash', derived_from_root_hash)
	if input.supersedes_reflection_id.len > 0 {
		row.set('supersedes_reflection_id', input.supersedes_reflection_id)
	} else {
		row.set('supersedes_reflection_id', NullValue{})
	}
	row.set('created_at', created_at)
	links := memory.build_reflection_links(job, reflection_id, source_refs, derived_from_root_hash,
		created_at)
	mut link_rows := []TypedRowData{cap: links.len}
	mut link_ids := []string{cap: links.len}
	for link in links {
		mut link_row := TypedRowData.new()
		link_row.set('link_id', link.link_id)
		link_row.set('link_kind', link.link_kind)
		link_row.set('from_table_name', link.from_table_name)
		link_row.set('from_primary_key_b64', base64.encode(link.from_primary_key))
		if link.from_column_name.len > 0 {
			link_row.set('from_column_name', link.from_column_name)
		} else {
			link_row.set('from_column_name', NullValue{})
		}
		link_row.set('to_table_name', link.to_table_name)
		link_row.set('to_primary_key_b64', base64.encode(link.to_primary_key))
		if link.to_column_name.len > 0 {
			link_row.set('to_column_name', link.to_column_name)
		} else {
			link_row.set('to_column_name', NullValue{})
		}
		link_row.set('metadata_json', link.metadata_json)
		link_row.set('derived_from_root_hash', link.derived_from_root_hash)
		link_row.set('created_at', link.created_at)
		link_rows << link_row
		link_ids << link.link_id
	}
	// 从 job 推断 cwd（通过 session 查找）
	mut cwd := ''
	if job.branch_name.len > 0 {
		// cwd 由调用者通过 anchor 设置，这里暂空
	}
	return BatchedReflectionWrite{
		reflection_id:  reflection_id
		reflection_row: row
		link_rows:      link_rows
		link_ids:       link_ids
		cwd:            cwd
		created_at:     created_at
		derived_hash:   derived_from_root_hash
	}
}

fn reflection_preferred_scope(spec TypedTableSpec, capability MemoryCapabilityDef) memory.MarkdownEmbeddingScope {
	if capability.options.embedding_index.len > 0 {
		for index in spec.indexes {
			if index.name != capability.options.embedding_index {
				continue
			}
			if index.embedding_scope == memory.MarkdownEmbeddingScope.path.str() {
				return .path
			}
			return .block
		}
	}
	return .path
}

fn reflection_seed_text(targets []memory.MarkdownEmbeddingTarget) string {
	mut parts := []string{cap: targets.len}
	for target in targets {
		parts << target.text
	}
	return parts.join('\n\n')
}

pub fn (mut database PersistentDatabase) save_scene_block(branch_name string, block memory.SceneBlock, cfg ChunkConfig, meta CommitMeta) ! {
	database.ensure_scene_blocks_table()!
	mut row := TypedRowData.new()
	row.set('scene_id', block.scene_id)
	if block.repo.len > 0 {
		row.set('repo', block.repo)
	} else {
		row.set('repo', NullValue{})
	}
	if block.cwd.len > 0 {
		row.set('cwd', block.cwd)
	} else {
		row.set('cwd', NullValue{})
	}
	if block.topic.len > 0 {
		row.set('topic', block.topic)
	} else {
		row.set('topic', NullValue{})
	}
	if block.workflow.len > 0 {
		row.set('workflow', block.workflow)
	} else {
		row.set('workflow', NullValue{})
	}
	row.set('time_start', block.time_start)
	row.set('time_end', block.time_end)
	row.set('atomic_memory_ids', json2.encode(block.atomic_memory_ids))
	if block.metadata_json.len > 0 {
		row.set('metadata_json', block.metadata_json)
	} else {
		row.set('metadata_json', NullValue{})
	}
	created_at := if block.created_at.len > 0 { block.created_at } else { current_datetime_string() }
	updated_at := if block.updated_at.len > 0 { block.updated_at } else { current_datetime_string() }
	row.set('created_at', created_at)
	row.set('updated_at', updated_at)

	mut writes := TypedWriteSet.new()
	writes.put('scene_blocks', block.scene_id.bytes(), row)
	database.apply_typed_write_set(branch_name, writes, cfg, meta)!
}

pub fn (mut database PersistentDatabase) save_memory_link(branch_name string, link memory.MemoryLink, cfg ChunkConfig, meta CommitMeta) ! {
	database.ensure_memory_links_table()!
	mut link_row := TypedRowData.new()
	link_row.set('link_id', link.link_id)
	link_row.set('link_kind', link.link_kind)
	link_row.set('from_table_name', link.from_table_name)
	link_row.set('from_primary_key_b64', base64.encode(link.from_primary_key))
	if link.from_column_name.len > 0 {
		link_row.set('from_column_name', link.from_column_name)
	} else {
		link_row.set('from_column_name', NullValue{})
	}
	link_row.set('to_table_name', link.to_table_name)
	link_row.set('to_primary_key_b64', base64.encode(link.to_primary_key))
	if link.to_column_name.len > 0 {
		link_row.set('to_column_name', link.to_column_name)
	} else {
		link_row.set('to_column_name', NullValue{})
	}
	link_row.set('metadata_json', link.metadata_json)
	link_row.set('derived_from_root_hash', link.derived_from_root_hash)
	link_row.set('created_at', link.created_at)

	mut writes := TypedWriteSet.new()
	writes.put('memory_links', link.link_id.bytes(), link_row)
	database.apply_typed_write_set(branch_name, writes, cfg, meta)!
}

pub fn (mut database PersistentDatabase) get_scene_block(branch_name string, scene_id string) !memory.SceneBlock {
	database.ensure_scene_blocks_table()!
	session := database.open_session(branch_name)!
	row := session.get_row(mut database, 'scene_blocks', scene_id.bytes())!
	return decode_scene_block_row(row)!
}

pub fn (mut database PersistentDatabase) list_scene_blocks(branch_name string) ![]memory.SceneBlock {
	return database.list_scene_blocks_at(branch_name, '')
}

pub fn (mut database PersistentDatabase) list_scene_blocks_at(branch_name string, commit_cid string) ![]memory.SceneBlock {
	database.ensure_scene_blocks_table()!
	session_opts := if commit_cid.len > 0 {
		SessionOptions.for_commit(branch_name, commit_cid)
	} else {
		SessionOptions.for_branch(branch_name)
	}
	session := database.begin_session(session_opts)!
	rows := session.scan_table(mut database, 'scene_blocks', 0) or { []TypedSchemaRow{} }
	mut out := []memory.SceneBlock{}
	for row in rows {
		out << decode_scene_block_row(row)!
	}
	return out
}

fn decode_scene_block_row(row TypedSchemaRow) !memory.SceneBlock {
	scene_id := required_row_string(row, 'scene_id')!
	repo := optional_row_string(row, 'repo')
	cwd := optional_row_string(row, 'cwd')
	topic := optional_row_string(row, 'topic')
	workflow := optional_row_string(row, 'workflow')
	time_start := required_row_string(row, 'time_start')!
	time_end := required_row_string(row, 'time_end')!
	atomic_memory_ids_raw := required_row_string(row, 'atomic_memory_ids')!
	atomic_memory_ids := json2.decode[[]string](atomic_memory_ids_raw)! or { []string{} }
	metadata_json := optional_row_string(row, 'metadata_json')
	created_at := required_row_string(row, 'created_at')!
	updated_at := required_row_string(row, 'updated_at')!
	return memory.SceneBlock{
		scene_id: scene_id
		repo: repo
		cwd: cwd
		topic: topic
		workflow: workflow
		time_start: time_start
		time_end: time_end
		atomic_memory_ids: atomic_memory_ids
		metadata_json: metadata_json
		created_at: created_at
		updated_at: updated_at
	}
}

pub fn (mut database PersistentDatabase) save_persona_profile(branch_name string, profile memory.PersonaProfile, cfg ChunkConfig, meta CommitMeta) ! {
	database.ensure_persona_profiles_table()!
	mut row := TypedRowData.new()
	row.set('persona_id', profile.persona_id)
	row.set('preference_kind', profile.preference_kind)
	row.set('content', profile.content)
	created_at := if profile.created_at.len > 0 { profile.created_at } else { current_datetime_string() }
	row.set('created_at', created_at)

	mut writes := TypedWriteSet.new()
	writes.put('persona_profiles', profile.persona_id.bytes(), row)
	database.apply_typed_write_set(branch_name, writes, cfg, meta)!
}

pub fn (mut database PersistentDatabase) list_persona_profiles(branch_name string) ![]memory.PersonaProfile {
	return database.list_persona_profiles_at(branch_name, '')
}

pub fn (mut database PersistentDatabase) list_persona_profiles_at(branch_name string, commit_cid string) ![]memory.PersonaProfile {
	database.ensure_persona_profiles_table()!
	session_opts := if commit_cid.len > 0 {
		SessionOptions.for_commit(branch_name, commit_cid)
	} else {
		SessionOptions.for_branch(branch_name)
	}
	session := database.begin_session(session_opts)!
	rows := session.scan_table(mut database, 'persona_profiles', 0) or { []TypedSchemaRow{} }
	mut out := []memory.PersonaProfile{}
	for row in rows {
		out << decode_persona_profile_row(row)!
	}
	return out
}

pub fn (mut database PersistentDatabase) delete_persona_profile(branch_name string, persona_id string, cfg ChunkConfig, meta CommitMeta) ! {
	database.ensure_persona_profiles_table()!
	mut writes := TypedWriteSet.new()
	writes.delete('persona_profiles', persona_id.bytes())
	database.apply_typed_write_set(branch_name, writes, cfg, meta)!
}

fn decode_persona_profile_row(row TypedSchemaRow) !memory.PersonaProfile {
	persona_id := required_row_string(row, 'persona_id')!
	preference_kind := required_row_string(row, 'preference_kind')!
	content := required_row_string(row, 'content')!
	created_at := required_row_string(row, 'created_at')!
	return memory.PersonaProfile{
		persona_id: persona_id
		preference_kind: preference_kind
		content: content
		created_at: created_at
	}
}

// reflection_evolution_chain 沿 parent_ref 链回溯，构建一条记忆的完整演化链
// depth=0 是查询起点的 reflection_id，depth=1 是其 parent，以此类推
pub fn (mut database PersistentDatabase) reflection_evolution_chain(branch_name string, reflection_id string) !memory.ReflectionEvolutionChain {
	if !database.has_table('memory_reflections') {
		return memory.ReflectionEvolutionChain{
			root_reflection_id: reflection_id
			nodes: []memory.ReflectionEvolutionNode{}
		}
	}
	session := database.open_session(branch_name)!
	mut nodes := []memory.ReflectionEvolutionNode{}
	mut current_id := reflection_id
	mut depth := 0
	mut visited := map[string]bool{} // 防止 parent_ref 形成环
	max_depth := 128 // 安全上限
	for current_id.len > 0 && depth <= max_depth {
		if current_id in visited {
			break
		}
		visited[current_id] = true
		row := session.get_row(mut database, 'memory_reflections', current_id.bytes()) or {
			// 引用的 parent_ref 对应的卡片可能已被删除或不存在
			break
		}
		node := decode_reflection_evolution_node(mut database, row, depth)!
		current_id = node.parent_ref
		nodes << node
		depth++
	}
	return memory.ReflectionEvolutionChain{
		root_reflection_id: reflection_id
		nodes: nodes
	}
}

// reflection_supersede_graph 构建围绕一条记忆的更替关系图
// 向上追溯：当前卡片更替了谁（supersedes_reflection_id 链）
// 向下追溯：谁更替了当前卡片（扫描所有卡片中 supersedes_reflection_id 指向当前卡片的）
pub fn (mut database PersistentDatabase) reflection_supersede_graph(branch_name string, reflection_id string) !memory.ReflectionSupersedeGraph {
	if !database.has_table('memory_reflections') {
		return memory.ReflectionSupersedeGraph{
			root_reflection_id: reflection_id
			nodes: map[string]memory.ReflectionSupersedeNode{}
		}
	}
	session := database.open_session(branch_name)!
	all_rows := session.scan_table(mut database, 'memory_reflections', 0) or { []TypedSchemaRow{} }
	// 构建 reflection_id -> row 的索引
	mut row_by_id := map[string]TypedSchemaRow{}
	for row in all_rows {
		id := optional_row_string(row, 'reflection_id')
		if id.len > 0 {
			row_by_id[id] = row
		}
	}
	// 构建 superseded_by 反向索引
	mut superseded_by := map[string][]string{}
	for id, row in row_by_id {
		supersedes := optional_row_string(row, 'supersedes_reflection_id')
		if supersedes.len > 0 {
			superseded_by[supersedes] << id
		}
	}
	// 收集相关节点：从 reflection_id 向上追溯 + 向下展开
	mut nodes := map[string]memory.ReflectionSupersedeNode{}
	mut queue := []string{}
	mut visited := map[string]bool{}
	queue << reflection_id
	// 向上追溯 supersedes 链
	mut upstream_id := reflection_id
	max_upstream := 64
	for step := 0; step < max_upstream; step += 1 {
		row := row_by_id[upstream_id] or { break }
		supersedes := optional_row_string(row, 'supersedes_reflection_id')
		if supersedes.len == 0 {
			break
		}
		if supersedes in visited {
			break
		}
		visited[supersedes] = true
		queue << supersedes
		upstream_id = supersedes
	}
	// 向下收集被更替的节点
	mut i := 0
	for i < queue.len {
		id := queue[i]
		for child_id in superseded_by[id] {
			if child_id !in visited {
				visited[child_id] = true
				queue << child_id
			}
		}
		i++
	}
	// 构建所有相关节点
	for id in queue {
		row := row_by_id[id] or { continue }
		node := decode_reflection_supersede_node(row, superseded_by)!
		nodes[id] = node
	}
	return memory.ReflectionSupersedeGraph{
		root_reflection_id: reflection_id
		nodes: nodes
	}
}

fn decode_reflection_evolution_node(mut database PersistentDatabase, row TypedSchemaRow, depth int) !memory.ReflectionEvolutionNode {
	reflection_id := required_row_string(row, 'reflection_id')!
	reflection_kind := required_row_string(row, 'reflection_kind')!
	title := required_row_string(row, 'title')!
	parent_ref := optional_row_string(row, 'parent_ref')
	topic_key := optional_row_string(row, 'topic_key')
	derived_from_root_hash := required_row_string(row, 'derived_from_root_hash')!
	supersedes_reflection_id := optional_row_string(row, 'supersedes_reflection_id')
	created_at := required_row_string(row, 'created_at')!
	source_refs_raw := required_row_string(row, 'source_refs')!
	source_refs := memory.decode_reflection_source_refs(source_refs_raw)!
	summary_ref_value := row.data.get('summary_md')!
	summary_md := match summary_ref_value {
		MarkdownRef { database.load_markdown(summary_ref_value)! }
		else { '' }
	}
	insight_value := row.data.get('insight_md') or { NullValue{} }
	insight_md := match insight_value {
		MarkdownRef { database.load_markdown(insight_value)! }
		else { '' }
	}
	return memory.ReflectionEvolutionNode{
		reflection_id:            reflection_id
		reflection_kind:          reflection_kind
		title:                    title
		summary_md:               summary_md
		insight_md:               insight_md
		topic_key:                topic_key
		parent_ref:               parent_ref
		derived_from_root_hash:   derived_from_root_hash
		supersedes_reflection_id: supersedes_reflection_id
		created_at:               created_at
		source_count:             source_refs.len
		depth:                    depth
	}
}

fn decode_reflection_supersede_node(row TypedSchemaRow, superseded_by map[string][]string) !memory.ReflectionSupersedeNode {
	reflection_id := required_row_string(row, 'reflection_id')!
	title := required_row_string(row, 'title')!
	reflection_kind := required_row_string(row, 'reflection_kind')!
	topic_key := optional_row_string(row, 'topic_key')
	supersedes_reflection_id := optional_row_string(row, 'supersedes_reflection_id')
	created_at := required_row_string(row, 'created_at')!
	by_ids := superseded_by[reflection_id] or { []string{} }
	return memory.ReflectionSupersedeNode{
		reflection_id:            reflection_id
		title:                    title
		reflection_kind:          reflection_kind
		topic_key:                topic_key
		supersedes_reflection_id: supersedes_reflection_id
		superseded_by_ids:        by_ids
		created_at:               created_at
		active:                   by_ids.len == 0
	}
}

// scene_block_card_timeline 通过回溯 commit 历史重建场景块的卡片添加时间线
// 不依赖物理 memory_chain 链接，直接基于 pollydb 的 commit 不可变历史
pub fn (mut database PersistentDatabase) scene_block_card_timeline(branch_name string, scene_id string, max_commits int) !memory.SceneBlockCardTimeline {
	if !database.has_table('scene_blocks') {
		return memory.SceneBlockCardTimeline{
			scene_id: scene_id
		}
	}
	// 1. 获取当前场景块的最新状态
	current_block := database.get_scene_block(branch_name, scene_id) or {
		return memory.SceneBlockCardTimeline{
			scene_id: scene_id
		}
	}
	// 2. 获取分支 commit 历史
	limit := if max_commits > 0 { max_commits } else { 512 }
	mut commits := database.branch_log(branch_name, limit)!
	if commits.len == 0 {
		return memory.SceneBlockCardTimeline{
			scene_id:         scene_id
			repo:             current_block.repo
			cwd:              current_block.cwd
			topic:            current_block.topic
			current_card_ids: current_block.atomic_memory_ids.clone()
			total_commits:    0
		}
	}
	// 3. 翻转 commit 列表，从最旧到最新
	mut ordered := []Commit{}
	for i := commits.len - 1; i >= 0; i-- {
		ordered << commits[i]
	}
	// 4. 遍历每个 commit，检查 scene_block 的变化
	mut seen_cards := map[string]bool{}
	mut events := []memory.SceneCardAdditionEvent{}
	mut matching_commits := 0
	for commit in ordered {
		mut reader := database.snapshot_table_reader_for_commit(commit.cid, 'scene_blocks') or {
			// 这个 commit 中 scene_blocks 表尚未存在
			continue
		}
		row := reader.get_row(scene_id.bytes()) or {
			// 这个 commit 中该场景块尚未创建
			continue
		}
		matching_commits++
		atomic_ids_raw := optional_row_string_from_reader(row, 'atomic_memory_ids')
		if atomic_ids_raw.len == 0 {
			continue
		}
		card_ids := json2.decode[[]string](atomic_ids_raw)! or { []string{} }
		for pos, card_id in card_ids {
			if card_id in seen_cards {
				continue
			}
			seen_cards[card_id] = true
			events << memory.SceneCardAdditionEvent{
				reflection_id:  card_id
				commit_cid:     commit.cid
				commit_message: commit.meta.message
				commit_author:  commit.meta.author
				commit_time:    commit.meta.timestamp
				position:       pos
			}
		}
	}
	return memory.SceneBlockCardTimeline{
		scene_id:         scene_id
		repo:             current_block.repo
		cwd:              current_block.cwd
		topic:            current_block.topic
		current_card_ids: current_block.atomic_memory_ids.clone()
		events:           events
		total_commits:    commits.len
		matching_commits: matching_commits
	}
}

fn optional_row_string_from_reader(row TypedSchemaRow, field string) string {
	value := row.data.get(field) or { return '' }
	return match value {
		string { value }
		else { '' }
	}
}
