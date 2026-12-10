module storage

import memory

fn test_parse_yaml_ddl_text_builds_sessions_spec() {
	ddl := '
schema_version: 1
tables:
  - name: sessions
    primary_key: [id]
    columns:
      - name: id
        type: string
        nullable: false
      - name: title
        type: string
        nullable: false
      - name: updated_at
        type: datetime
        nullable: false
      - name: archived
        type: bool
        nullable: false
      - name: entry_count
        type: i64
        nullable: false
    indexes:
      - name: updated_at_idx
        kind: column
        column: updated_at
      - name: updated_at_cover_idx
        kind: covering
        column: updated_at
'
	file := parse_yaml_ddl_text(ddl) or { panic(err) }
	assert file.schema_version == 1
	assert file.tables.len == 1
	spec := file.table_spec('sessions') or { panic(err) }
	assert spec.name() == 'sessions'
	assert spec.table.primary_key == ['id']
	assert spec.table.columns.len == 5
	assert spec.indexes.len == 2
	assert spec.indexes[0].name == 'updated_at_idx'
	assert spec.indexes[0].column == 'updated_at'
	assert !spec.indexes[0].stores_row
	assert spec.indexes[1].name == 'updated_at_cover_idx'
	assert spec.indexes[1].stores_row
}

fn test_parse_yaml_ddl_text_builds_projections_and_memory_capabilities() {
	ddl := '
schema_version: 1
tables:
  - name: docs
    primary_key: [id]
    columns:
      - name: id
        type: string
        nullable: false
      - name: body
        type: markdown
        nullable: false
    indexes:
      - name: body_vec_idx
        kind: embedding_markdown
        column: body
        scope: path
        profile: bge-small
aggregate_projections:
  - name: count(docs.body.links)
    table_name: docs
    column_name: body
    kind: count_field_selector
    plugin: markdown
    selector: links
    priority: 120
    cost_hint: low
memory_capabilities:
  - table_name: docs
    column_name: body
    embedding_index: body_vec_idx
    reflection_kind: summary
    replay_anchor: true
    link_evidence_blocks: true
    link_semantic_neighbors: false
'
	file := parse_yaml_ddl_text(ddl) or { panic(err) }
	assert file.aggregate_projections.len == 1
	assert file.memory_capabilities.len == 1

	projections := file.aggregate_projection_defs() or { panic(err) }
	assert projections.len == 1
	assert projections[0].name == 'count(docs.body.links)'
	assert projections[0].table_name == 'docs'
	assert projections[0].column_name == 'body'
	assert projections[0].field_projection_plugin() == 'markdown'
	assert projections[0].field_projection_selector() == 'links'
	assert projections[0].priority == 120
	assert projections[0].cost_hint == .low

	capabilities := file.memory_capability_defs() or { panic(err) }
	assert capabilities.len == 1
	assert capabilities[0].table_name == 'docs'
	assert capabilities[0].column_name == 'body'
	assert capabilities[0].options.embedding_index == 'body_vec_idx'
	assert capabilities[0].options.reflection_kind == 'summary'
	assert capabilities[0].options.replay_anchor
	assert capabilities[0].options.link_evidence_blocks
	assert !capabilities[0].options.link_semantic_neighbors

	spec := file.table_spec('docs') or { panic(err) }
	assert spec.indexes.len == 1
	assert spec.indexes[0].is_embedding()
	assert spec.indexes[0].embedding_scope == memory.MarkdownEmbeddingScope.path.str()
}

fn test_yaml_ddl_preserves_declared_column_widths() ! {
	file := parse_yaml_ddl_text('
schema_version: 1
tables:
  - name: typed_values
    primary_key: [id]
    columns:
      - name: id
        type: i64
        integer_bits: 16
      - name: tag
        type: string
        character_width: 2
        fixed_characters: true
')!
	spec := file.table_spec('typed_values')!
	assert spec.table.column('id')!.integer_bits == 16
	tag := spec.table.column('tag')!
	assert tag.character_width == 2
	assert tag.fixed_characters
}

fn test_yaml_ddl_builds_sql_timestamp_precision_and_rejects_bad_native_values() ! {
	ddl := '
schema_version: 1
tables:
  - name: events
    primary_key: [id]
    columns:
      - name: id
        type: i64
      - name: observed_at
        type: string
        sql_temporal_kind: timestamp_with_time_zone
        sql_temporal_precision: 3
'
	file := parse_yaml_ddl_text(ddl)!
	spec := file.table_spec('events')!
	column := spec.table.column('observed_at')!
	assert column.sql_temporal_kind == .timestamp_with_time_zone
	assert column.sql_temporal_precision == 3
	TypedValueEncoder.validate(column, '2024-02-29 00:01:02.003-00:30')!
	for invalid in ['2024-02-30 00:01:02.003-00:30', '2024-02-29 00:01:02.03-00:30',
		'2024-02-29 00:01:02.003-00:60', '2024-02-29 00:01:02.003'] {
		mut rejected := false
		TypedValueEncoder.validate(column, invalid) or { rejected = true }
		assert rejected
	}
}

fn test_yaml_ddl_builds_sql_fixed_point_precision_and_scale() ! {
	ddl := '
schema_version: 1
tables:
  - name: ledger
    primary_key: [id]
    columns:
      - name: id
        type: i64
      - name: amount
        type: string
        sql_fixed_kind: decimal
        sql_fixed_precision: 28
        sql_fixed_scale: 8
'
	file := parse_yaml_ddl_text(ddl)!
	spec := file.table_spec('ledger')!
	column := spec.table.column('amount')!
	assert column.sql_fixed_kind == .decimal
	assert column.sql_fixed_precision == 28
	assert column.sql_fixed_scale == 8
	TypedValueEncoder.validate(column, '-12345678901234567890.12345678')!
	for invalid in ['-0.00000000', '1.123456789', '100000000000000000000.00000000', ''] {
		mut rejected := false
		TypedValueEncoder.validate(column, invalid) or { rejected = true }
		assert rejected
	}
}
