module main

import agentview
import json2
import os
import memory
import memorydb
import pollylink
import pollysql
import query as queryapi
import storage
import time
import strconv
import term

struct PollyDbCli {
mut:
	args         []string
	json_output bool
}

struct CliRootContext {
	root_dir       string
	default_branch string
	branches       []string
	next_idx       int
}

struct CliDbContext {
	root_dir       string
	default_branch string
	branch         string
	next_idx       int
}

struct CliSyncPeerContext {
	root_dir       string
	default_branch string
	branch         string
	next_idx       int
}

struct CliField {
	label string
	value string
}

struct SchemaUpdatePreviewTableDto {
	table_name       string
	kind             string
	added_indexes    []string
	mismatch_reasons []string
	existing_indexes int
	incoming_indexes int
}

struct SchemaUpdatePreviewDto {
	ddl_path         string
	tables           []string
	new_tables       int
	additive_indexes int
	unchanged        int
	aggregate_projections int
	memory_capabilities   int
	has_changes      bool
	has_mismatches   bool
	preview          []SchemaUpdatePreviewTableDto
	aggregate_projection_preview []SchemaResourcePreviewDto
	memory_capability_preview   []SchemaResourcePreviewDto
}

struct SchemaUpdatePlanActionDto {
	table_name   string
	subject_kind string
	subject_name string
	kind         string
	detail       string
}

struct SchemaUpdatePlanTableDto {
	table_name       string
	preview_kind     string
	mismatch_reasons []string
	actions          []SchemaUpdatePlanActionDto
}

struct SchemaUpdatePlanDto {
	ddl_path     string
	tables       []string
	create_table int
	add_index    int
	register_projector int
	register_memory_capability int
	noop         int
	blocked      int
	has_changes  bool
	has_blockers bool
	plan         []SchemaUpdatePlanTableDto
	aggregate_projection_actions []SchemaUpdatePlanActionDto
	memory_capability_actions    []SchemaUpdatePlanActionDto
}

struct RegisterSchemaResultDto {
	ddl_path       string
	tables         []string
	status         string
	reason         string
	create_table   int
	add_index      int
	register_projector int
	register_memory_capability int
	noop           int
	blocked        int
	projectors     int
	memory_caps    int
	index_rebuild  string
	changed_tables []string
	plan           []SchemaUpdatePlanTableDto
	aggregate_projection_actions []SchemaUpdatePlanActionDto
	memory_capability_actions    []SchemaUpdatePlanActionDto
}

struct SchemaResourcePreviewDto {
	subject_kind string
	subject_name string
	table_name   string
	changed      bool
	blocked      bool
	reason       string
}

struct SchemaTableColumnDto {
	name       string
	typ        string
	nullable   bool
	aggregate  string
	modifiers  []string
	enum_values []string
}

struct SchemaTableIndexDto {
	name           string
	target         string
	mode           string
	stored_columns []string
}

struct SchemaTableDto {
	name        string
	primary_key []string
	columns     []SchemaTableColumnDto
	indexes     []SchemaTableIndexDto
}

struct SchemaAggregateProjectionDto {
	name                     string
	table_name               string
	column_name              string
	aggregate                string
	source_json_path         string
	source_markdown_selector string
	priority                 int
	cost_hint                string
}

struct SchemaMemoryCapabilityDto {
	table_name               string
	column_name              string
	enabled                  bool
	embedding_index          string
	reflection_kind          string
	replay_anchor            bool
	link_evidence_blocks     bool
	link_semantic_neighbors  bool
}

struct SchemaDescribeDto {
	ddl_path              string
	tables                []string
	table_specs           []SchemaTableDto
	aggregate_projections []SchemaAggregateProjectionDto
	memory_capabilities   []SchemaMemoryCapabilityDto
}

struct SchemaValidationDto {
	ddl_path              string
	tables                []string
	aggregate_projections int
	memory_capabilities   int
	status                string
}

struct CliSyncExecution {
	session  storage.SyncSession
	exchange storage.SyncExchange
	policy   storage.SyncNegotiationPolicy
}

fn PollyDbCli.new(args []string) PollyDbCli {
	mut normalized := args.clone()
	if normalized.len > 0 && normalized[0] == '--' {
		normalized = normalized[1..].clone()
	}
	mut filtered := []string{}
	mut json_output := false
	for arg in normalized {
		if arg == '--json' {
			json_output = true
			continue
		}
		filtered << arg
	}
	return PollyDbCli{
		args:        filtered
		json_output: json_output
	}
}

fn cli_repository_metadata_path(root_dir string) string {
	return os.join_path(root_dir, '.pollydb', 'repo.meta')
}

fn cli_head_path(root_dir string) string {
	return os.join_path(root_dir, '.pollydb', 'HEAD')
}

fn cli_get_current_branch(root_dir string, fallback string) string {
	head_path := cli_head_path(root_dir)
	if os.exists(head_path) {
		content := os.read_file(head_path) or { return fallback }
		trimmed := content.trim_space()
		if trimmed.len > 0 {
			return trimmed
		}
	}
	return fallback
}

fn cli_set_current_branch(root_dir string, branch string) ! {
	layout_dir := cli_repository_layout_dir(root_dir)
	if !os.is_dir(layout_dir) {
		os.mkdir_all(layout_dir) or {
			return error('failed to create .pollydb dir: ${err.msg()}')
		}
	}
	head_path := cli_head_path(root_dir)
	os.write_file(head_path, branch + '\n') or {
		return error('failed to write current branch to .pollydb/HEAD: ${err.msg()}')
	}
}

fn cli_repository_layout_dir(root_dir string) string {
	return os.join_path(root_dir, '.pollydb')
}

fn cli_has_repository(root_dir string) bool {
	return os.exists(cli_repository_metadata_path(root_dir))
}

fn cli_has_repository_layout(root_dir string) bool {
	return os.is_dir(cli_repository_layout_dir(root_dir))
}

fn cli_looks_like_path(raw string) bool {
	return raw.starts_with('/') || raw.starts_with('./') || raw.starts_with('../')
		|| raw.contains('/')
}

fn cli_looks_like_url(raw string) bool {
	return raw.starts_with('http://') || raw.starts_with('https://')
}

fn cli_sidecar_auth_token() string {
	return os.getenv('POLLYHUB_TOKEN')
}

fn cli_memory_embedding_model_path() !string {
	model_path := os.getenv('POLLYDB_MEMORY_EMBEDDING_MODEL').trim_space()
	if model_path.len == 0 {
		return error('missing embedding model path; set POLLYDB_MEMORY_EMBEDDING_MODEL')
	}
	return model_path
}

fn cli_memory_generation_model_path() !string {
	model_path := os.getenv('POLLYDB_MEMORY_GENERATION_MODEL').trim_space()
	if model_path.len == 0 {
		return error('missing generation model path; set POLLYDB_MEMORY_GENERATION_MODEL')
	}
	return model_path
}

fn cli_memory_use_heuristic_distill() bool {
	return os.getenv('POLLYDB_MEMORY_FAST_DISTILL').trim_space() in ['1', 'true', 'yes']
}

fn cli_memory_preview_only() bool {
	return os.getenv('POLLYDB_MEMORY_PREVIEW').trim_space() in ['1', 'true', 'yes']
}

fn cli_memory_preview_reason_counts(counts map[string]int) string {
	if counts.len == 0 {
		return ''
	}
	mut parts := []string{}
	for reason, count in counts {
		parts << '${reason}:${count}'
	}
	parts.sort()
	return parts.join(', ')
}

fn cli_memory_preview_join(items []string) string {
	if items.len == 0 {
		return ''
	}
	return items.join(', ')
}

fn cli_open_repository(root_dir string) !storage.Repository {
	return storage.Repository.open_published(cli_repository_metadata_path(root_dir))
}

fn cli_title(text string) string {
	cols, _ := term.get_terminal_size()
	width := if cols > 0 { cols } else { 80 }
	label := term.bold(term.bright_cyan(text))
	plain := term.strip_ansi(text)
	prefix := '── '
	suffix_gap := ' '
	mut remaining := width - prefix.len - suffix_gap.len - plain.len
	if remaining < 8 {
		remaining = 8
	}
	return '${cli_dim(prefix)}${label}${suffix_gap}${cli_dim('─'.repeat(remaining))}'
}

fn cli_dim(text string) string {
	return term.bright_black(text)
}

fn cli_success(text string) string {
	return term.bright_green(text)
}

fn cli_warn(text string) string {
	return term.bright_yellow(text)
}

fn cli_info(text string) string {
	return term.bright_blue(text)
}

fn cli_empty(label string, detail string) string {
	mut fields := [
		CliField{'status', cli_dim(label)},
	]
	if detail.len > 0 {
		fields << CliField{'detail', cli_dim(detail)}
	}
	return cli_render_fields('Empty', fields)
}

fn cli_pad_right(text string, width int) string {
	plain := term.strip_ansi(text)
	if plain.len >= width {
		return plain
	}
	return plain + ' '.repeat(width - plain.len)
}

fn cli_truncate(text string, width int) string {
	plain := term.strip_ansi(text)
	if width <= 0 {
		return ''
	}
	if plain.len <= width {
		return plain
	}
	if width <= 1 {
		return plain[..width]
	}
	if width <= 10 {
		return plain[..width - 1] + '…'
	}
	left := (width - 1) / 2
	right := width - 1 - left
	return plain[..left] + '…' + plain[plain.len - right..]
}

fn cli_fit_cell(text string, width int) string {
	return cli_pad_right(cli_truncate(text, width), width)
}

fn cli_render_table(headers []string, rows [][]string) string {
	if headers.len == 0 {
		return ''
	}
	cols, _ := term.get_terminal_size()
	max_width := if cols > 0 { cols } else { 100 }
	mut widths := []int{len: headers.len}
	for idx, header in headers {
		widths[idx] = term.strip_ansi(header).len
	}
	for row in rows {
		for idx, cell in row {
			plain_len := term.strip_ansi(cell).len
			if idx < widths.len && plain_len > widths[idx] {
				widths[idx] = plain_len
			}
		}
	}
	min_col_width := 6
	mut total_width := 1
	for width in widths {
		total_width += width + 3
	}
	for total_width > max_width {
		mut widest_idx := -1
		mut widest := 0
		for idx, width in widths {
			if width > widest && width > min_col_width {
				widest = width
				widest_idx = idx
			}
		}
		if widest_idx < 0 {
			break
		}
		widths[widest_idx]--
		total_width--
	}
	mut segments := []string{cap: widths.len}
	for width in widths {
		segments << '─'.repeat(width + 2)
	}
	top := '┌' + segments.join('┬') + '┐'
	sep := '├' + segments.join('┼') + '┤'
	bottom := '└' + segments.join('┴') + '┘'
	mut lines := []string{}
	lines << cli_dim(top)
	mut header_cells := []string{cap: headers.len}
	for idx, header in headers {
		header_cells << ' ' + term.bold(cli_fit_cell(header, widths[idx])) + ' '
	}
	lines << '│' + header_cells.join('│') + '│'
	lines << cli_dim(sep)
	for row in rows {
		mut cells := []string{cap: headers.len}
		for idx in 0 .. headers.len {
			cell := if idx < row.len { row[idx] } else { '' }
			cells << ' ' + cli_fit_cell(cell, widths[idx]) + ' '
		}
		lines << '│' + cells.join('│') + '│'
	}
	lines << cli_dim(bottom)
	return lines.join('\n')
}

fn cli_render_fields(title string, fields []CliField) string {
	mut width := 0
	for field in fields {
		if field.label.len > width {
			width = field.label.len
		}
	}
	mut lines := []string{}
	if title.len > 0 {
		lines << cli_title(title)
	}
	for field in fields {
		lines << '${term.bold(cli_pad_right(field.label, width))}  ${field.value}'
	}
	return lines.join('\n')
}

fn cli_render_field_card(title string, fields []CliField) string {
	if fields.len == 0 {
		return cli_render_fields(title, fields)
	}
	mut label_width := 0
	mut value_width := 0
	for field in fields {
		if field.label.len > label_width {
			label_width = field.label.len
		}
		value_len := term.strip_ansi(field.value).len
		if value_len > value_width {
			value_width = value_len
		}
	}
	label_width = if label_width < 10 { 10 } else { label_width }
	value_width = if value_width < 8 { 8 } else { value_width }
	mut lines := []string{}
	if title.len > 0 {
		lines << cli_title(title)
	}
	top := '┌' + '─'.repeat(label_width + 2) + '┬' + '─'.repeat(value_width + 2) + '┐'
	sep := '├' + '─'.repeat(label_width + 2) + '┼' + '─'.repeat(value_width + 2) + '┤'
	bottom := '└' + '─'.repeat(label_width + 2) + '┴' + '─'.repeat(value_width + 2) + '┘'
	lines << cli_dim(top)
	for idx, field in fields {
		label := term.bold(cli_pad_right(field.label, label_width))
		value := cli_fit_cell(field.value, value_width)
		lines << '│ ${label} │ ${value} │'
		if idx < fields.len - 1 {
			lines << cli_dim(sep)
		}
	}
	lines << cli_dim(bottom)
	return lines.join('\n')
}

fn cli_render_rows(title string, spec storage.TypedTableSpec, rows []storage.TypedSchemaRow) string {
	mut headers := ['pk']
	for column in spec.table.columns {
		headers << column.name
	}
	mut table_rows := [][]string{cap: rows.len}
	for row in rows {
		mut cells := []string{cap: headers.len}
		cells << row.primary_key.bytestr()
		for column in spec.table.columns {
			if !row.data.has(column.name) {
				cells << '<unset>'
				continue
			}
			value := row.data.get(column.name) or {
				cells << '<unset>'
				continue
			}
			cells << format_column_value(value)
		}
		table_rows << cells
	}
	mut lines := []string{}
	if title.len > 0 {
		lines << cli_title(title)
	}
	lines << cli_render_table(headers, table_rows)
	return lines.join('\n')
}

fn cli_render_query_rows(title string, spec storage.TypedTableSpec, rows []queryapi.QueryRow) string {
	mut headers := ['pk']
	for column in spec.table.columns {
		headers << column.name
	}
	mut table_rows := [][]string{cap: rows.len}
	for row in rows {
		mut cells := []string{cap: headers.len}
		cells << row.primary_key.bytestr()
		for column in spec.table.columns {
			if !row.data.has(column.name) {
				cells << '<unset>'
				continue
			}
			value := row.data.get(column.name) or {
				cells << '<unset>'
				continue
			}
			cells << value.display_string()
		}
		table_rows << cells
	}
	mut lines := []string{}
	if title.len > 0 {
		lines << cli_title(title)
	}
	lines << cli_render_table(headers, table_rows)
	return lines.join('\n')
}

fn cli_render_status_report(report storage.PersistentDatabaseStatusReport) string {
	mut lines := []string{}
	lines << cli_render_field_card('Repository', [
		CliField{'root', report.root_dir},
		CliField{'default_branch', report.default_branch},
		CliField{'catalog', if report.catalog_exists {
			cli_success('present')
		} else {
			cli_warn('missing')
		}},
		CliField{'repository', if report.repository_exists {
			cli_success('present')
		} else {
			cli_warn('missing')
		}},
		CliField{'branches', report.branch_count.str()},
		CliField{'tables', report.registered_tables.str()},
		CliField{'projectors', report.registered_projectors.str()},
	])
	lines << ''
	lines << cli_render_field_card('Durability', [
		CliField{'data_durable', if report.data_durable {
			cli_success('true')
		} else {
			cli_warn('false')
		}},
		CliField{'index_snapshots_fresh', if report.index_snapshots_fresh {
			cli_success('true')
		} else {
			cli_warn('false')
		}},
		CliField{'checkpoint_journal', if report.checkpoint_journal_exists {
			cli_warn('present')
		} else {
			cli_dim('none')
		}},
		CliField{'node_index_entries', report.node_index_entries.str()},
		CliField{'commit_index_entries', report.commit_index_entries.str()},
	])
	if report.branches.len > 0 {
		lines << ''
		mut branch_rows := [][]string{cap: report.branches.len}
		for branch in report.branches {
			branch_rows << [branch]
		}
		lines << cli_title('Branches')
		lines << cli_render_table(['name'], branch_rows)
	}
	return lines.join('\n')
}

fn cli_render_commit(title string, commit storage.Commit) string {
	return cli_render_field_card(title, [
		CliField{'commit', commit.cid},
		CliField{'root', commit.root_cid},
		CliField{'parents', commit.parent_cids.len.str()},
		CliField{'author', commit.meta.author},
		CliField{'message', commit.meta.message},
		CliField{'timestamp', commit.meta.timestamp.str()},
	])
}

fn cli_render_merge_preview(preview storage.RootHashMergePreview) string {
	mut lines := []string{}
	lines << cli_render_field_card('Merge Preview', [
		CliField{'ours_branch', preview.ours_branch},
		CliField{'theirs_branch', preview.theirs_branch},
		CliField{'base_commit', preview.base_commit_cid},
		CliField{'base_root', preview.base_root_cid},
		CliField{'ours_commit', preview.ours_commit_cid},
		CliField{'ours_root', preview.ours_root_cid},
		CliField{'theirs_commit', preview.theirs_commit_cid},
		CliField{'theirs_root', preview.theirs_root_cid},
		CliField{'fast_forward', preview.fast_forward.str()},
		CliField{'ours_unchanged', preview.ours_unchanged.str()},
		CliField{'theirs_unchanged', preview.theirs_unchanged.str()},
		CliField{'conflicts', preview.conflicts.str()},
		CliField{'changed_keys', preview.changed_keys.str()},
		CliField{'changed_subtrees', preview.changed_subtrees.str()},
	])
	return lines.join('\n')
}

fn cli_render_merge_report(report storage.RootHashMergeReport) string {
	mut lines := []string{}
	lines << cli_render_merge_preview(report.preview)
	if report.table_stats.len > 0 {
		mut table_rows := [][]string{cap: report.table_stats.len}
		for stat in report.table_stats {
			table_rows << [
				stat.table_name,
				stat.row_changes.str(),
				stat.index_changes.str(),
				stat.conflict_changes.str(),
			]
		}
		lines << ''
		lines << cli_title('Table Changes')
		lines << cli_render_table(['table', 'row_changes', 'index_changes', 'conflicts'],
			table_rows)
	}
	if report.conflict_keys.len > 0 {
		mut conflict_rows := [][]string{cap: report.conflict_keys.len}
		for conflict in report.conflict_keys {
			conflict_rows << [
				conflict.key,
				if conflict.table_name.len > 0 { conflict.table_name } else { '-' },
				if conflict.index_name.len > 0 { conflict.index_name } else { '-' },
			]
		}
		lines << ''
		lines << cli_title('Conflict Preview')
		lines << cli_render_table(['key', 'table', 'index'], conflict_rows)
	}
	return lines.join('\n')
}

fn (cli PollyDbCli) usage() string {
	return 'Usage:
  # Git-like Porcelain Commands
  polly pr list [--state open|closed|all]
  polly pr create --title TITLE [--body TEXT] [--head OWN_FORK] [--sha COMMIT]
  polly pr diff ID [--table schema.table [--side source|target] [--page N]]
  polly pr view|comments|reviews ID
  polly pr comment ID --table schema.table --key KEY --body TEXT [--field FIELD] [--side source|target] [--page N]
  polly pr reply ID --thread THREAD --body TEXT
  polly pr resolve|reopen-thread ID --thread THREAD
  polly pr approve ID [--choices FILE] [--body TEXT]
  polly pr reject|request-changes ID --body TEXT
  polly pr close|withdraw|resubmit|reopen ID
  polly pr merge ID
  All pr commands accept --repo URL (or POLLY_REPO) and --json. Set POLLYHUB_TOKEN.
  polly compare [root_dir] BASE...HEAD [--json]
  polly remote compare REPO_URL BASE...HEAD [--json]
  polly sql [--engine pollytree] [root_dir] [branch] <sql>
  polly sql --engine file <path> [<sql>]
  polly sql --engine memory [<sql>]
  polly init [--engine pollytree] [root_dir] [branch]
  polly init --engine file <path>
  polly init --engine memory [<sql>]
  polly meta [path|list|history <database_id>]
  polly backup create <archive>
  polly backup restore <archive> --meta-dir <new-directory>
  polly status [root_dir]
  polly log [root_dir] [branch]
  polly show [commit|branch]
  polly branch [create <name> [from]]
  polly switch <branch> (or switch -b <new_branch>)
  polly checkout <branch>
  polly merge <branch>

  polly schema validate <ddl_path>
  polly schema describe [ddl_path]
  polly schema plan <ddl_path>
  polly schema apply <ddl_path>
  polly schema rebuild-indexes

  polly table list
  polly table show <table>
  polly table create <table> <pk> <columns>

  polly row put <table> <pk> <fields>
  polly row get <table> <pk>
  polly row delete <table> <pk>
  polly row scan <table> [limit]

  polly query index <table> <index> <val>
  polly query prefix <table> <index> <prefix>
  polly query fts <table> <column> <query>
  polly query count <table>
  polly query sum <table> <column>

  polly json set <table> <pk> <col> <path> <type> <val>
  polly json null <table> <pk> <col> <path>
  polly json delete <table> <pk> <col> <path>
  polly json patch <table> <pk> <col> <updates>

  polly projector list
  polly projector add <name> <table> <column>
  polly projector refresh

  polly sync push <peer_root>
  polly sync pull <peer_root>
  polly sync push --config <path> --route <name>
  polly sync pull --config <path> --route <name>
  polly sync recommend <peer_root>

  polly remote repos <sidecar_url>
  polly remote open <sidecar_url> <repo>
  polly remote branches <sidecar_url> [repo]
  polly remote log <sidecar_url> [repo] [branch]

  # Engine & Legacy Direct Commands
  polly init [root_dir] [branch]
  polly checkpoint [root_dir] [branch] [mode]
  polly compact [root_dir]
  polly refresh-index-snapshots [root_dir] [branch]
  polly sync-push [root_dir] [branch] <peer_root_dir> [peer_branch] [policy]
  polly sync-pull [root_dir] [branch] <peer_root_dir> [peer_branch] [policy]
  polly recommend-sync-policy [root_dir] [branch] <peer_root_dir> [peer_branch] [simulated_rtt_ms]
  polly sync-push-sidecar [root_dir] [branch] <sidecar_url> [target_branch] [policy]
  polly sync-pull-sidecar [root_dir] [branch] <sidecar_url> [source_branch] [policy]
  polly sidecar-repos <sidecar_url>
  polly sidecar-repo-summaries <sidecar_url> [limit]
  polly sidecar-global-activity <sidecar_url> [limit]
  polly sidecar-open-repo <sidecar_url> <repo_name> [default_branch]
  polly sidecar-governance-status <sidecar_url>
  polly sidecar-branches <sidecar_url> [repo_name]
  polly sidecar-branch-status <sidecar_url> [repo_name] <branch>
  polly sidecar-init-governance <storage_root> <actor> <token>
  polly sidecar-grant-repo <storage_root> <repo_name> <actor> <role>
  polly sidecar-set-repo-policy <storage_root> <repo_name> <allow_push_to_default> <require_auto_merge> [default_sync_policy]
  polly sidecar-set-branch-policy <storage_root> <repo_name> <branch_name> <allow_push> <require_auto_merge> [default_sync_policy]
  polly sidecar-set-rate-limit <storage_root> <requests_per_minute>
  polly sidecar-audit-log <storage_root> [limit]
  polly sidecar-repo-activity <sidecar_url> [repo_name] [limit]
  polly sidecar-branch-activity <sidecar_url> [repo_name] <branch>
  polly sidecar-branch-log <sidecar_url> [repo_name] <branch> [limit]
  polly status [root_dir] [branch]
  polly inspect [root_dir] [branch]
  polly branches [root_dir] [branch]
  polly create-branch [root_dir] <new_branch> [from_branch]
  polly checkout [root_dir] [branch]
  polly show-branch [root_dir] [branch]
  polly log [root_dir] [branch] [limit]
  polly merge-base [root_dir] <left_branch> <right_branch>
  polly merge-preview [root_dir] <ours_branch> <theirs_branch>
  polly merge-report [root_dir] <ours_branch> <theirs_branch> [conflict_limit]
  polly merge-branch [root_dir] <ours_branch> <theirs_branch> [strategy]
  polly tables [root_dir] [branch]
  polly describe-table [root_dir] [branch] <table_name>
  polly export-catalog [root_dir] [branch]
  polly register-table [root_dir] [branch] <table_name> <primary_key_csv> <columns_csv> [indexes_csv]
  polly create-table [root_dir] [branch] <table_name> <primary_key_csv> <columns_csv> [indexes_csv]
  polly preview-schema-update [root_dir] [branch] <ddl_path> [tables_csv]
  polly plan-schema-update [root_dir] [branch] <ddl_path> [tables_csv]
  polly rebuild-indexes [root_dir] [branch] [tables_csv]
  polly projectors [root_dir] [branch]
  polly register-aggregate-projection [root_dir] [branch] <name> <table_name> <column_name> [json_path] [priority] [cost_hint]
  polly refresh-aggregate-projections [root_dir] [branch] [policy] [limit]
  polly put-row [root_dir] [branch] <table_name> <primary_key> <field_values_csv>
  polly set-json-path [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path> <value_type> <value>
  polly null-json-path [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path>
  polly delete-json-path [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path>
  polly patch-json-paths [root_dir] [branch] <table_name> <primary_key> <json_column> <updates_csv>
  polly get-row [root_dir] [branch] <table_name> <primary_key>
  polly delete-row [root_dir] [branch] <table_name> <primary_key>
  polly count-rows [root_dir] [branch] <table_name>
  polly count-rows-range [root_dir] [branch] <table_name> <start_primary_key> <end_primary_key>
  polly sum-column [root_dir] [branch] <table_name> <column_name>
  polly sum-column-range [root_dir] [branch] <table_name> <column_name> <start_primary_key> <end_primary_key>
  polly scan-table [root_dir] [branch] <table_name> [limit]
  polly lookup-index [root_dir] [branch] <table_name> <index_name> <value> [limit]
  polly scan-index-between [root_dir] [branch] <table_name> <index_name> <start_value> <end_value> [limit]
  polly scan-index-after [root_dir] [branch] <table_name> <index_name> <value> [limit]
  polly scan-index-before [root_dir] [branch] <table_name> <index_name> <value> [limit]
  polly scan-index [root_dir] [branch] <table_name> <index_name> <value> [start_primary_key] [limit]
  polly prefix-index [root_dir] [branch] <table_name> <index_name> <prefix> [limit]
  polly prefix-index-projected [root_dir] [branch] <table_name> <index_name> <prefix> <columns_csv> [limit]
  polly query-fts-preview [root_dir] [branch] <table_name> <column_name> <scope> <kind> <terms_csv> [select_columns_csv] [limit]
  polly query-fts [root_dir] [branch] <table_name> <column_name> <scope> <kind> <terms_csv> [select_columns_csv] [limit]
  polly distill-agentview-memory [root_dir] [branch] [max_jobs] [neighbor_limit] [min_evidence] [recent_sessions] [candidate_limit] [candidate_offset]
  polly extract-agentview-memory [root_dir] [branch] <query_text> [seed_limit] [neighbor_limit] [reflection_limit]

Repository:
  init     Initialize a polly repository if needed and print its status.
  checkpoint  Persist the current durable boundary and print its status.
  compact     Losslessly reclaim unreachable/duplicate chunks and rebuild compact indexes without modifying any commit history.
  refresh-index-snapshots  Publish the latest sidecar index snapshots without forcing a full checkpoint.
  sync-push  Push one branch into another local polly repository using Polly-Sync.
  sync-pull  Pull one branch from another local polly repository using Polly-Sync.
  recommend-sync-policy  Estimate the best Polly-Sync negotiation policy for a peer repository.
  sync-push-sidecar  Push one branch into a Polly-Link Sidecar-backed repository.
  sync-pull-sidecar  Pull one branch from a Polly-Link Sidecar-backed repository.
  sidecar-repos  List repositories currently hosted by one Polly-Link Sidecar.
  sidecar-repo-summaries  Show recent activity summaries for all repositories on one Polly-Link Sidecar.
  sidecar-global-activity  Show recent branch-head activity across all repositories on one Polly-Link Sidecar.
  sidecar-open-repo  Open or initialize one repository namespace on a Polly-Link Sidecar.
  sidecar-governance-status  Show auth, rate-limit skeleton, and recent audit activity for one Polly-Link Sidecar.
  sidecar-branches  List branches for one Sidecar repository namespace with merge/projector status.
  sidecar-branch-status  Show one branch status summary from a Sidecar repository namespace.
  sidecar-init-governance  Initialize local Polly-Hub governance with one global admin token.
  sidecar-grant-repo  Grant one actor reader|writer|admin access to one repo namespace.
  sidecar-set-repo-policy  Set one repo policy for default-branch push, auto-merge, and default sync negotiation.
  sidecar-set-branch-policy  Set one branch policy override for push, merge requirement, and default sync negotiation.
  sidecar-set-rate-limit  Set one Sidecar-wide request-per-minute limit skeleton.
  sidecar-audit-log  Show recent local Polly-Hub audit entries.
  sidecar-repo-activity  Show recent branch head activity for one Sidecar repository namespace.
  sidecar-branch-activity  Show one branch head summary from a Sidecar repository namespace.
  sidecar-branch-log  Show recent commits for one branch on a Sidecar repository namespace.
  status   Open a polly repository and print the current status report.
  inspect  Inspect a polly repository directory without keeping it open.

Branches and Merge:
  branches  List branches and their head commits.
  create-branch  Create a branch from another branch head.
  checkout  Print the current branch head commit.
  show-branch  Print the branch head and current status details.
  log  Print branch commit history, newest first.
  merge-base  Print the merge-base commit for two branches.
  merge-preview  Print a root-hash 3-way merge preview for two branches.
  merge-report  Print a merge preview plus per-table change and conflict summary.
  merge-branch  Merge one branch into another, optionally auto-resolving conflicts.

Catalog and Projectors:
  tables   List registered typed tables.
  describe-table  Print one registered table schema and indexes.
  export-catalog  Print all registered table schemas.
  register-table  Register or update a typed table in the catalog, including additive index updates.
  create-table  Alias for register-table.
  register-schema  Register or update typed tables from one YAML DDL file, with optional tables_csv subset.
  preview-schema-update  Preview whether one YAML DDL file would create tables, add indexes, or hit schema mismatch.
  plan-schema-update  Print the concrete table and index actions that schema apply would attempt.
  validate-schema  Validate one YAML DDL file and print the compiled table summary.
  describe-schema  Print one YAML DDL file as compiled typed table specs.
  rebuild-indexes  Rebuild secondary indexes for all tables or one tables_csv subset.
  projectors  List registered aggregate projectors and their branch state.
  register-aggregate-projection  Register one aggregate projector in the catalog.
  refresh-aggregate-projections  Recompute aggregate projector virtual roots and advance branch metadata.

Data and Aggregates:
  put-row  Upsert one typed row using the registered table schema.
  set-json-path  Update one scalar json path inside one row.
  null-json-path  Set one json path to null.
  delete-json-path  Delete one json path.
  patch-json-paths  Apply multiple json path set/delete/null updates.
  get-row  Load one typed row by primary key.
  delete-row  Delete one row by primary key.
  count-rows  Count rows in one table, using aggregate metadata when available.
  count-rows-range  Count rows over a primary-key range.
  sum-column  Sum one i64 column, using declared aggregate metadata when available.
  sum-column-range  Sum one i64 column over a primary-key range.
  scan-table  Print rows from a table in primary-key order.
  lookup-index  Print rows matching one secondary-index value.
  scan-index-between  Scan rows whose secondary-index value falls between two sortable values.
  scan-index-after  Scan rows whose secondary-index value is greater than one sortable value.
  scan-index-before  Scan rows whose secondary-index value is less than one sortable value.
  scan-index  Scan rows for one index value with optional primary-key continuation.
  prefix-index  Scan rows for a string/bytes index prefix.
  prefix-index-projected  Scan rows for a covering string/bytes index prefix and decode only selected columns.
  query-fts-preview  Print planner preview for one lightweight Markdown FTS query.
  query-fts  Execute one lightweight Markdown FTS query and print ranked rows plus hit explanations.
  distill-agentview-memory  Distill AgentView `entries.content_md` into replayable memory reflections using local llama.cpp models.
  extract-agentview-memory  Query distilled AgentView memory, linked evidence, and source hits.

Defaults:
  root_dir defaults to the current working directory.
  branch defaults to the repository default_branch from .pollydb/repo.meta.
  checkpoint mode defaults to full.
  high-throughput group commit defaults to aggregate projector policy stale_one.

Context resolution:
  For most data and catalog commands, you can omit root_dir and branch when you run inside a repository directory.
  Explicit command-line root_dir and branch still win over auto-resolved context.

Quick Start:
  polly init
  polly create-table users id "id:string,name:string,email:string?,created_at:datetime:current_timestamp,updated_at:datetime:current_timestamp:auto_update" "email_idx:email"
  polly register-schema ./agentview/codex_schema.yml
  polly preview-schema-update ./agentview/codex_schema.yml
  polly plan-schema-update ./agentview/codex_schema.yml
  polly register-schema ./agentview/codex_schema.yml sessions,entries
  polly put-row users u-001 "id=u-001,name=Ada,email=ada@example.com"
  polly get-row users u-001
  polly describe-table users

Branch Workflow:
  polly create-branch feature
  polly branches
  polly merge-preview main feature
  polly merge-report main feature

JSON Workflow:
  polly create-table items id "id:string,meta:json,updated_at:datetime:current_timestamp:auto_update" "kind_idx:meta.kind:string:covering"
  polly set-json-path items 001 meta kind string alpha
  polly patch-json-paths items 001 meta "kind=string:beta,enabled=bool:true,legacy=delete"
  polly prefix-index-projected items kind_idx al "meta" 10
  polly query-fts notes body heading prefix intro title 5

Formats:
  primary_key_csv: id or id,tenant_id
  columns_csv: id:string,status:enum(active|draft),meta:json or total:i64:sum
  datetime column modifiers: created_at:datetime:current_timestamp or updated_at:datetime:current_timestamp:auto_update
  indexes_csv: email_idx:email or meta_kind:meta.kind:string or meta_enabled:meta.enabled:bool:covering or -
  aggregate projector: register-aggregate-projection ... sum_metrics metrics id
  aggregate json projector: register-aggregate-projection ... sum_payload metrics payload amount.total
  aggregate projector priority: optional integer, larger means refresh earlier
  aggregate projector cost_hint: optional low|medium|high, lower means refresh earlier at same priority
  field_values_csv: id=001,name=Ada,meta={"kind":"alpha","enabled":true},active=true
  json path update: set-json-path ... meta kind.code string beta
  json patch updates_csv: kind.code=string:beta,enabled=null,legacy=delete

Merge strategy:
  ours | theirs

Checkpoint mode:
  full | data_only

Sync negotiation policy:
  regular | manifest_depth1 | manifest_depth2 | auto

Aggregate projection refresh policy:
  none | stale_one | stale_up_to | stale_all

Environment:
  POLLYHUB_TOKEN  Bearer token automatically used for sidecar-* and sync-*-sidecar commands.
  POLLYDB_MEMORY_EMBEDDING_MODEL  Local embedding GGUF used by distill/extract AgentView memory commands.
  POLLYDB_MEMORY_GENERATION_MODEL  Local generation GGUF used by distill-agentview-memory.
  POLLYDB_MEMORY_FAST_DISTILL  Set to 1 to use heuristic reflection text generation instead of llama.cpp generation.
  POLLYDB_MEMORY_PREVIEW  Set to 1 to preview AgentView memory cards without persisting reflections.

Output:
  --json  Emit machine-readable JSON for compare and schema preview/plan/register commands.
'
}

fn (mut cli PollyDbCli) normalize_porcelain_args() {
	if cli.args.len == 0 {
		return
	}
	cmd := cli.args[0]
	if cmd == 'switch' {
		return
	}
	if cmd == 'schema' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'validate' {
				cli.args = ['validate-schema'].clone()
				cli.args << rest
			}
			'describe' {
				cli.args = ['describe-schema'].clone()
				cli.args << rest
			}
			'plan' {
				cli.args = ['plan-schema-update'].clone()
				cli.args << rest
			}
			'apply' {
				cli.args = ['register-schema'].clone()
				cli.args << rest
			}
			'rebuild-indexes' {
				cli.args = ['rebuild-indexes'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'table' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'list' {
				cli.args = ['tables'].clone()
				cli.args << rest
			}
			'show' {
				cli.args = ['describe-table'].clone()
				cli.args << rest
			}
			'create' {
				cli.args = ['create-table'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'row' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'put' {
				cli.args = ['put-row'].clone()
				cli.args << rest
			}
			'get' {
				cli.args = ['get-row'].clone()
				cli.args << rest
			}
			'delete' {
				cli.args = ['delete-row'].clone()
				cli.args << rest
			}
			'scan' {
				cli.args = ['scan-table'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'query' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'index' {
				cli.args = ['lookup-index'].clone()
				cli.args << rest
			}
			'prefix' {
				cli.args = ['prefix-index'].clone()
				cli.args << rest
			}
			'fts' {
				cli.args = ['query-fts'].clone()
				cli.args << rest
			}
			'count' {
				cli.args = ['count-rows'].clone()
				cli.args << rest
			}
			'sum' {
				cli.args = ['sum-column'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'json' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'set' {
				cli.args = ['set-json-path'].clone()
				cli.args << rest
			}
			'null' {
				cli.args = ['null-json-path'].clone()
				cli.args << rest
			}
			'delete' {
				cli.args = ['delete-json-path'].clone()
				cli.args << rest
			}
			'patch' {
				cli.args = ['patch-json-paths'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'projector' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'list' {
				cli.args = ['projectors'].clone()
				cli.args << rest
			}
			'add' {
				cli.args = ['register-aggregate-projection'].clone()
				cli.args << rest
			}
			'refresh' {
				cli.args = ['refresh-aggregate-projections'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'sync' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'push' {
				cli.args = ['sync-push'].clone()
				cli.args << rest
			}
			'pull' {
				cli.args = ['sync-pull'].clone()
				cli.args << rest
			}
			'recommend' {
				cli.args = ['recommend-sync-policy'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'remote' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'repos' {
				cli.args = ['sidecar-repos'].clone()
				cli.args << rest
			}
			'open' {
				cli.args = ['sidecar-open-repo'].clone()
				cli.args << rest
			}
			'branches' {
				cli.args = ['sidecar-branches'].clone()
				cli.args << rest
			}
			'branch' {
				cli.args = ['sidecar-branch-status'].clone()
				cli.args << rest
			}
			'log' {
				cli.args = ['sidecar-branch-log'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'branch' && cli.args.len > 1 {
		sub := cli.args[1]
		rest := cli.args[2..].clone()
		match sub {
			'create' {
				cli.args = ['create-branch'].clone()
				cli.args << rest
			}
			else {}
		}
		return
	}
	if cmd == 'branch' && cli.args.len == 1 {
		cli.args = ['branches'].clone()
		return
	}
	if cmd == 'show' && cli.args.len == 1 {
		cli.args = ['show-branch'].clone()
		return
	}
	if cmd == 'merge' && cli.args.len > 1 {
		sub := cli.args[1]
		if sub in ['base', 'preview', 'report', 'branch'] && cli.args.len > 2 {
			rest := cli.args[2..].clone()
			cli.args = ['merge-' + sub]
			cli.args << rest
		} else if cli.args.len > 2 {
			cli.args[0] = 'merge-branch'
		}
	}
}

fn (mut cli PollyDbCli) run() ! {
	cli.normalize_porcelain_args()
	if cli.args.len == 0 {
		println(cli.usage())
		return
	}
	command := cli.args[0]
	if command == 'pr' { return cli.run_pr() }
	if command == 'compare' || (command == 'remote' && cli.args.len > 1 && cli.args[1] == 'compare') {
		return cli.run_compare(command == 'remote')
	}
	if command == 'backup' {
		return cli.run_backup()
	}
	if command == 'sql' {
		return cli.run_sql()
	}
	if command == 'switch' {
		return cli.run_switch()
	}
	if command == 'meta' {
		return cli.run_meta()
	}
	if command == 'init' {
		return cli.run_init()
	}
	if command == 'checkpoint' {
		return cli.run_checkpoint()
	}
	if command == 'compact' {
		return cli.run_compact()
	}
	if command == 'refresh-index-snapshots' {
		return cli.run_refresh_index_snapshots()
	}
	if command == 'sync-push' {
		return cli.run_sync_push()
	}
	if command == 'sync-pull' {
		return cli.run_sync_pull()
	}
	if command == 'recommend-sync-policy' {
		return cli.run_recommend_sync_policy()
	}
	if command == 'sync-push-sidecar' {
		return cli.run_sync_push_sidecar()
	}
	if command == 'sync-pull-sidecar' {
		return cli.run_sync_pull_sidecar()
	}
	if command == 'sidecar-repos' {
		return cli.run_sidecar_repos()
	}
	if command == 'sidecar-repo-summaries' {
		return cli.run_sidecar_repo_summaries()
	}
	if command == 'sidecar-global-activity' {
		return cli.run_sidecar_global_activity()
	}
	if command == 'sidecar-open-repo' {
		return cli.run_sidecar_open_repo()
	}
	if command == 'sidecar-governance-status' {
		return cli.run_sidecar_governance_status()
	}
	if command == 'sidecar-branches' {
		return cli.run_sidecar_branches()
	}
	if command == 'sidecar-branch-status' {
		return cli.run_sidecar_branch_status()
	}
	if command == 'sidecar-init-governance' {
		return cli.run_sidecar_init_governance()
	}
	if command == 'sidecar-grant-repo' {
		return cli.run_sidecar_grant_repo()
	}
	if command == 'sidecar-set-repo-policy' {
		return cli.run_sidecar_set_repo_policy()
	}
	if command == 'sidecar-set-branch-policy' {
		return cli.run_sidecar_set_branch_policy()
	}
	if command == 'sidecar-set-rate-limit' {
		return cli.run_sidecar_set_rate_limit()
	}
	if command == 'sidecar-audit-log' {
		return cli.run_sidecar_audit_log()
	}
	if command == 'sidecar-repo-activity' {
		return cli.run_sidecar_repo_activity()
	}
	if command == 'sidecar-branch-activity' {
		return cli.run_sidecar_branch_activity()
	}
	if command == 'sidecar-branch-log' {
		return cli.run_sidecar_branch_log()
	}
	if command == 'status' {
		return cli.run_status()
	}
	if command == 'inspect' {
		return cli.run_inspect()
	}
	if command == 'branches' {
		return cli.run_branches()
	}
	if command == 'create-branch' {
		return cli.run_create_branch()
	}
	if command == 'checkout' {
		return cli.run_checkout()
	}
	if command == 'show-branch' {
		return cli.run_show_branch()
	}
	if command == 'log' {
		return cli.run_log()
	}
	if command == 'merge-base' {
		return cli.run_merge_base()
	}
	if command == 'merge-preview' {
		return cli.run_merge_preview()
	}
	if command == 'merge-report' {
		return cli.run_merge_report()
	}
	if command == 'merge' && cli.args.len == 2 {
		ctx := cli.resolve_root_context(cli.args.len, true)!
		source := cli.args[1]
		cli.args = ['merge-branch', ctx.root_dir, ctx.default_branch, source]
		return cli.run_merge_branch()
	}
	if command == 'merge-branch' {
		return cli.run_merge_branch()
	}
	if command == 'tables' {
		return cli.run_tables()
	}
	if command == 'describe-table' {
		return cli.run_describe_table()
	}
	if command == 'export-catalog' {
		return cli.run_export_catalog()
	}
	if command == 'register-table' {
		return cli.run_register_table()
	}
	if command == 'create-table' {
		return cli.run_register_table()
	}
	if command == 'register-schema' {
		return cli.run_register_schema()
	}
	if command == 'preview-schema-update' {
		return cli.run_preview_schema_update()
	}
	if command == 'plan-schema-update' {
		return cli.run_plan_schema_update()
	}
	if command == 'validate-schema' {
		return cli.run_validate_schema()
	}
	if command == 'describe-schema' {
		return cli.run_describe_schema()
	}
	if command == 'rebuild-indexes' {
		return cli.run_rebuild_indexes()
	}
	if command == 'projectors' {
		return cli.run_projectors()
	}
	if command == 'register-aggregate-projection' {
		return cli.run_register_aggregate_projection()
	}
	if command == 'refresh-aggregate-projections' {
		return cli.run_refresh_aggregate_projections()
	}
	if command == 'put-row' {
		return cli.run_put_row()
	}
	if command == 'set-json-path' {
		return cli.run_set_json_path()
	}
	if command == 'null-json-path' {
		return cli.run_null_json_path()
	}
	if command == 'delete-json-path' {
		return cli.run_delete_json_path()
	}
	if command == 'patch-json-paths' {
		return cli.run_patch_json_paths()
	}
	if command == 'get-row' {
		return cli.run_get_row()
	}
	if command == 'delete-row' {
		return cli.run_delete_row()
	}
	if command == 'count-rows' {
		return cli.run_count_rows()
	}
	if command == 'count-rows-range' {
		return cli.run_count_rows_range()
	}
	if command == 'sum-column' {
		return cli.run_sum_column()
	}
	if command == 'sum-column-range' {
		return cli.run_sum_column_range()
	}
	if command == 'scan-table' {
		return cli.run_scan_table()
	}
	if command == 'lookup-index' {
		return cli.run_lookup_index()
	}
	if command == 'scan-index-between' {
		return cli.run_scan_index_between()
	}
	if command == 'scan-index-after' {
		return cli.run_scan_index_after()
	}
	if command == 'scan-index-before' {
		return cli.run_scan_index_before()
	}
	if command == 'scan-index' {
		return cli.run_scan_index()
	}
	if command == 'prefix-index' {
		return cli.run_prefix_index()
	}
	if command == 'prefix-index-projected' {
		return cli.run_prefix_index_projected()
	}
	if command == 'query-fts-preview' {
		return cli.run_query_fts_preview()
	}
	if command == 'query-fts' {
		return cli.run_query_fts()
	}
	if command == 'distill-agentview-memory' {
		return cli.run_distill_agentview_memory()
	}
	if command == 'extract-agentview-memory' {
		return cli.run_extract_agentview_memory()
	}
	if command in ['help', '--help', '-h'] {
		println(cli.usage())
		return
	}
	return error('unknown command: ${command}')
}

fn (cli PollyDbCli) checkpoint_mode() !storage.CheckpointMode {
	if cli.args.len >= 4 {
		return parse_checkpoint_mode(cli.args[3])
	}
	return .full
}

fn (cli PollyDbCli) resolve_root_context(start_idx int, require_repo bool) !CliRootContext {
	mut root_dir := os.getwd()
	mut next_idx := start_idx
	if cli.args.len > start_idx {
		raw := cli.args[start_idx]
		candidate := os.real_path(raw)
		if cli_has_repository(candidate) || cli_looks_like_path(raw) || os.is_dir(candidate) {
			root_dir = candidate
			next_idx++
		}
	}
	if !cli_has_repository(root_dir) {
		if cli_has_repository_layout(root_dir) {
			return CliRootContext{
				root_dir:       root_dir
				default_branch: 'main'
				branches:       []string{}
				next_idx:       next_idx
			}
		}
		if require_repo {
			return error('no .polly repository in current directory: ${root_dir}; pass <root_dir> explicitly or run `polly init`')
		}
		return CliRootContext{
			root_dir:       root_dir
			default_branch: 'main'
			branches:       []string{}
			next_idx:       next_idx
		}
	}
	repo := cli_open_repository(root_dir)!
	current_branch := cli_get_current_branch(root_dir, repo.default_branch)
	return CliRootContext{
		root_dir:       root_dir
		default_branch: current_branch
		branches:       repo.branch_names()
		next_idx:       next_idx
	}
}

fn (cli PollyDbCli) resolve_db_context(start_idx int, require_repo bool) !CliDbContext {
	root := cli.resolve_root_context(start_idx, require_repo)!
	mut branch := root.default_branch
	mut next_idx := root.next_idx
	if cli.args.len > next_idx {
		candidate_branch := cli.args[next_idx]
		if candidate_branch in root.branches {
			branch = candidate_branch
			next_idx++
		} else if cli_has_repository(root.root_dir) {
			mut repo := cli_open_repository(root.root_dir)!
			if repo.has_branch(candidate_branch) {
				branch = candidate_branch
				next_idx++
			}
		}
	}
	return CliDbContext{
		root_dir:       root.root_dir
		default_branch: root.default_branch
		branch:         branch
		next_idx:       next_idx
	}
}

fn (cli PollyDbCli) resolve_sync_peer_context(start_idx int) !CliSyncPeerContext {
	if cli.args.len <= start_idx {
		return error('missing <peer_root_dir>')
	}
	root_dir := os.real_path(cli.args[start_idx])
	if !cli_has_repository(root_dir) {
		return error('peer repository metadata not found: ${root_dir}')
	}
	repo := cli_open_repository(root_dir)!
	mut branch := repo.default_branch
	mut next_idx := start_idx + 1
	branches := repo.branch_names()
	if cli.args.len > next_idx {
		candidate_branch := cli.args[next_idx]
		if candidate_branch in branches || repo.has_branch(candidate_branch) {
			branch = candidate_branch
			next_idx++
		}
	}
	return CliSyncPeerContext{
		root_dir:       root_dir
		default_branch: repo.default_branch
		branch:         branch
		next_idx:       next_idx
	}
}

fn (cli PollyDbCli) resolve_schema_db_context(start_idx int) !CliDbContext {
	mut root_dir := os.getwd()
	mut default_branch := 'main'
	mut known_branches := []string{}
	mut next_idx := start_idx
	if cli.args.len > start_idx {
		raw := cli.args[start_idx]
		candidate := os.real_path(raw)
		if os.exists(candidate) && !os.is_dir(candidate) {
			root := cli.resolve_root_context(cli.args.len, false)!
			return CliDbContext{
				root_dir:       root.root_dir
				default_branch: root.default_branch
				branch:         root.default_branch
				next_idx:       start_idx
			}
		}
		if cli_looks_like_path(raw) || os.is_dir(candidate) {
			root_dir = candidate
			next_idx++
		}
	}
	if cli_has_repository(root_dir) {
		repo := cli_open_repository(root_dir)!
		default_branch = cli_get_current_branch(root_dir, repo.default_branch)
		known_branches = repo.branch_names()
	}
	mut branch := default_branch
	if cli.args.len > next_idx {
		candidate_branch := cli.args[next_idx]
		branch_candidate_path := os.real_path(candidate_branch)
		if candidate_branch in known_branches {
			branch = candidate_branch
			next_idx++
		} else if cli_has_repository(root_dir) {
			mut repo := cli_open_repository(root_dir)!
			if repo.has_branch(candidate_branch) {
				branch = candidate_branch
				next_idx++
			}
		} else if !os.exists(branch_candidate_path) && !cli_looks_like_path(candidate_branch) {
			branch = candidate_branch
			next_idx++
		}
	}
	return CliDbContext{
		root_dir:       root_dir
		default_branch: default_branch
		branch:         branch
		next_idx:       next_idx
	}
}

fn parse_checkpoint_mode(raw string) !storage.CheckpointMode {
	return match raw {
		'full' { .full }
		'data_only' { .data_only }
		else { error('invalid checkpoint mode: ${raw}') }
	}
}

fn parse_sidecar_sync_negotiation_policy(value string) !pollylink.SyncPolicy {
	return pollylink.sync_policy_from_string(value)
}

fn parse_sync_negotiation_policy(value string) !storage.SyncNegotiationPolicy {
	return match value {
		'regular' { .regular }
		'manifest_depth1' { .manifest_depth1 }
		'manifest_depth2' { .manifest_depth2 }
		'auto' { .auto }
		else { error('invalid sync negotiation policy: ${value}') }
	}
}

fn looks_like_sync_negotiation_policy(value string) bool {
	return value in ['regular', 'manifest_depth1', 'manifest_depth2', 'auto']
}

fn open_cli_persistent_repo(root_dir string) !storage.PersistentRepository {
	default_branch := if cli_has_repository(root_dir) {
		repo := cli_open_repository(root_dir)!
		cli_get_current_branch(root_dir, repo.default_branch)
	} else {
		'main'
	}
	return storage.PersistentRepository.open_default(root_dir, default_branch)
}

fn sidecar_sync_policy_label(policy pollylink.SyncPolicy) string {
	return policy.label()
}

fn sync_policy_label(policy storage.SyncNegotiationPolicy) string {
	return match policy {
		.regular { 'regular' }
		.manifest_depth1 { 'manifest_depth1' }
		.manifest_depth2 { 'manifest_depth2' }
		.auto { 'auto' }
	}
}

fn resolve_sidecar_default_sync_policy(client pollylink.Client) pollylink.SyncPolicy {
	info := client.repository_info() or { return pollylink.SyncPolicy.auto }
	return parse_sidecar_sync_negotiation_policy(info.default_sync_policy) or {
		pollylink.SyncPolicy.auto
	}
}

fn cli_render_sync_result(title string, direction string, source_root string, source_branch string, peer_root string, peer_branch string, policy string, packet_count int, packet_bytes int, branch_name string, branch_commit string, result_label string) string {
	return cli_render_field_card(title, [
		CliField{'direction', direction},
		CliField{'source', '${source_root}#${source_branch}'},
		CliField{'peer', '${peer_root}#${peer_branch}'},
		CliField{'policy', policy},
		CliField{'result', result_label},
		CliField{'packets', packet_count.str()},
		CliField{'bytes', packet_bytes.str()},
		CliField{'head_branch', branch_name},
		CliField{'head_commit', branch_commit},
	])
}

fn cli_render_sync_policy_recommendation(source_root string, source_branch string, peer_root string, peer_branch string, simulated_rtt_ms int, decision storage.SyncNegotiationDecision, tree_depth int, regular_local_ms i64, manifest1_local_ms i64, manifest2_local_ms i64) string {
	return cli_render_field_card('Sync Policy Recommendation', [
		CliField{'source', '${source_root}#${source_branch}'},
		CliField{'peer', '${peer_root}#${peer_branch}'},
		CliField{'simulated_rtt_ms', simulated_rtt_ms.str()},
		CliField{'tree_depth', tree_depth.str()},
		CliField{'recommended_policy', sync_policy_label(decision.policy)},
		CliField{'prediction_depth', decision.prediction_depth.str()},
		CliField{'estimated_rtts', decision.estimated_rtts.str()},
		CliField{'regular_local_ms', regular_local_ms.str()},
		CliField{'manifest1_local_ms', manifest1_local_ms.str()},
		CliField{'manifest2_local_ms', manifest2_local_ms.str()},
	])
}

fn cli_render_sidecar_repo_info(info pollylink.RepositoryInfo) string {
	return cli_render_field_card('Sidecar Repository', [
		CliField{'repo', info.repo_name},
		CliField{'default_branch', info.default_branch},
		CliField{'auth', if info.auth_enabled { cli_info('bearer') } else { cli_dim('disabled') }},
		CliField{'branches', info.branch_count.str()},
		CliField{'branch_count_committed', info.branch_count_committed.str()},
		CliField{'latest_branch', if info.latest_branch.len > 0 { info.latest_branch } else { '-' }},
		CliField{'latest_commit', if info.latest_commit_cid.len > 0 {
			info.latest_commit_cid
		} else {
			'-'
		}},
		CliField{'latest_timestamp', if info.latest_timestamp > 0 {
			info.latest_timestamp.str()
		} else {
			'-'
		}},
		CliField{'allow_push_to_default', if info.allow_push_to_default {
			cli_success('true')
		} else {
			cli_warn('false')
		}},
		CliField{'require_auto_merge', if info.require_auto_merge {
			cli_warn('true')
		} else {
			cli_dim('false')
		}},
		CliField{'default_sync_policy', info.default_sync_policy},
		CliField{'protection', info.protection_summary},
	])
}

fn cli_render_sidecar_repo_summaries(infos []pollylink.RepositoryInfo) string {
	if infos.len == 0 {
		return cli_empty('no repositories', 'open one with `polly sidecar-open-repo`')
	}
	mut rows := [][]string{cap: infos.len}
	for info in infos {
		rows << [
			info.repo_name,
			info.default_branch,
			if info.auth_enabled { 'bearer' } else { 'off' },
			info.branch_count.str(),
			info.branch_count_committed.str(),
			if info.latest_branch.len > 0 { info.latest_branch } else { '-' },
			if info.allow_push_to_default { 'push' } else { 'protected' },
			if info.require_auto_merge { 'merge' } else { '-' },
			info.default_sync_policy,
			info.protection_summary,
			if info.latest_commit_cid.len > 0 { info.latest_commit_cid } else { '-' },
			if info.latest_timestamp > 0 { info.latest_timestamp.str() } else { '-' },
		]
	}
	mut lines := []string{}
	lines << cli_title('Sidecar Repository Summaries')
	lines << cli_render_table(['repo', 'default_branch', 'auth', 'branches', 'branch_count_committed',
		'latest_branch', 'push_default', 'auto_merge', 'sync_policy', 'protection', 'latest_commit',
		'latest_timestamp'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_branch_status(repo_name string, status pollylink.BranchStatus) string {
	return cli_render_field_card('Sidecar Branch Status', [
		CliField{'repo', if repo_name.len == 0 { '.' } else { repo_name }},
		CliField{'branch', status.branch.name},
		CliField{'head_commit', status.branch.commit_cid},
		CliField{'root', status.root_cid},
		CliField{'merge', status.merge_relation},
		CliField{'policy_scope', status.policy_scope},
		CliField{'allow_push', if status.allow_push {
			cli_success('true')
		} else {
			cli_warn('false')
		}},
		CliField{'require_auto_merge', if status.require_auto_merge {
			cli_warn('true')
		} else {
			cli_dim('false')
		}},
		CliField{'default_sync_policy', status.default_sync_policy},
		CliField{'protection', status.protection_summary},
		CliField{'projectors', '${status.projector_fresh} fresh / ${status.projector_stale} stale'},
		CliField{'stale_projectors', if status.stale_projectors.len > 0 {
			status.stale_projectors.join(',')
		} else {
			'-'
		}},
		CliField{'recommended_policy', status.recommended_projection_refresh_policy},
		CliField{'author', if status.author.len > 0 { status.author } else { '-' }},
		CliField{'message', if status.message.len > 0 { status.message } else { '-' }},
		CliField{'timestamp', status.timestamp.str()},
	])
}

fn cli_render_sidecar_branch_activity(repo_name string, activity pollylink.BranchActivity) string {
	return cli_render_field_card('Sidecar Branch Activity', [
		CliField{'repo', if repo_name.len == 0 { '.' } else { repo_name }},
		CliField{'branch', activity.branch.name},
		CliField{'head_commit', activity.branch.commit_cid},
		CliField{'root', activity.root_cid},
		CliField{'parents', activity.parent_count.str()},
		CliField{'author', activity.author},
		CliField{'message', activity.message},
		CliField{'timestamp', activity.timestamp.str()},
	])
}

fn cli_render_sidecar_branch_log(repo_name string, branch_name string, entries []pollylink.BranchLogEntry) string {
	mut lines := []string{}
	lines << cli_render_field_card('Sidecar Branch Log', [
		CliField{'repo', if repo_name.len == 0 { '.' } else { repo_name }},
		CliField{'branch', branch_name},
		CliField{'commits', entries.len.str()},
	])
	if entries.len == 0 {
		lines << ''
		lines << cli_empty('no commits', 'push or commit something first')
		return lines.join('\n')
	}
	mut rows := [][]string{cap: entries.len}
	for entry in entries {
		rows << [
			entry.cid,
			entry.root_cid,
			entry.parent_count.str(),
			if entry.author.len > 0 { entry.author } else { '-' },
			if entry.message.len > 0 { entry.message } else { '-' },
			entry.timestamp.str(),
		]
	}
	lines << ''
	lines << cli_render_table(['commit', 'root', 'parents', 'author', 'message', 'timestamp'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_repo_activity(repo_name string, entries []pollylink.RepoActivityEntry) string {
	mut lines := []string{}
	lines << cli_render_field_card('Sidecar Repository Activity', [
		CliField{'repo', if repo_name.len == 0 { '.' } else { repo_name }},
		CliField{'branches', entries.len.str()},
	])
	if entries.len == 0 {
		lines << ''
		lines << cli_empty('no activity', 'push or commit something first')
		return lines.join('\n')
	}
	mut rows := [][]string{cap: entries.len}
	for entry in entries {
		rows << [
			entry.branch.name,
			entry.branch.commit_cid,
			entry.root_cid,
			entry.parent_count.str(),
			if entry.author.len > 0 { entry.author } else { '-' },
			if entry.message.len > 0 { entry.message } else { '-' },
			entry.timestamp.str(),
		]
	}
	lines << ''
	lines << cli_render_table(['branch', 'head_commit', 'root', 'parents', 'author', 'message',
		'timestamp'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_global_activity(entries []pollylink.RepoActivityEntry) string {
	if entries.len == 0 {
		return cli_empty('no activity', 'push or commit something first')
	}
	mut rows := [][]string{cap: entries.len}
	for entry in entries {
		rows << [
			if entry.repo_name.len == 0 { '.' } else { entry.repo_name },
			entry.branch.name,
			entry.branch.commit_cid,
			entry.root_cid,
			entry.parent_count.str(),
			if entry.author.len > 0 { entry.author } else { '-' },
			if entry.message.len > 0 { entry.message } else { '-' },
			entry.timestamp.str(),
		]
	}
	mut lines := []string{}
	lines << cli_title('Sidecar Global Activity')
	lines << cli_render_table(['repo', 'branch', 'head_commit', 'root', 'parents', 'author', 'message',
		'timestamp'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_audit(entries []pollylink.AuditEntry) string {
	if entries.len == 0 {
		return cli_empty('no audit entries', 'perform one sidecar action first')
	}
	mut rows := [][]string{cap: entries.len}
	for entry in entries {
		rows << [
			entry.timestamp.str(),
			if entry.actor.len > 0 { entry.actor } else { '-' },
			entry.action,
			if entry.repo_name.len > 0 { entry.repo_name } else { '.' },
			if entry.branch_name.len > 0 { entry.branch_name } else { '-' },
			if entry.allowed { 'allow' } else { 'deny' },
			if entry.detail.len > 0 { entry.detail } else { '-' },
		]
	}
	mut lines := []string{}
	lines << cli_title('Sidecar Audit Log')
	lines << cli_render_table(['timestamp', 'actor', 'action', 'repo', 'branch', 'result', 'detail'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_branch_statuses(repo_name string, statuses []pollylink.BranchStatus) string {
	if statuses.len == 0 {
		return cli_empty('no branches', 'push or create one first')
	}
	mut rows := [][]string{cap: statuses.len}
	for status in statuses {
		rows << [
			if repo_name.len == 0 { '.' } else { repo_name },
			status.branch.name,
			status.branch.commit_cid,
			status.merge_relation,
			status.policy_scope,
			if status.allow_push { 'push' } else { 'blocked' },
			if status.require_auto_merge { 'merge' } else { '-' },
			status.default_sync_policy,
			status.protection_summary,
			'${status.projector_fresh}/${status.projector_stale}',
			if status.stale_projectors.len > 0 { status.stale_projectors.join(',') } else { '-' },
			status.timestamp.str(),
		]
	}
	mut lines := []string{}
	lines << cli_title('Sidecar Branch Statuses')
	lines << cli_render_table(['repo', 'branch', 'head_commit', 'merge', 'scope', 'push', 'auto_merge',
		'sync_policy', 'protection', 'projectors', 'stale_projectors', 'timestamp'], rows)
	return lines.join('\n')
}

fn cli_render_sidecar_governance_status(status pollylink.GovernanceStatus) string {
	mut lines := []string{}
	lines << cli_render_field_card('Sidecar Governance', [
		CliField{'auth', if status.auth_enabled { cli_info('bearer') } else { cli_dim('disabled') }},
		CliField{'tokens', status.token_count.str()},
		CliField{'repos', status.repo_count.str()},
		CliField{'requests_per_minute', if status.requests_per_minute > 0 {
			status.requests_per_minute.str()
		} else {
			cli_dim('unlimited')
		}},
		CliField{'recent_requests_1m', status.recent_requests_1m.str()},
		CliField{'recent_denies_1m', status.recent_denies_1m.str()},
	])
	if status.recent_categories.len > 0 {
		mut rows := [][]string{}
		for row in status.recent_categories {
			rows << [
				row.category,
				row.recent_requests_1m.str(),
				row.recent_denies_1m.str(),
			]
		}
		lines << ''
		lines << cli_title('Recent Groups')
		lines << cli_render_table(['group', 'requests_1m', 'denies_1m'], rows)
	}
	if status.recent_actors.len > 0 {
		mut rows := [][]string{}
		for row in status.recent_actors {
			rows << [
				row.actor,
				row.recent_requests_1m.str(),
				row.recent_denies_1m.str(),
			]
		}
		lines << ''
		lines << cli_title('Recent Actors')
		lines << cli_render_table(['actor', 'requests_1m', 'denies_1m'], rows)
	}
	if status.recent_actions.len > 0 {
		mut rows := [][]string{}
		for row in status.recent_actions {
			rows << [
				row.action,
				row.recent_requests_1m.str(),
				row.recent_denies_1m.str(),
			]
		}
		lines << ''
		lines << cli_title('Recent Actions')
		lines << cli_render_table(['action', 'requests_1m', 'denies_1m'], rows)
	}
	return lines.join('\n')
}

fn sync_packet_bytes(packets []storage.DataPacket) int {
	mut total := 0
	for packet in packets {
		total += packet.data.len
	}
	return total
}

fn build_sync_execution_for_policy(mut source_repo storage.PersistentRepository, source_branch string, mut target_repo storage.PersistentRepository, target_branch string, policy storage.SyncNegotiationPolicy) !CliSyncExecution {
	prepared := storage.prepare_sync_exchange_for_policy(mut source_repo, source_branch, mut
		target_repo, target_branch, policy)!
	return CliSyncExecution{
		session:  prepared.session
		exchange: prepared.exchange
		policy:   prepared.policy
	}
}

fn recommend_sync_policy_for_branches(mut source_repo storage.PersistentRepository, source_branch string, mut target_repo storage.PersistentRepository, target_branch string, simulated_rtt_ms int) !(storage.SyncNegotiationDecision, int, i64, i64, i64) {
	recommendation := storage.recommend_sync_policy_for_repos(mut source_repo, source_branch, mut
		target_repo, target_branch, simulated_rtt_ms)!
	return recommendation.decision, recommendation.tree_depth, recommendation.regular_local_ms, recommendation.manifest1_local_ms, recommendation.manifest2_local_ms
}

fn (mut cli PollyDbCli) run_status() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	report := db.status_report()!
	println(cli_render_status_report(report))
}

fn (mut cli PollyDbCli) run_inspect() ! {
	ctx := cli.resolve_db_context(1, false)!
	report := storage.PersistentDatabase.inspect(ctx.root_dir, ctx.branch)!
	println(cli_render_status_report(report))
}

fn format_commit(commit storage.Commit) string {
	return 'commit=${commit.cid} root=${commit.root_cid} parents=${commit.parent_cids.len} author=${commit.meta.author} message=${commit.meta.message} timestamp=${commit.meta.timestamp}'
}

fn format_merge_preview(preview storage.RootHashMergePreview) string {
	mut lines := []string{cap: 10}
	lines << 'ours_branch=${preview.ours_branch}'
	lines << 'theirs_branch=${preview.theirs_branch}'
	lines << 'base_commit=${preview.base_commit_cid}'
	lines << 'base_root=${preview.base_root_cid}'
	lines << 'ours_commit=${preview.ours_commit_cid}'
	lines << 'ours_root=${preview.ours_root_cid}'
	lines << 'theirs_commit=${preview.theirs_commit_cid}'
	lines << 'theirs_root=${preview.theirs_root_cid}'
	lines << 'fast_forward=${preview.fast_forward}'
	lines << 'ours_unchanged=${preview.ours_unchanged}'
	lines << 'theirs_unchanged=${preview.theirs_unchanged}'
	lines << 'conflicts=${preview.conflicts}'
	lines << 'changed_keys=${preview.changed_keys}'
	lines << 'changed_subtrees=${preview.changed_subtrees}'
	return lines.join('\n')
}

fn format_merge_report(report storage.RootHashMergeReport) string {
	mut lines := []string{}
	lines << format_merge_preview(report.preview)
	lines << 'tables=${report.table_stats.len}'
	for stat in report.table_stats {
		lines << 'table=${stat.table_name} row_changes=${stat.row_changes} index_changes=${stat.index_changes} conflicts=${stat.conflict_changes}'
	}
	lines << 'conflict_preview=${report.conflict_keys.len}/${report.preview.conflicts}'
	for conflict in report.conflict_keys {
		mut rendered := 'conflict_key=${conflict.key}'
		if conflict.table_name.len > 0 {
			rendered += ' table=${conflict.table_name}'
		}
		if conflict.index_name.len > 0 {
			rendered += ' index=${conflict.index_name}'
		}
		lines << rendered
		if conflict.base_row.len > 0 {
			lines << '  base=${conflict.base_row}'
		}
		if conflict.ours_row.len > 0 {
			lines << '  ours=${conflict.ours_row}'
		}
		if conflict.theirs_row.len > 0 {
			lines << '  theirs=${conflict.theirs_row}'
		}
	}
	return lines.join('\n')
}

fn format_column_type(column storage.ColumnDef) string {
	if column.sql_fixed_kind != .none {
		return '${column.sql_fixed_kind}(${column.sql_fixed_precision},${column.sql_fixed_scale})'
	}
	if column.sql_temporal_kind == .date {
		return 'date'
	}
	if column.sql_temporal_kind != .none {
		return '${column.sql_temporal_kind}(${column.sql_temporal_precision})'
	}
	return match column.typ {
		.bool_ { 'bool' }
		.i64_ {
			if column.integer_bits == 0 { 'i64' } else { 'i${column.integer_bits}' }
		}
		.string_ {
			if column.character_width == 0 {
				'string'
			} else if column.fixed_characters {
				'char(${column.character_width})'
			} else {
				'varchar(${column.character_width})'
			}
		}
		.f32_ { 'f32' }
		.f64_ { 'f64' }
		.blob_ { 'blob' }
		.bytes_ { 'bytes' }
		.enum_ { 'enum(${column.enum_values.join('|')})' }
		.json_ { 'json' }
		.datetime_ { 'datetime' }
		.markdown_ { 'markdown' }
	}
}

fn format_column_aggregate(aggregate storage.ColumnAggregate) string {
	return match aggregate {
		.none { '' }
		.sum { ':sum' }
	}
}

fn format_column_datetime_behaviors(column storage.ColumnDef) string {
	mut rendered := ''
	if column.default_current_timestamp {
		rendered += ':current_timestamp'
	}
	if column.auto_update_current_timestamp {
		rendered += ':auto_update'
	}
	return rendered
}

fn format_table_spec(spec storage.TypedTableSpec) string {
	mut lines := []string{}
	lines << 'table=${spec.name()}'
	lines << 'primary_key=${spec.table.primary_key.join(',')}'
	mut columns := []string{cap: spec.table.columns.len}
	for column in spec.table.columns {
		mut rendered := '${column.name}:${format_column_type(column)}'
		if column.nullable {
			rendered += '?'
		}
		rendered += format_column_aggregate(column.aggregate)
		rendered += format_column_datetime_behaviors(column)
		columns << rendered
	}
	lines << 'columns=${columns.join(',')}'
	if spec.indexes.len == 0 {
		lines << 'indexes=(none)'
	} else {
		mut indexes := []string{cap: spec.indexes.len}
		for index in spec.indexes {
			target := index.target_label()
			indexes << if index.stores_row {
				if index.is_field_selector() {
					'${index.name}:${target}:${format_column_type(storage.ColumnDef.new(index.field_selector(), index.json_field_type, true) or { panic(err) })}:covering'
				} else if index.is_json_path() {
					'${index.name}:${target}:${format_column_type(storage.ColumnDef.new(index.json_field, index.json_field_type, true) or { panic(err) })}:covering'
				} else if index.is_embedding() {
					'${index.name}:${target}:covering'
				} else {
					'${index.name}:${target}:covering'
				}
			} else {
				if index.is_field_selector() {
					'${index.name}:${target}:${format_column_type(storage.ColumnDef.new(index.field_selector(), index.json_field_type, true) or { panic(err) })}'
				} else if index.is_json_path() {
					'${index.name}:${target}:${format_column_type(storage.ColumnDef.new(index.json_field, index.json_field_type, true) or { panic(err) })}'
				} else if index.is_embedding() {
					'${index.name}:${target}'
				} else {
					'${index.name}:${target}'
				}
			}
		}
		lines << 'indexes=${indexes.join(',')}'
		mut stored_columns := []string{}
		for index in spec.indexes {
			if index.stored_columns.len > 0 {
				stored_columns << '${index.name}:${index.stored_columns.join('|')}'
			}
		}
		if stored_columns.len > 0 {
			lines << 'index_stored_columns=${stored_columns.join(',')}'
		}
	}
	return lines.join('\n')
}

fn cli_render_compiled_table_spec(spec storage.TypedTableSpec) string {
	mut lines := []string{}
	lines << cli_render_field_card('Table', [
		CliField{'name', spec.name()},
		CliField{'primary_key', spec.table.primary_key.join(',')},
	])
	mut column_rows := [][]string{cap: spec.table.columns.len}
	for column in spec.table.columns {
		mut modifiers := []string{}
		if column.nullable {
			modifiers << 'nullable'
		}
		if column.aggregate != .none {
			modifiers << column.aggregate.str()
		}
		if column.default_current_timestamp {
			modifiers << 'current_timestamp'
		}
		if column.auto_update_current_timestamp {
			modifiers << 'auto_update'
		}
		modifier_text := if modifiers.len > 0 { modifiers.join(',') } else { '-' }
		column_rows << [column.name, format_column_type(column), modifier_text]
	}
	lines << ''
	lines << cli_title('Columns')
	lines << cli_render_table(['name', 'type', 'modifiers'], column_rows)
	if spec.indexes.len > 0 {
		mut index_rows := [][]string{cap: spec.indexes.len}
		for index in spec.indexes {
			stored_columns := if index.stored_columns.len > 0 {
				index.stored_columns.join(',')
			} else {
				'-'
			}
			index_rows << [index.name, index.target_label(), format_index_mode(index), stored_columns]
		}
		lines << ''
		lines << cli_title('Indexes')
		lines << cli_render_table(['name', 'target', 'mode', 'stored_columns'], index_rows)
	}
	return lines.join('\n')
}

fn format_index_mode(index storage.SchemaIndexDef) string {
	if index.stores_projected_row() {
		return 'projected_covering'
	}
	return if index.stores_row { 'covering' } else { 'standard' }
}

fn format_projector_state(state storage.AggregateProjectorState) string {
	mut rendered := 'projector=${state.projection.name} table=${state.projection.table_name} column=${state.projection.column_name} aggregate=${state.projection.aggregate} priority=${state.projection.priority} cost_hint=${state.projection.cost_hint}'
	if state.projection.source_json_path.len > 0 {
		rendered += ' json_path=${state.projection.source_json_path}'
	}
	rendered += ' current_data_root=${state.current_data_root_cid}'
	rendered += ' source_data_root=${state.source_data_root_cid}'
	rendered += ' virtual_root=${if state.virtual_root_cid.len > 0 {
		state.virtual_root_cid
	} else {
		'(pending)'
	}}'
	rendered += ' fresh=${state.fresh}'
	if state.stale_reason.len > 0 {
		rendered += ' stale_reason=${state.stale_reason}'
	}
	return rendered
}

fn parse_aggregate_projection_refresh_policy(value string) !storage.AggregateProjectionRefreshPolicy {
	return match value {
		'none' { .none }
		'stale_one' { .stale_one }
		'stale_up_to' { .stale_up_to }
		'stale_all' { .stale_all }
		else { error('unknown aggregate projection refresh policy: ${value}') }
	}
}

fn parse_aggregate_projection_cost_hint(value string) !storage.AggregateProjectionCostHint {
	return match value {
		'low' { .low }
		'medium' { .medium }
		'high' { .high }
		else { error('unknown aggregate projection cost hint: ${value}') }
	}
}

fn parse_column_type(value string) !storage.ColumnType {
	return match value {
		'bool' { .bool_ }
		'i64' { .i64_ }
		'f32', 'real' { .f32_ }
		'f64', 'double' { .f64_ }
		'string' { .string_ }
		'blob' { .blob_ }
		'bytes' { .bytes_ }
		'json' { .json_ }
		'datetime' { .datetime_ }
		'markdown' { .markdown_ }
		else { error('unsupported column type: ${value}') }
	}
}

fn parse_enum_values(type_name string) ![]string {
	if !type_name.starts_with('enum(') || !type_name.ends_with(')') {
		return error('invalid enum type syntax: ${type_name}')
	}
	body := type_name[5..type_name.len - 1]
	values := parse_csv_values(body.replace('|', ','))
	if values.len == 0 {
		return error('enum type requires values')
	}
	return values
}

fn parse_fts_scope(value string) !queryapi.FtsScope {
	return match value.trim_space().to_lower() {
		'any' { .any }
		'heading' { .heading }
		'paragraph' { .paragraph }
		'code_block' { .code_block }
		'list_item' { .list_item }
		else { error('unknown fts scope: ${value}') }
	}
}

fn parse_fts_query_kind(value string) !queryapi.FtsKind {
	return match value.trim_space().to_lower() {
		'term' { .term }
		'prefix' { .prefix }
		'all' { .all }
		'any' { .any }
		else { error('unknown fts query kind: ${value}') }
	}
}

fn parse_csv_values(value string) []string {
	if value.len == 0 {
		return []string{}
	}
	mut parts := []string{}
	mut current := []u8{}
	mut brace_depth := 0
	mut bracket_depth := 0
	mut paren_depth := 0
	mut in_string := false
	mut quote := u8(0)
	mut escaped := false
	for ch in value.bytes() {
		if in_string {
			current << ch
			if escaped {
				escaped = false
				continue
			}
			if ch == `\\` {
				escaped = true
				continue
			}
			if ch == quote {
				in_string = false
				quote = u8(0)
			}
			continue
		}
		match ch {
			`"`, `'` {
				in_string = true
				quote = ch
				current << ch
			}
			`{` {
				brace_depth++
				current << ch
			}
			`}` {
				if brace_depth > 0 {
					brace_depth--
				}
				current << ch
			}
			`[` {
				bracket_depth++
				current << ch
			}
			`]` {
				if bracket_depth > 0 {
					bracket_depth--
				}
				current << ch
			}
			`(` {
				paren_depth++
				current << ch
			}
			`)` {
				if paren_depth > 0 {
					paren_depth--
				}
				current << ch
			}
			`,` {
				if brace_depth == 0 && bracket_depth == 0 && paren_depth == 0 {
					trimmed := current.bytestr().trim_space()
					if trimmed.len > 0 {
						parts << trimmed
					}
					current = []u8{}
				} else {
					current << ch
				}
			}
			else {
				current << ch
			}
		}
	}
	trimmed := current.bytestr().trim_space()
	if trimmed.len > 0 {
		parts << trimmed
	}
	return parts
}

fn parse_column_defs(spec string) ![]storage.ColumnDef {
	parts := parse_csv_values(spec)
	if parts.len == 0 {
		return error('columns_csv cannot be empty')
	}
	mut columns := []storage.ColumnDef{cap: parts.len}
	for part in parts {
		field := part.split(':')
		if field.len < 2 {
			return error('invalid column spec: ${part}')
		}
		name := field[0].trim_space()
		mut typ_name := field[1].trim_space()
		mut nullable := false
		mut aggregate := storage.ColumnAggregate.none
		mut default_current_timestamp := false
		mut auto_update_current_timestamp := false
		if typ_name.ends_with('?') {
			nullable = true
			typ_name = typ_name[..typ_name.len - 1]
		}
		for modifier in field[2..] {
			mode := modifier.trim_space()
			match mode {
				'sum' {
					aggregate = .sum
				}
				'current_timestamp' {
					default_current_timestamp = true
				}
				'auto_update' {
					auto_update_current_timestamp = true
				}
				else {
					return error('unsupported column modifier: ${mode}')
				}
			}
		}
		columns << if typ_name.starts_with('enum(') {
			mut column := storage.ColumnDef.enum_string(name, parse_enum_values(typ_name)!,
				nullable)!
			if aggregate != .none || default_current_timestamp || auto_update_current_timestamp {
				return error('enum columns do not support modifiers: ${name}')
			}
			column
		} else {
			typ, integer_bits, character_width, fixed_characters := parse_column_width_type(typ_name)!
			column := storage.ColumnDef.new_with_options(name, typ, nullable, aggregate,
				default_current_timestamp, auto_update_current_timestamp)!
			column.with_widths(integer_bits, character_width, fixed_characters)!
		}
	}
	return columns
}

fn parse_column_width_type(name string) !(storage.ColumnType, u8, int, bool) {
	match name {
		'i16' { return .i64_, 16, 0, false }
		'i32' { return .i64_, 32, 0, false }
		else {}
	}
	if name.ends_with(')') && (name.starts_with('varchar(') || name.starts_with('char(')) {
		start := if name.starts_with('char(') { 5 } else { 8 }
		raw_width := name[start..name.len - 1]
		width := strconv.parse_int(raw_width, 10, 32) or { return error('invalid character width: ${name}') }
		if width <= 0 {
			return error('invalid character width: ${name}')
		}
		return .string_, 0, int(width), name.starts_with('char(')
	}
	return parse_column_type(name)!, 0, 0, false
}

fn parse_index_defs(spec string) ![]storage.SchemaIndexDef {
	if spec.len == 0 || spec == '-' {
		return []storage.SchemaIndexDef{}
	}
	parts := parse_csv_values(spec)
	mut indexes := []storage.SchemaIndexDef{cap: parts.len}
	for part in parts {
		name_and_rest := part.split_nth(':', 2)
		if name_and_rest.len != 2 {
			return error('invalid index spec: ${part}')
		}
		name := name_and_rest[0].trim_space()
		mut rest := name_and_rest[1].trim_space()
		mut stores_row := false
		if rest.ends_with(':covering') {
			stores_row = true
			rest = rest[..rest.len - ':covering'.len]
		}
		if !rest.contains(':') {
			if rest.contains('#') {
				target_parts := rest.split_nth('#', 2)
				if target_parts.len == 2 && target_parts[1].starts_with('embedding(')
					&& target_parts[1].ends_with(')') {
					if stores_row {
						return error('embedding indexes cannot be covering indexes: ${part}')
					}
					inner := target_parts[1]['embedding('.len..target_parts[1].len - 1]
					embed_parts := parse_csv_values(inner)
					if embed_parts.len == 1 {
						indexes << storage.SchemaIndexDef.embedding_text(name, target_parts[0],
							embed_parts[0])!
						continue
					}
					if embed_parts.len == 2 {
						scope := match embed_parts[0] {
							'block' { memory.MarkdownEmbeddingScope.block }
							'path' { memory.MarkdownEmbeddingScope.path }
							else { return error('embedding scope must be block or path: ${part}') }
						}

						indexes << storage.SchemaIndexDef.embedding_markdown(name, target_parts[0],
							scope, embed_parts[1])!
						continue
					}
					return error('embedding target must be embedding(profile) or embedding(scope,profile): ${part}')
				}
			}
			if stores_row {
				indexes << storage.SchemaIndexDef.covering(name, rest)!
			} else {
				indexes << storage.SchemaIndexDef.new(name, rest)!
			}
			continue
		}
		split_at := rest.last_index(':') or { return error('invalid index spec: ${part}') }
		target := rest[..split_at].trim_space()
		value_type_name := rest[split_at + 1..].trim_space()
		if target.contains('#') {
			target_parts := target.split_nth('#', 2)
			if target_parts.len != 2 {
				return error('markdown selector index target must be column#selector: ${target}')
			}
			value_type := parse_column_type(value_type_name)!
			match value_type {
				.string_, .i64_ {}
				else { return error('markdown selector index type must be string or i64: ${part}') }
			}

			indexes << storage.SchemaIndexDef.from_field_selector(name, target_parts[0], 'markdown',
				target_parts[1], value_type, stores_row)!
			continue
		}
		if !target.contains('.') {
			return error('unsupported index mode: ${value_type_name}')
		}
		target_parts := target.split_nth('.', 2)
		if target_parts.len != 2 {
			return error('json-path index target must be column.field: ${target}')
		}
		json_type := parse_column_type(value_type_name)!
		if stores_row {
			indexes << storage.SchemaIndexDef.json_path_covering(name, target_parts[0],
				target_parts[1], json_type)!
		} else {
			indexes << storage.SchemaIndexDef.json_path(name, target_parts[0], target_parts[1],
				json_type)!
		}
	}
	return indexes
}

fn parse_register_table_spec(table_name string, primary_key_csv string, columns_csv string, indexes_csv string) !storage.TypedTableSpec {
	primary_key := parse_csv_values(primary_key_csv)
	if primary_key.len == 0 {
		return error('primary_key_csv cannot be empty')
	}
	table := storage.TableDef.new(table_name, parse_column_defs(columns_csv)!, primary_key)!
	return storage.TypedTableSpec.new(table, parse_index_defs(indexes_csv)!)
}

fn parse_field_assignments(spec string) !map[string]string {
	parts := parse_csv_values(spec)
	if parts.len == 0 {
		return error('field_values_csv cannot be empty')
	}
	mut values := map[string]string{}
	for part in parts {
		field := part.split_nth('=', 2)
		if field.len != 2 {
			return error('invalid field assignment: ${part}')
		}
		values[field[0].trim_space()] = field[1].trim_space()
	}
	return values
}

fn cli_looks_like_int(raw string) bool {
	value := raw.trim_space()
	if value.len == 0 {
		return false
	}
	start := if value[0] == `-` || value[0] == `+` { 1 } else { 0 }
	if start >= value.len {
		return false
	}
	for idx in start .. value.len {
		if value[idx] < `0` || value[idx] > `9` {
			return false
		}
	}
	return true
}

fn parse_optional_columns_and_limit(args []string, start_idx int) !([]string, int) {
	if args.len <= start_idx {
		return []string{}, 0
	}
	extra := args[start_idx]
	if cli_looks_like_int(extra) {
		return []string{}, extra.int()
	}
	columns := parse_csv_values(extra)
	if columns.len == 0 {
		return error('select_columns_csv cannot be empty')
	}
	limit := if args.len > start_idx + 1 { args[start_idx + 1].int() } else { 0 }
	return columns, limit
}

fn parse_bytes_value(value string) ![]u8 {
	if value.starts_with('hex:') {
		hex := value[4..]
		if hex.len % 2 != 0 {
			return error('hex bytes must have even length')
		}
		mut out := []u8{cap: hex.len / 2}
		for idx := 0; idx < hex.len; idx += 2 {
			pair := hex[idx..idx + 2]
			out << parse_hex_byte(pair)!
		}
		return out
	}
	return value.bytes()
}

fn parse_hex_nibble(ch u8) !u8 {
	if ch >= `0` && ch <= `9` {
		return u8(ch - `0`)
	}
	if ch >= `a` && ch <= `f` {
		return u8(ch - `a` + 10)
	}
	if ch >= `A` && ch <= `F` {
		return u8(ch - `A` + 10)
	}
	return error('invalid hex nibble')
}

fn parse_hex_byte(pair string) !u8 {
	if pair.len != 2 {
		return error('invalid hex byte: ${pair}')
	}
	high := parse_hex_nibble(pair[0])!
	low := parse_hex_nibble(pair[1])!
	return (high << 4) | low
}

fn parse_typed_value(column storage.ColumnDef, raw string) !storage.ColumnValue {
	if raw == 'null' {
		if !column.nullable {
			return error('column is not nullable: ${column.name}')
		}
		return storage.NullValue{}
	}
	return match column.typ {
		.bool_ {
			match raw {
				'true', '1' { true }
				'false', '0' { false }
				else { return error('invalid bool value for ${column.name}: ${raw}') }
			}
		}
		.i64_ {
			raw.i64()
		}
		.f32_, .f64_ { storage.parse_float_column_value(column, raw)! }
		.string_ {
			raw
		}
		.blob_, .bytes_ {
			parse_bytes_value(raw)!
		}
		.enum_, .json_ {
			raw
		}
		.datetime_ {
			if raw == 'CURRENT_TIMESTAMP' {
				storage.current_datetime_string()
			} else {
				storage.TypedValueEncoder.validate(column, raw)!
				raw
			}
		}
		.markdown_ {
			raw
		}
	}
}

fn parse_json_scalar_value(type_name string, raw string) !storage.ColumnValue {
	column := storage.ColumnDef.new('json_path', parse_column_type(type_name)!, true)!
	match column.typ {
		.blob_, .bytes_, .enum_, .json_, .datetime_, .f32_, .f64_ {
			return error('json path updates only support bool, i64, string, or null')
		}
		else {}
	}

	return parse_typed_value(column, raw)
}

fn parse_json_path_updates(spec string) ![]storage.JsonPathUpdate {
	parts := parse_csv_values(spec)
	if parts.len == 0 {
		return error('updates_csv cannot be empty')
	}
	mut updates := []storage.JsonPathUpdate{cap: parts.len}
	for part in parts {
		field := part.split_nth('=', 2)
		if field.len != 2 {
			return error('invalid json path update: ${part}')
		}
		path := field[0].trim_space()
		payload := field[1].trim_space()
		if payload == 'delete' {
			updates << storage.JsonPathUpdate{
				path:  path
				op:    .delete
				value: storage.NullValue{}
			}
			continue
		}
		if payload == 'null' {
			updates << storage.JsonPathUpdate{
				path:  path
				op:    .set
				value: storage.NullValue{}
			}
			continue
		}
		value_parts := payload.split_nth(':', 2)
		if value_parts.len != 2 {
			return error('json path update must be delete, null, or type:value: ${part}')
		}
		updates << storage.JsonPathUpdate{
			path:  path
			op:    .set
			value: parse_json_scalar_value(value_parts[0].trim_space(), value_parts[1].trim_space())!
		}
	}
	return updates
}

fn build_typed_row(spec storage.TypedTableSpec, field_values_csv string) !storage.TypedRowData {
	assignments := parse_field_assignments(field_values_csv)!
	mut row := storage.TypedRowData.new()
	for column in spec.table.columns {
		if column.name !in assignments {
			continue
		}
		value := parse_typed_value(column, assignments[column.name])!
		match value {
			storage.NullValue {
				row.set_null(column.name)
			}
			else {
				row.set(column.name, value)
			}
		}
	}
	return row
}

fn ingest_external_columns(mut db storage.PersistentDatabase, spec storage.TypedTableSpec, row storage.TypedRowData) !storage.TypedRowData {
	mut next_row := row.clone()
	for column in spec.table.columns {
		if column.typ !in [.blob_, .markdown_] || !next_row.has(column.name) {
			continue
		}
		value := next_row.get(column.name)!
		match value {
			storage.NullValue, storage.MarkdownRef, storage.BlobRef {}
			[]u8 {
				if column.typ != .blob_ { return error('unexpected binary field') }
				next_row.set(column.name, db.blob_store().put(value)!)
			}
			string {
				stored := storage.ingest_external_field_value(mut db, column, value)!
				next_row.set(column.name, stored)
			}
			else {
				return error('unsupported external field payload for ${column.name}')
			}
		}
	}
	return next_row
}

fn apply_insert_defaults(spec storage.TypedTableSpec, row storage.TypedRowData) storage.TypedRowData {
	mut next_row := row.clone()
	current_timestamp := storage.current_datetime_string()
	for column in spec.table.columns {
		if !next_row.has(column.name)
			&& (column.default_current_timestamp || column.auto_update_current_timestamp) {
			next_row.set(column.name, current_timestamp)
		}
	}
	return next_row
}

fn detect_auto_filled_columns(spec storage.TypedTableSpec, original storage.TypedRowData, with_defaults storage.TypedRowData) []string {
	mut names := []string{}
	for column in spec.table.columns {
		if original.has(column.name) {
			continue
		}
		if !with_defaults.has(column.name) {
			continue
		}
		if column.default_current_timestamp || column.auto_update_current_timestamp {
			names << column.name
		}
	}
	return names
}

fn index_column(spec storage.TypedTableSpec, index_name string) !storage.ColumnDef {
	for index in spec.indexes {
		if index.name == index_name {
			return index.value_column(spec.table)
		}
	}
	return error('index not found: ${index_name}')
}

fn table_index_def(spec storage.TypedTableSpec, index_name string) !storage.SchemaIndexDef {
	for index in spec.indexes {
		if index.name == index_name {
			return index
		}
	}
	return error('index not found: ${index_name}')
}

fn format_column_value(value storage.ColumnValue) string {
	return match value {
		storage.NullValue {
			'null'
		}
		bool {
			if value {
				'true'
			} else {
				'false'
			}
		}
		i64 {
			value.str()
		}
		f64 { value.strsci(16) }
		string {
			value
		}
		[]u8 {
			'hex:${value.hex()}'
		}
		storage.BlobRef { 'blob:${value.digest} (${value.size} bytes)' }
		storage.MarkdownRef {
			'markdown:${value.doc_root_id}'
		}
	}
}

fn cli_render_fts_hits(hits []queryapi.FtsHit) string {
	if hits.len == 0 {
		return cli_empty('no hits', 'no ranked FTS matches were produced')
	}
	mut rows := [][]string{cap: hits.len}
	for hit in hits {
		rows << [
			hit.primary_key.bytestr(),
			hit.score.str(),
			hit.matched_terms.join(','),
			hit.matched_scopes.map(queryapi.fts_scope_name(it)).join(','),
			hit.summary,
		]
	}
	mut lines := []string{}
	lines << cli_title('FTS Hits')
	lines << cli_render_table(['pk', 'score', 'terms', 'scopes', 'summary'], rows)
	return lines.join('\n')
}

fn format_typed_row(row storage.TypedSchemaRow, spec storage.TypedTableSpec) string {
	mut parts := []string{cap: spec.table.columns.len + 1}
	parts << 'pk=${row.primary_key.bytestr()}'
	for column in spec.table.columns {
		if !row.data.has(column.name) {
			parts << '${column.name}=<unset>'
			continue
		}
		value := row.data.get(column.name) or { continue }
		parts << '${column.name}=${format_column_value(value)}'
	}
	return parts.join(', ')
}

fn branch_exists(mut db storage.PersistentDatabase, branch string) bool {
	return db.has_branch(branch)
}

fn (mut cli PollyDbCli) run_init() ! {
	engine, args := sql_engine_args(cli.args)!
	if engine == .memory {
		return cli.run_memory_sql(args[1..])
	}
	if engine == .file {
		if args.len != 2 {
			return error('usage: polly init --engine file <path>')
		}
		mut connection := pollysql.create_database(args[1], pollysql.CreateOptions{ engine: .file })!
		connection.close()
		register_initialized_db('file', args[1], '', true)
		println('Created file database ${os.real_path(args[1])}')
		return
	}
	cli.args = args
	ctx := cli.resolve_root_context(1, false)!
	branch := if cli.args.len > ctx.next_idx { cli.args[ctx.next_idx] } else { ctx.default_branch }
	status := storage.PersistentDatabase.inspect(ctx.root_dir, branch) or {
		storage.PersistentDatabaseStatusReport{}
	}
	existing := status.repository_exists || status.catalog_exists
	mut db := if existing {
		storage.PersistentDatabase.open(ctx.root_dir, branch)!
	} else {
		storage.PersistentDatabase.init(ctx.root_dir, branch)!
	}
	defer {
		db.close() or {}
	}
	db.checkpoint()!
	report := db.status_report()!
	register_initialized_db('pollytree', ctx.root_dir, branch, !existing)
	println(cli_render_status_report(report))
}

fn (mut cli PollyDbCli) run_checkpoint() ! {
	ctx := cli.resolve_db_context(1, true)!
	mode := if cli.args.len > ctx.next_idx {
		parse_checkpoint_mode(cli.args[ctx.next_idx])!
	} else {
		storage.CheckpointMode.full
	}
	mode_label := if cli.args.len > ctx.next_idx { cli.args[ctx.next_idx] } else { 'full' }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	db.checkpoint_mode(mode)!
	report := db.status_report()!
	println(cli_render_status_report(report))
	println('')
	println(cli_render_fields('Checkpoint', [
		CliField{'mode', mode_label},
	]))
}

fn (mut cli PollyDbCli) run_compact() ! {
	ctx := cli.resolve_root_context(1, true)!
	res := storage.compact_repository(ctx.root_dir)!
	if cli.json_output {
		println(json2.encode(res))
		return
	}
	println(cli_render_fields('Compact', [
		CliField{'root_dir', res.root_dir},
		CliField{'commits', '${res.commits_before} -> ${res.commits_after}'},
		CliField{'nodes', '${res.nodes_before} -> ${res.nodes_after}'},
		CliField{'commit_bytes', '${res.commit_bytes_before} -> ${res.commit_bytes_after}'},
		CliField{'node_bytes', '${res.node_bytes_before} -> ${res.node_bytes_after}'},
		CliField{'index_bytes', '${res.index_bytes_before} -> ${res.index_bytes_after}'},
		CliField{'reclaimed_bytes', '${res.reclaimed_bytes}'},
		CliField{'branches_preserved', '${res.branches_preserved}'},
		CliField{'tags_preserved', '${res.tags_preserved}'},
		CliField{'duration_ms', '${res.duration_ms}'},
	]))
}

fn (mut cli PollyDbCli) run_refresh_index_snapshots() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	db.refresh_index_snapshots()!
	report := db.status_report()!
	println(cli_render_status_report(report))
	println('')
	println(cli_render_fields('Index Snapshots', [
		CliField{'status', 'done'},
	]))
}

fn (mut cli PollyDbCli) run_sync_push() ! {
	if cli.args[1..].any(it in ['--config', '--route']) {
		return cli.run_s3_branch_sync('push')
	}
	ctx := cli.resolve_db_context(1, true)!
	peer := cli.resolve_sync_peer_context(ctx.next_idx)!
	policy := if cli.args.len > peer.next_idx {
		parse_sync_negotiation_policy(cli.args[peer.next_idx])!
	} else {
		storage.SyncNegotiationPolicy.auto
	}
	mut source_repo := open_cli_persistent_repo(ctx.root_dir)!
	defer {
		source_repo.close() or {}
	}
	mut peer_repo := open_cli_persistent_repo(peer.root_dir)!
	defer {
		peer_repo.close() or {}
	}
	mut effective_policy := policy
	if effective_policy == .auto {
		decision, _, _, _, _ := recommend_sync_policy_for_branches(mut source_repo, ctx.branch, mut
			peer_repo, peer.branch, 40)!
		effective_policy = decision.policy
	}
	execution := build_sync_execution_for_policy(mut source_repo, ctx.branch, mut peer_repo,
		peer.branch, effective_policy)!
	branch := storage.apply_exchange_to_repo(mut peer_repo, execution.exchange)!
	policy_label := if policy == .auto {
		'auto -> ${sync_policy_label(effective_policy)}'
	} else {
		sync_policy_label(effective_policy)
	}
	println(cli_render_sync_result('Sync Push', 'push', ctx.root_dir, ctx.branch, peer.root_dir,
		peer.branch, policy_label, execution.exchange.packets.len,
		sync_packet_bytes(execution.exchange.packets), branch.name, branch.commit_cid, 'applied'))
}

fn (mut cli PollyDbCli) run_sync_pull() ! {
	if cli.args[1..].any(it in ['--config', '--route']) {
		return cli.run_s3_branch_sync('pull')
	}
	ctx := cli.resolve_db_context(1, true)!
	peer := cli.resolve_sync_peer_context(ctx.next_idx)!
	policy := if cli.args.len > peer.next_idx {
		parse_sync_negotiation_policy(cli.args[peer.next_idx])!
	} else {
		storage.SyncNegotiationPolicy.auto
	}
	mut target_repo := open_cli_persistent_repo(ctx.root_dir)!
	defer {
		target_repo.close() or {}
	}
	mut source_repo := open_cli_persistent_repo(peer.root_dir)!
	defer {
		source_repo.close() or {}
	}
	mut effective_policy := policy
	if effective_policy == .auto {
		decision, _, _, _, _ := recommend_sync_policy_for_branches(mut source_repo, peer.branch, mut
			target_repo, ctx.branch, 40)!
		effective_policy = decision.policy
	}
	execution := build_sync_execution_for_policy(mut source_repo, peer.branch, mut target_repo,
		ctx.branch, effective_policy)!
	branch := storage.apply_exchange_to_repo(mut target_repo, execution.exchange)!
	policy_label := if policy == .auto {
		'auto -> ${sync_policy_label(effective_policy)}'
	} else {
		sync_policy_label(effective_policy)
	}
	println(cli_render_sync_result('Sync Pull', 'pull', peer.root_dir, peer.branch, ctx.root_dir,
		ctx.branch, policy_label, execution.exchange.packets.len,
		sync_packet_bytes(execution.exchange.packets), branch.name, branch.commit_cid, 'applied'))
}

fn (mut cli PollyDbCli) run_recommend_sync_policy() ! {
	ctx := cli.resolve_db_context(1, true)!
	peer := cli.resolve_sync_peer_context(ctx.next_idx)!
	simulated_rtt_ms := if cli.args.len > peer.next_idx {
		cli.args[peer.next_idx].int()
	} else {
		40
	}
	mut source_repo := open_cli_persistent_repo(ctx.root_dir)!
	defer {
		source_repo.close() or {}
	}
	mut peer_repo := open_cli_persistent_repo(peer.root_dir)!
	defer {
		peer_repo.close() or {}
	}
	decision, tree_depth, regular_local_ms, manifest1_local_ms, manifest2_local_ms := recommend_sync_policy_for_branches(mut source_repo,
		ctx.branch, mut peer_repo, peer.branch, simulated_rtt_ms)!
	println(cli_render_sync_policy_recommendation(ctx.root_dir, ctx.branch, peer.root_dir,
		peer.branch, simulated_rtt_ms, decision, tree_depth, regular_local_ms, manifest1_local_ms,
		manifest2_local_ms))
}

fn (mut cli PollyDbCli) run_sync_push_sidecar() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx || !cli_looks_like_url(cli.args[ctx.next_idx]) {
		return error('sync-push-sidecar requires [root_dir] [branch] <sidecar_url> [repo_name] [target_branch] [policy]')
	}
	sidecar_url := cli.args[ctx.next_idx]
	mut repo_name := ''
	mut target_branch := ctx.branch
	mut next_idx := ctx.next_idx + 1
	if cli.args.len > next_idx && !looks_like_sync_negotiation_policy(cli.args[next_idx]) {
		if cli.args.len > next_idx + 1
			&& !looks_like_sync_negotiation_policy(cli.args[next_idx + 1]) {
			repo_name = cli.args[next_idx]
			target_branch = cli.args[next_idx + 1]
			next_idx += 2
		} else {
			target_branch = cli.args[next_idx]
			next_idx++
		}
	}
	policy := if cli.args.len > next_idx {
		parse_sidecar_sync_negotiation_policy(cli.args[next_idx])!
	} else {
		resolve_sidecar_default_sync_policy(pollylink.Client{
			base_url:   sidecar_url
			repo_name:  repo_name
			auth_token: cli_sidecar_auth_token()
		})
	}
	mut repo := pollylink.open_local_repo(ctx.root_dir, ctx.branch)!
	defer {
		repo.close() or {}
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	result := pollylink.push_branch_to_sidecar(mut repo, ctx.branch, client, target_branch, policy)!
	result_label := if result.auto_merged { cli_success('auto_merged') } else { 'applied' }
	sidecar_target := if repo_name.len == 0 { sidecar_url } else { '${sidecar_url} [${repo_name}]' }
	println(cli_render_sync_result('Sync Push (Sidecar)', 'push', ctx.root_dir, ctx.branch,
		sidecar_target, target_branch, sidecar_sync_policy_label(policy), result.packet_count,
		result.packet_bytes, result.branch.name, result.branch.commit_cid, result_label))
}

fn (mut cli PollyDbCli) run_sync_pull_sidecar() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx || !cli_looks_like_url(cli.args[ctx.next_idx]) {
		return error('sync-pull-sidecar requires [root_dir] [branch] <sidecar_url> [repo_name] [source_branch] [policy]')
	}
	sidecar_url := cli.args[ctx.next_idx]
	mut repo_name := ''
	mut source_branch := ctx.branch
	mut next_idx := ctx.next_idx + 1
	if cli.args.len > next_idx && !looks_like_sync_negotiation_policy(cli.args[next_idx]) {
		if cli.args.len > next_idx + 1
			&& !looks_like_sync_negotiation_policy(cli.args[next_idx + 1]) {
			repo_name = cli.args[next_idx]
			source_branch = cli.args[next_idx + 1]
			next_idx += 2
		} else {
			source_branch = cli.args[next_idx]
			next_idx++
		}
	}
	policy := if cli.args.len > next_idx {
		parse_sidecar_sync_negotiation_policy(cli.args[next_idx])!
	} else {
		resolve_sidecar_default_sync_policy(pollylink.Client{
			base_url:   sidecar_url
			repo_name:  repo_name
			auth_token: cli_sidecar_auth_token()
		})
	}
	mut repo := pollylink.open_local_repo(ctx.root_dir, ctx.branch)!
	defer {
		repo.close() or {}
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	result := pollylink.pull_branch_from_sidecar(mut repo, ctx.branch, client, source_branch,
		policy)!
	sidecar_source := if repo_name.len == 0 { sidecar_url } else { '${sidecar_url} [${repo_name}]' }
	println(cli_render_sync_result('Sync Pull (Sidecar)', 'pull', sidecar_source, source_branch,
		ctx.root_dir, ctx.branch, sidecar_sync_policy_label(policy), result.packet_count,
		result.packet_bytes, result.branch.name, result.branch.commit_cid, 'applied'))
}

fn (mut cli PollyDbCli) run_sidecar_repos() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-repos requires <sidecar_url>')
	}
	client := pollylink.Client{
		base_url:   cli.args[1]
		auth_token: cli_sidecar_auth_token()
	}
	repos := client.list_repositories()!
	if repos.len == 0 {
		println(cli_empty('no repositories', 'open one with `polly sidecar-open-repo`'))
		return
	}
	mut rows := [][]string{cap: repos.len}
	for repo_name in repos {
		rows << [repo_name]
	}
	println(cli_title('Sidecar Repositories'))
	println(cli_render_table(['repo'], rows))
}

fn (mut cli PollyDbCli) run_sidecar_repo_summaries() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-repo-summaries requires <sidecar_url> [limit]')
	}
	sidecar_url := cli.args[1]
	limit := if cli.args.len > 2 && cli.args[2].int() > 0 { cli.args[2].int() } else { 20 }
	client := pollylink.Client{
		base_url:   sidecar_url
		auth_token: cli_sidecar_auth_token()
	}
	infos := client.list_repository_summaries(limit)!
	println(cli_render_sidecar_repo_summaries(infos))
}

fn (mut cli PollyDbCli) run_sidecar_global_activity() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-global-activity requires <sidecar_url> [limit]')
	}
	sidecar_url := cli.args[1]
	limit := if cli.args.len > 2 && cli.args[2].int() > 0 { cli.args[2].int() } else { 20 }
	client := pollylink.Client{
		base_url:   sidecar_url
		auth_token: cli_sidecar_auth_token()
	}
	entries := client.global_activity(limit)!
	println(cli_render_sidecar_global_activity(entries))
}

fn (mut cli PollyDbCli) run_sidecar_open_repo() ! {
	if cli.args.len < 3 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-open-repo requires <sidecar_url> <repo_name> [default_branch]')
	}
	sidecar_url := cli.args[1]
	repo_name := cli.args[2]
	default_branch := if cli.args.len > 3 { cli.args[3] } else { 'main' }
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	info := client.open_repository(default_branch)!
	println(cli_render_sidecar_repo_info(info))
}

fn (mut cli PollyDbCli) run_sidecar_governance_status() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-governance-status requires <sidecar_url>')
	}
	client := pollylink.Client{
		base_url:   cli.args[1]
		auth_token: cli_sidecar_auth_token()
	}
	status := client.governance_status()!
	println(cli_render_sidecar_governance_status(status))
}

fn (mut cli PollyDbCli) run_sidecar_branches() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-branches requires <sidecar_url> [repo_name]')
	}
	sidecar_url := cli.args[1]
	repo_name := if cli.args.len > 2 { cli.args[2] } else { '' }
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	statuses := client.branch_statuses()!
	println(cli_render_sidecar_branch_statuses(repo_name, statuses))
}

fn (mut cli PollyDbCli) run_sidecar_branch_status() ! {
	if cli.args.len < 3 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-branch-status requires <sidecar_url> [repo_name] <branch>')
	}
	sidecar_url := cli.args[1]
	mut repo_name := ''
	mut branch_name := ''
	if cli.args.len == 3 {
		branch_name = cli.args[2]
	} else {
		repo_name = cli.args[2]
		branch_name = cli.args[3]
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	status := client.branch_status(branch_name)!
	println(cli_render_sidecar_branch_status(repo_name, status))
}

fn (mut cli PollyDbCli) run_sidecar_repo_activity() ! {
	if cli.args.len < 2 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-repo-activity requires <sidecar_url> [repo_name] [limit]')
	}
	sidecar_url := cli.args[1]
	mut repo_name := ''
	mut limit := 10
	if cli.args.len > 2 {
		if cli.args[2].int() > 0 {
			limit = cli.args[2].int()
		} else {
			repo_name = cli.args[2]
		}
	}
	if cli.args.len > 3 {
		limit = cli.args[3].int()
		if limit <= 0 {
			limit = 10
		}
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	entries := client.repo_activity(limit)!
	println(cli_render_sidecar_repo_activity(repo_name, entries))
}

fn (mut cli PollyDbCli) run_sidecar_branch_activity() ! {
	if cli.args.len < 3 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-branch-activity requires <sidecar_url> [repo_name] <branch>')
	}
	sidecar_url := cli.args[1]
	mut repo_name := ''
	mut branch_name := ''
	if cli.args.len == 3 {
		branch_name = cli.args[2]
	} else {
		repo_name = cli.args[2]
		branch_name = cli.args[3]
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	activity := client.branch_activity(branch_name)!
	println(cli_render_sidecar_branch_activity(repo_name, activity))
}

fn (mut cli PollyDbCli) run_sidecar_branch_log() ! {
	if cli.args.len < 3 || !cli_looks_like_url(cli.args[1]) {
		return error('sidecar-branch-log requires <sidecar_url> [repo_name] <branch> [limit]')
	}
	sidecar_url := cli.args[1]
	mut repo_name := ''
	mut branch_name := ''
	mut limit := 10
	if cli.args.len == 3 {
		branch_name = cli.args[2]
	} else if cli.args.len == 4 {
		if cli.args[3].int() > 0 {
			branch_name = cli.args[2]
			limit = cli.args[3].int()
		} else {
			repo_name = cli.args[2]
			branch_name = cli.args[3]
		}
	} else {
		repo_name = cli.args[2]
		branch_name = cli.args[3]
		limit = cli.args[4].int()
		if limit <= 0 {
			limit = 10
		}
	}
	client := pollylink.Client{
		base_url:   sidecar_url
		repo_name:  repo_name
		auth_token: cli_sidecar_auth_token()
	}
	entries := client.branch_log(branch_name, limit)!
	println(cli_render_sidecar_branch_log(repo_name, branch_name, entries))
}

fn (mut cli PollyDbCli) run_sidecar_init_governance() ! {
	if cli.args.len < 4 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-init-governance requires <storage_root> <actor> <token>')
	}
	root_dir := os.real_path(cli.args[1])
	actor := cli.args[2]
	token := cli.args[3]
	pollylink.init_governance(root_dir, actor, token)!
	println(cli_render_field_card('Sidecar Governance', [
		CliField{'root', root_dir},
		CliField{'actor', actor},
		CliField{'status', cli_success('initialized')},
	]))
}

fn (mut cli PollyDbCli) run_sidecar_grant_repo() ! {
	if cli.args.len < 5 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-grant-repo requires <storage_root> <repo_name> <actor> <role>')
	}
	root_dir := os.real_path(cli.args[1])
	repo_name := cli.args[2]
	actor := cli.args[3]
	role := match cli.args[4] {
		'reader' { pollylink.RepoRole.reader }
		'writer' { pollylink.RepoRole.writer }
		'admin' { pollylink.RepoRole.admin }
		else { return error('invalid repo role: ${cli.args[4]}') }
	}

	pollylink.grant_repo_access(root_dir, repo_name, actor, role)!
	println(cli_render_field_card('Sidecar Repo Grant', [
		CliField{'root', root_dir},
		CliField{'repo', repo_name},
		CliField{'actor', actor},
		CliField{'role', cli.args[4]},
		CliField{'status', cli_success('granted')},
	]))
}

fn cli_parse_bool(raw string) !bool {
	value := raw.trim_space().to_lower()
	return match value {
		'true', '1', 'yes', 'y', 'on' { true }
		'false', '0', 'no', 'n', 'off' { false }
		else { return error('invalid boolean: ${raw}') }
	}
}

fn (mut cli PollyDbCli) run_sidecar_set_repo_policy() ! {
	if cli.args.len < 5 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-set-repo-policy requires <storage_root> <repo_name> <allow_push_to_default> <require_auto_merge> [default_sync_policy]')
	}
	root_dir := os.real_path(cli.args[1])
	repo_name := cli.args[2]
	allow_push_to_default := cli_parse_bool(cli.args[3])!
	require_auto_merge := cli_parse_bool(cli.args[4])!
	default_sync_policy := if cli.args.len > 5 && cli.args[5].len > 0 {
		cli.args[5]
	} else {
		'auto'
	}
	pollylink.set_repo_policy(root_dir, repo_name, allow_push_to_default, require_auto_merge,
		default_sync_policy)!
	println(cli_render_field_card('Sidecar Repo Policy', [
		CliField{'root', root_dir},
		CliField{'repo', repo_name},
		CliField{'allow_push_to_default', if allow_push_to_default {
			cli_success('true')
		} else {
			cli_warn('false')
		}},
		CliField{'require_auto_merge', if require_auto_merge {
			cli_warn('true')
		} else {
			cli_dim('false')
		}},
		CliField{'default_sync_policy', default_sync_policy},
		CliField{'status', cli_success('updated')},
	]))
}

fn (mut cli PollyDbCli) run_sidecar_set_branch_policy() ! {
	if cli.args.len < 6 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-set-branch-policy requires <storage_root> <repo_name> <branch_name> <allow_push> <require_auto_merge> [default_sync_policy]')
	}
	root_dir := os.real_path(cli.args[1])
	repo_name := cli.args[2]
	branch_name := cli.args[3]
	allow_push := cli_parse_bool(cli.args[4])!
	require_auto_merge := cli_parse_bool(cli.args[5])!
	default_sync_policy := if cli.args.len > 6 && cli.args[6].len > 0 {
		cli.args[6]
	} else {
		'auto'
	}
	pollylink.set_branch_policy(root_dir, repo_name, branch_name, allow_push, require_auto_merge,
		default_sync_policy)!
	println(cli_render_field_card('Sidecar Branch Policy', [
		CliField{'root', root_dir},
		CliField{'repo', repo_name},
		CliField{'branch', branch_name},
		CliField{'allow_push', if allow_push { cli_success('true') } else { cli_warn('false') }},
		CliField{'require_auto_merge', if require_auto_merge {
			cli_warn('true')
		} else {
			cli_dim('false')
		}},
		CliField{'default_sync_policy', default_sync_policy},
		CliField{'status', cli_success('updated')},
	]))
}

fn (mut cli PollyDbCli) run_sidecar_set_rate_limit() ! {
	if cli.args.len < 3 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-set-rate-limit requires <storage_root> <requests_per_minute>')
	}
	root_dir := os.real_path(cli.args[1])
	requests_per_minute := cli.args[2].int()
	pollylink.set_rate_limit_policy(root_dir, requests_per_minute)!
	println(cli_render_field_card('Sidecar Rate Limit', [
		CliField{'root', root_dir},
		CliField{'requests_per_minute', if requests_per_minute > 0 {
			requests_per_minute.str()
		} else {
			cli_dim('unlimited')
		}},
		CliField{'status', cli_success('updated')},
	]))
}

fn (mut cli PollyDbCli) run_sidecar_audit_log() ! {
	if cli.args.len < 2 || cli_looks_like_url(cli.args[1]) {
		return error('sidecar-audit-log requires <storage_root> [limit]')
	}
	root_dir := os.real_path(cli.args[1])
	limit := if cli.args.len > 2 && cli.args[2].int() > 0 { cli.args[2].int() } else { 20 }
	entries := pollylink.read_audit_entries(root_dir, limit)!
	println(cli_render_sidecar_audit(entries))
}

struct CliBranchRecord {
	name        string
	head_commit string
	is_default  bool
	is_current  bool
}

fn (mut cli PollyDbCli) run_branches() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	names := db.branch_names()
	if cli.json_output {
		repo_default := if cli_has_repository(ctx.root_dir) {
			(cli_open_repository(ctx.root_dir) or {
				storage.Repository{ default_branch: ctx.default_branch }
			}).default_branch
		} else {
			ctx.default_branch
		}
		mut records := []CliBranchRecord{cap: names.len}
		for name in names {
			head := db.branch(name)!
			records << CliBranchRecord{
				name:        head.name
				head_commit: head.commit_cid
				is_default:  head.name == repo_default
				is_current:  head.name == ctx.branch
			}
		}
		println(json2.encode(records))
		return
	}
	if names.len == 0 {
		println(cli_empty('no branches', 'create one with `polly create-branch`'))
		return
	}
	mut rows := [][]string{cap: names.len}
	for name in names {
		head := db.branch(name)!
		rows << [head.name, head.commit_cid]
	}
	println(cli_title('Branches'))
	println(cli_render_table(['branch', 'head_commit'], rows))
}

fn (mut cli PollyDbCli) run_create_branch() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('create-branch requires [root_dir] <new_branch> [from_branch]')
	}
	new_branch := cli.args[ctx.next_idx]
	from_branch := if cli.args.len > ctx.next_idx + 1 {
		cli.args[ctx.next_idx + 1]
	} else {
		ctx.default_branch
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, from_branch)!
	defer {
		db.close() or {}
	}
	source := db.branch(from_branch)!
	created := db.create_branch(new_branch, source.commit_cid)!
	db.checkpoint()!
	println(cli_render_field_card('Branch Created', [
		CliField{'branch', created.name},
		CliField{'head_commit', created.commit_cid},
	]))
}

fn (mut cli PollyDbCli) run_switch() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('switch requires <branch_name>')
	}
	mut target_branch := cli.args[ctx.next_idx]
	mut create_mode := false
	if target_branch == '-b' || target_branch == '--create' {
		if cli.args.len <= ctx.next_idx + 1 {
			return error('switch -b requires <branch_name>')
		}
		target_branch = cli.args[ctx.next_idx + 1]
		create_mode = true
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.default_branch)!
	defer {
		db.close() or {}
	}
	if !db.has_branch(target_branch) {
		if create_mode {
			source := db.branch(ctx.default_branch)!
			db.create_branch(target_branch, source.commit_cid)!
			db.checkpoint()!
		} else {
			return error('branch "${target_branch}" does not exist. Use `polly branch create ${target_branch}` or `polly switch -b ${target_branch}`')
		}
	}
	cli_set_current_branch(ctx.root_dir, target_branch)!
	println(cli_render_field_card('Switched Branch', [
		CliField{'branch', target_branch},
		CliField{'status', cli_success('active')},
	]))
}

fn (mut cli PollyDbCli) run_checkout() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len > ctx.next_idx {
		candidate := cli.args[ctx.next_idx]
		mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.default_branch)!
		defer {
			db.close() or {}
		}
		if db.has_branch(candidate) || candidate == '-b' || candidate == '--create' {
			return cli.run_switch()
		}
	}
	db_ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(db_ctx.root_dir, db_ctx.branch)!
	defer {
		db.close() or {}
	}
	commit := db.checkout(db_ctx.branch)!
	println(cli_render_field_card('Branch Head', [
		CliField{'branch', db_ctx.branch},
		CliField{'commit', commit.cid},
		CliField{'root', commit.root_cid},
		CliField{'parents', commit.parent_cids.len.str()},
		CliField{'author', commit.meta.author},
		CliField{'message', commit.meta.message},
	]))
}

fn (mut cli PollyDbCli) run_show_branch() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	branch := db.branch(ctx.branch)!
	commit := db.checkout(ctx.branch)!
	println(cli_render_field_card('Branch', [
		CliField{'name', branch.name},
		CliField{'head_commit', branch.commit_cid},
	]))
	println('')
	println(cli_render_field_card('Head Commit', [
		CliField{'commit', commit.cid},
		CliField{'root', commit.root_cid},
		CliField{'parents', commit.parent_cids.len.str()},
		CliField{'author', commit.meta.author},
		CliField{'message', commit.meta.message},
	]))
}

fn (mut cli PollyDbCli) run_log() ! {
	ctx := cli.resolve_db_context(1, true)!
	limit := if cli.args.len > ctx.next_idx { cli.args[ctx.next_idx].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	commits := db.branch_log(ctx.branch, limit)!
	if commits.len == 0 {
		println(cli_empty('no commits', 'this branch has no commit history yet'))
		return
	}
	mut rows := [][]string{cap: commits.len}
	for commit in commits {
		rows << [commit.cid, commit.root_cid, commit.meta.author, commit.meta.message]
	}
	println(cli_title('Commit Log'))
	println(cli_render_table(['commit', 'root', 'author', 'message'], rows))
}

fn (mut cli PollyDbCli) run_merge_base() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('merge-base requires [root_dir] <left_branch> <right_branch>')
	}
	left_branch := cli.args[ctx.next_idx]
	right_branch := cli.args[ctx.next_idx + 1]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, left_branch)!
	defer {
		db.close() or {}
	}
	base := db.merge_base_branch(left_branch, right_branch)!
	println(cli_render_commit('Merge Base', base))
}

fn (mut cli PollyDbCli) run_merge_preview() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('merge-preview requires [root_dir] <ours_branch> <theirs_branch>')
	}
	ours_branch := cli.args[ctx.next_idx]
	theirs_branch := cli.args[ctx.next_idx + 1]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ours_branch)!
	defer {
		db.close() or {}
	}
	preview := db.preview_merge(ours_branch, theirs_branch, storage.ChunkConfig.default())!
	println(cli_render_merge_preview(preview))
}

fn (mut cli PollyDbCli) run_merge_report() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('merge-report requires [root_dir] <ours_branch> <theirs_branch> [conflict_limit]')
	}
	ours_branch := cli.args[ctx.next_idx]
	theirs_branch := cli.args[ctx.next_idx + 1]
	conflict_limit := if cli.args.len > ctx.next_idx + 2 {
		cli.args[ctx.next_idx + 2].int()
	} else {
		8
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ours_branch)!
	defer {
		db.close() or {}
	}
	report := db.merge_report(ours_branch, theirs_branch, storage.ChunkConfig.default(),
		conflict_limit)!
	println(cli_render_merge_report(report))
}

fn (mut cli PollyDbCli) run_merge_branch() ! {
	ctx := cli.resolve_root_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('merge-branch requires [root_dir] <ours_branch> <theirs_branch> [strategy]')
	}
	ours_branch := cli.args[ctx.next_idx]
	theirs_branch := cli.args[ctx.next_idx + 1]
	strategy := if cli.args.len > ctx.next_idx + 2 { cli.args[ctx.next_idx + 2] } else { '' }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ours_branch)!
	defer {
		db.close() or {}
	}
	cfg := storage.ChunkConfig.default()
	if ours_branch == theirs_branch { return error('cannot merge a branch into itself') }
	mode := match strategy {
		'' { storage.BranchMergeStrategy.reject }
		'ours' { storage.BranchMergeStrategy.target }
		'theirs' { storage.BranchMergeStrategy.source }
		else { return error('unsupported merge strategy: ${strategy}') }
	}
	target := db.branch(ours_branch)!
	source := db.branch(theirs_branch)!
	suffix := if strategy == '' { '' } else { ' (${strategy})' }
	update := db.merge_branch_heads(target, source, mode, cfg, storage.CommitMeta{
		author:    'polly-cli'
		message:   'merge ${theirs_branch} into ${ours_branch}${suffix}'
		timestamp: time.now().unix()
	}) or {
		if err.code() == 23000 { return error('${err.msg()}; rerun with strategy ours or theirs') }
		return err
	}
	println(cli_render_field_card('Merge Commit', [
		CliField{'branch', update.branch.name},
		CliField{'head_commit', update.branch.commit_cid},
		CliField{'strategy', strategy},
	]))
}

fn (mut cli PollyDbCli) run_tables() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	names := db.table_names()
	if names.len == 0 {
		println(cli_empty('no tables', 'create one with `polly create-table`'))
		return
	}
	mut rows := [][]string{cap: names.len}
	for name in names {
		spec := db.table_spec(name)!
		rows << [name, spec.table.primary_key.join(','), spec.table.columns.len.str(),
			spec.indexes.len.str()]
	}
	println(cli_title('Tables'))
	println(cli_render_table(['table', 'primary_key', 'columns', 'indexes'], rows))
}

fn (mut cli PollyDbCli) run_describe_table() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('describe-table requires [root_dir] [branch] <table_name>')
	}
	table_name := cli.args[ctx.next_idx]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	spec := db.table_spec(table_name)!
	println(cli_render_field_card('Table', [
		CliField{'name', spec.name()},
		CliField{'primary_key', spec.table.primary_key.join(',')},
	]))
	mut column_rows := [][]string{cap: spec.table.columns.len}
	for column in spec.table.columns {
		mut modifiers := []string{}
		if column.nullable {
			modifiers << 'nullable'
		}
		if column.aggregate != .none {
			modifiers << column.aggregate.str()
		}
		if column.default_current_timestamp {
			modifiers << 'current_timestamp'
		}
		if column.auto_update_current_timestamp {
			modifiers << 'auto_update'
		}
		modifier_text := if modifiers.len > 0 { modifiers.join(',') } else { '-' }
		column_rows << [column.name, format_column_type(column), modifier_text]
	}
	println('')
	println(cli_title('Columns'))
	println(cli_render_table(['name', 'type', 'modifiers'], column_rows))
	if spec.indexes.len > 0 {
		mut index_rows := [][]string{cap: spec.indexes.len}
		for index in spec.indexes {
			stored_columns := if index.stored_columns.len > 0 {
				index.stored_columns.join(',')
			} else {
				'-'
			}
			index_rows << [index.name, index.target_label(), format_index_mode(index), stored_columns]
		}
		println('')
		println(cli_title('Indexes'))
		println(cli_render_table(['name', 'target', 'mode', 'stored_columns'], index_rows))
	}
}

fn (mut cli PollyDbCli) run_export_catalog() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	names := db.table_names()
	if names.len == 0 {
		println(cli_empty('no tables', 'create one with `polly create-table`'))
		return
	}
	mut rows := [][]string{cap: names.len}
	for name in names {
		spec := db.table_spec(name)!
		rows << [name, spec.table.primary_key.join(','), spec.table.columns.len.str(),
			spec.indexes.len.str()]
	}
	println(cli_title('Catalog'))
	println(cli_render_table(['table', 'primary_key', 'columns', 'indexes'], rows))
}

fn (mut cli PollyDbCli) run_register_table() ! {
	ctx := cli.resolve_db_context(1, false)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('register-table requires [root_dir] [branch] <table_name> <primary_key_csv> <columns_csv> [indexes_csv]')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key_csv := cli.args[ctx.next_idx + 1]
	columns_csv := cli.args[ctx.next_idx + 2]
	indexes_csv := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3] } else { '-' }
	spec := parse_register_table_spec(table_name, primary_key_csv, columns_csv, indexes_csv)!
	status := storage.PersistentDatabase.inspect(ctx.root_dir, ctx.branch) or {
		storage.PersistentDatabaseStatusReport{}
	}
	mut db := if status.repository_exists || status.catalog_exists {
		storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	} else {
		storage.PersistentDatabase.init(ctx.root_dir, ctx.branch)!
	}
	defer {
		db.close() or {}
	}
	changed := db.register_or_update_table(spec)!
	if changed && db.branch_has_committed_head(ctx.branch) {
		_ = db.rebuild_indexes_at_branch(ctx.branch, [spec.name()], storage.ChunkConfig.default())!
	}
	db.checkpoint()!
	report := db.status_report()!
	println(cli_render_status_report(report))
}

fn (mut cli PollyDbCli) run_register_schema() ! {
	ctx := cli.resolve_schema_db_context(1)!
	if cli.args.len <= ctx.next_idx {
		return error('register-schema requires [root_dir] [branch] <ddl_path> [tables_csv]')
	}
	ddl_path := cli.args[ctx.next_idx]
	tables_csv := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1] } else { '' }
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	target_table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	mut specs := if target_table_names.len == 0 {
		ddl.to_typed_specs()!
	} else {
		mut filtered := []storage.TypedTableSpec{cap: target_table_names.len}
		for table_name in target_table_names {
			filtered << ddl.table_spec(table_name)!
		}
		filtered
	}
	projector_defs := load_cli_yaml_projection_defs(ddl, target_table_names)!
	memory_defs := load_cli_yaml_memory_capability_defs(ddl, target_table_names)!
	status := storage.PersistentDatabase.inspect(ctx.root_dir, ctx.branch) or {
		storage.PersistentDatabaseStatusReport{}
	}
	mut db := if status.repository_exists || status.catalog_exists {
		storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	} else {
		storage.PersistentDatabase.init(ctx.root_dir, ctx.branch)!
	}
	defer {
		db.close() or {}
	}
	plan := db.plan_schema_bundle_update(specs, projector_defs, memory_defs)
	if plan.has_blockers() {
		if cli.json_output {
			mut blocked_subjects := []string{}
			for table in plan.tables {
				if table.preview_kind == .schema_mismatch {
					blocked_subjects << table.table_name
				}
			}
			for action in plan.aggregate_projection_actions {
				if action.kind == .blocked {
					blocked_subjects << action.subject_name
				}
			}
			for action in plan.memory_capability_actions {
				if action.kind == .blocked {
					blocked_subjects << action.subject_name
				}
			}
			println(json2.encode(RegisterSchemaResultDto{
				ddl_path:       ddl_path
				tables:         specs.map(it.name())
				status:         'aborted'
				reason:         'schema update plan contains blocked actions'
				create_table:   plan.count_actions(.create_table)
				add_index:      plan.count_actions(.add_index)
				register_projector: plan.count_actions(.register_projector)
				register_memory_capability: plan.count_actions(.register_memory_capability)
				noop:           plan.count_actions(.noop)
				blocked:        plan.count_actions(.blocked)
				projectors:     projector_defs.len
				memory_caps:    memory_defs.len
				index_rebuild:  'not_started'
				changed_tables: []string{}
				plan:           cli_plan_json_dto(ddl_path, specs, plan).plan
				aggregate_projection_actions: cli_plan_json_dto(ddl_path, specs, plan).aggregate_projection_actions
				memory_capability_actions: cli_plan_json_dto(ddl_path, specs, plan).memory_capability_actions
			}, escape_unicode: true, time_as_unix: true))
			return error('schema update aborted; fix blocked schema objects first: ${blocked_subjects.join(',')}')
		}
		println(cli_render_field_card('Register Schema', [
			CliField{'ddl_path', ddl_path},
			CliField{'tables', if specs.len > 0 { specs.map(it.name()).join(',') } else { '-' }},
			CliField{'status', cli_warn('aborted')},
			CliField{'reason', 'schema update plan contains blocked actions'},
		]))
		println('')
		println(cli_render_schema_update_plan(plan))
		mut blocked_tables := []string{}
		for table in plan.tables {
			if table.preview_kind == .schema_mismatch {
				blocked_tables << table.table_name
			}
		}
		for action in plan.aggregate_projection_actions {
			if action.kind == .blocked {
				blocked_tables << action.subject_name
			}
		}
		for action in plan.memory_capability_actions {
			if action.kind == .blocked {
				blocked_tables << action.subject_name
			}
		}
		return error('schema update aborted; fix blocked schema objects first: ${blocked_tables.join(',')}')
	}
	mut changed_tables := []string{}
	for spec in specs {
		changed := db.register_or_update_table(spec)!
		if changed {
			changed_tables << spec.name()
		}
	}
	for def in projector_defs {
		if def.name in db.projector_names() {
			existing := db.projector_spec(def.name)!
			if !aggregate_projection_defs_equal(existing, def) {
				return error('aggregate projection already registered with different definition: ${def.name}')
			}
			continue
		}
		db.register_aggregate_projection(def)!
	}
	for def in memory_defs {
		existing := find_memory_capability_def(db.memory_capabilities_for_table(def.table_name),
			def.column_name) or {
			db.register_memory_capability(def)!
			continue
		}
		if !memory_capability_defs_equal(existing, def) {
			return error('memory capability already registered with different definition: ${def.table_name}.${def.column_name}')
		}
	}
	index_rebuild_status := if changed_tables.len == 0 {
		cli_dim('not_needed')
	} else if db.branch_has_committed_head(ctx.branch) {
		'rebuilt'
	} else {
		cli_dim('skipped_empty_branch')
	}
	if changed_tables.len > 0 && db.branch_has_committed_head(ctx.branch) {
		_ = db.rebuild_indexes_at_branch(ctx.branch, changed_tables, storage.ChunkConfig.default())!
	}
	db.checkpoint()!
	if cli.json_output {
		println(json2.encode(RegisterSchemaResultDto{
			ddl_path:       ddl_path
			tables:         specs.map(it.name())
			status:         'applied'
			reason:         ''
			create_table:   plan.count_actions(.create_table)
			add_index:      plan.count_actions(.add_index)
			register_projector: plan.count_actions(.register_projector)
			register_memory_capability: plan.count_actions(.register_memory_capability)
			noop:           plan.count_actions(.noop)
			blocked:        plan.count_actions(.blocked)
			projectors:     projector_defs.len
			memory_caps:    memory_defs.len
			index_rebuild:  term.strip_ansi(index_rebuild_status)
			changed_tables: changed_tables
			plan:           cli_plan_json_dto(ddl_path, specs, plan).plan
			aggregate_projection_actions: cli_plan_json_dto(ddl_path, specs, plan).aggregate_projection_actions
			memory_capability_actions: cli_plan_json_dto(ddl_path, specs, plan).memory_capability_actions
		}, escape_unicode: true, time_as_unix: true))
		return
	}
	println(cli_render_field_card('Register Schema', [
		CliField{'ddl_path', ddl_path},
		CliField{'tables', if specs.len > 0 { specs.map(it.name()).join(',') } else { '-' }},
		CliField{'create_table', plan.count_actions(.create_table).str()},
		CliField{'add_index', plan.count_actions(.add_index).str()},
		CliField{'register_projector', plan.count_actions(.register_projector).str()},
		CliField{'register_memory_capability', plan.count_actions(.register_memory_capability).str()},
		CliField{'noop', plan.count_actions(.noop).str()},
		CliField{'projectors', projector_defs.len.str()},
		CliField{'memory_caps', memory_defs.len.str()},
		CliField{'index_rebuild', index_rebuild_status},
		CliField{'changed', if changed_tables.len > 0 {
			changed_tables.join(',')
		} else {
			cli_dim('(none)')
		}},
	]))
	println('')
	println(cli_render_schema_update_plan(plan))
	println('')
	report := db.status_report()!
	println(cli_render_status_report(report))
}

fn (mut cli PollyDbCli) run_preview_schema_update() ! {
	ctx := cli.resolve_schema_db_context(1)!
	if cli.args.len <= ctx.next_idx {
		return error('preview-schema-update requires [root_dir] [branch] <ddl_path> [tables_csv]')
	}
	ddl_path := cli.args[ctx.next_idx]
	tables_csv := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1] } else { '' }
	specs := load_cli_yaml_ddl_specs(ddl_path, tables_csv)!
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	target_table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	projector_defs := load_cli_yaml_projection_defs(ddl, target_table_names)!
	memory_defs := load_cli_yaml_memory_capability_defs(ddl, target_table_names)!
	status := storage.PersistentDatabase.inspect(ctx.root_dir, ctx.branch) or {
		storage.PersistentDatabaseStatusReport{}
	}
	mut db := if status.repository_exists || status.catalog_exists {
		storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	} else {
		storage.PersistentDatabase.init(ctx.root_dir, ctx.branch)!
	}
	defer {
		db.close() or {}
	}
	preview := db.preview_schema_bundle_update(specs, projector_defs, memory_defs)
	if cli.json_output {
		println(json2.encode(cli_preview_json_dto(ddl_path, specs, preview),
			escape_unicode: true
			time_as_unix:   true
		))
		return
	}
	println(cli_render_field_card('Schema Update Preview', [
		CliField{'ddl_path', ddl_path},
		CliField{'tables', if specs.len > 0 { specs.map(it.name()).join(',') } else { '-' }},
		CliField{'new_tables', preview.count_by_kind(.new_table).str()},
		CliField{'additive_indexes', preview.count_by_kind(.additive_indexes).str()},
		CliField{'unchanged', preview.count_by_kind(.unchanged).str()},
		CliField{'aggregate_projections', projector_defs.len.str()},
		CliField{'memory_capabilities', memory_defs.len.str()},
		CliField{'changes', if preview.has_changes() { 'yes' } else { 'no' }},
		CliField{'mismatch', if preview.has_mismatches() { cli_warn('yes') } else { 'no' }},
	]))
	println('')
	println(cli_render_schema_update_preview(preview))
}

fn (mut cli PollyDbCli) run_plan_schema_update() ! {
	ctx := cli.resolve_schema_db_context(1)!
	if cli.args.len <= ctx.next_idx {
		return error('plan-schema-update requires [root_dir] [branch] <ddl_path> [tables_csv]')
	}
	ddl_path := cli.args[ctx.next_idx]
	tables_csv := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1] } else { '' }
	specs := load_cli_yaml_ddl_specs(ddl_path, tables_csv)!
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	target_table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	projector_defs := load_cli_yaml_projection_defs(ddl, target_table_names)!
	memory_defs := load_cli_yaml_memory_capability_defs(ddl, target_table_names)!
	status := storage.PersistentDatabase.inspect(ctx.root_dir, ctx.branch) or {
		storage.PersistentDatabaseStatusReport{}
	}
	mut db := if status.repository_exists || status.catalog_exists {
		storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	} else {
		storage.PersistentDatabase.init(ctx.root_dir, ctx.branch)!
	}
	defer {
		db.close() or {}
	}
	plan := db.plan_schema_bundle_update(specs, projector_defs, memory_defs)
	if cli.json_output {
		println(json2.encode(cli_plan_json_dto(ddl_path, specs, plan),
			escape_unicode: true
			time_as_unix:   true
		))
		return
	}
	println(cli_render_field_card('Schema Update Plan', [
		CliField{'ddl_path', ddl_path},
		CliField{'tables', if specs.len > 0 { specs.map(it.name()).join(',') } else { '-' }},
		CliField{'create_table', plan.count_actions(.create_table).str()},
		CliField{'add_index', plan.count_actions(.add_index).str()},
		CliField{'register_projector', plan.count_actions(.register_projector).str()},
		CliField{'register_memory_capability', plan.count_actions(.register_memory_capability).str()},
		CliField{'blocked', plan.count_actions(.blocked).str()},
		CliField{'has_changes', if plan.has_changes() { 'yes' } else { 'no' }},
	]))
	println('')
	println(cli_render_schema_update_plan(plan))
}

fn (mut cli PollyDbCli) run_validate_schema() ! {
	if cli.args.len < 2 {
		return error('validate-schema requires <ddl_path> [tables_csv]')
	}
	ddl_path := cli.args[1]
	tables_csv := if cli.args.len > 2 { cli.args[2] } else { '' }
	specs := load_cli_yaml_ddl_specs(ddl_path, tables_csv)!
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	target_table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	projector_defs := load_cli_yaml_projection_defs(ddl, target_table_names)!
	memory_defs := load_cli_yaml_memory_capability_defs(ddl, target_table_names)!
	if cli.json_output {
		println(json2.encode(SchemaValidationDto{
			ddl_path:              ddl_path
			tables:                specs.map(it.name())
			aggregate_projections: projector_defs.len
			memory_capabilities:   memory_defs.len
			status:                'ok'
		}, escape_unicode: true, time_as_unix: true))
		return
	}
	println(cli_render_field_card('Schema Validation', [
		CliField{'ddl_path', ddl_path},
		CliField{'tables', specs.map(it.name()).join(',')},
		CliField{'aggregate_projections', projector_defs.len.str()},
		CliField{'memory_capabilities', memory_defs.len.str()},
		CliField{'status', 'ok'},
	]))
}

fn (mut cli PollyDbCli) run_describe_schema() ! {
	if cli.args.len < 2 {
		return error('describe-schema requires <ddl_path> [tables_csv]')
	}
	ddl_path := cli.args[1]
	tables_csv := if cli.args.len > 2 { cli.args[2] } else { '' }
	specs := load_cli_yaml_ddl_specs(ddl_path, tables_csv)!
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	target_table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	projector_defs := load_cli_yaml_projection_defs(ddl, target_table_names)!
	memory_defs := load_cli_yaml_memory_capability_defs(ddl, target_table_names)!
	if cli.json_output {
		println(json2.encode(cli_schema_describe_json_dto(ddl_path, specs, projector_defs, memory_defs),
			escape_unicode: true
			time_as_unix:   true
		))
		return
	}
	println(cli_render_field_card('Schema', [
		CliField{'ddl_path', ddl_path},
		CliField{'tables', specs.map(it.name()).join(',')},
		CliField{'aggregate_projections', projector_defs.len.str()},
		CliField{'memory_capabilities', memory_defs.len.str()},
	]))
	for spec in specs {
		println('')
		println(cli_render_compiled_table_spec(spec))
	}
	if projector_defs.len > 0 {
		println('')
		println(cli_render_aggregate_projection_defs(projector_defs))
	}
	if memory_defs.len > 0 {
		println('')
		println(cli_render_memory_capability_defs(memory_defs))
	}
}

fn load_cli_yaml_ddl_specs(ddl_path string, tables_csv string) ![]storage.TypedTableSpec {
	ddl := storage.load_yaml_ddl_file(ddl_path)!
	if tables_csv.len == 0 || tables_csv == '-' {
		return ddl.to_typed_specs()!
	}
	mut specs := []storage.TypedTableSpec{}
	for table_name in parse_csv_values(tables_csv) {
		specs << ddl.table_spec(table_name)!
	}
	return specs
}

fn load_cli_yaml_projection_defs(ddl storage.YamlDdlFile, target_table_names []string) ![]storage.AggregateProjectionDef {
	mut defs := ddl.aggregate_projection_defs()!
	if target_table_names.len == 0 {
		return defs
	}
	return defs.filter(it.table_name in target_table_names)
}

fn load_cli_yaml_memory_capability_defs(ddl storage.YamlDdlFile, target_table_names []string) ![]storage.MemoryCapabilityDef {
	mut defs := ddl.memory_capability_defs()!
	if target_table_names.len == 0 {
		return defs
	}
	return defs.filter(it.table_name in target_table_names)
}

fn aggregate_projection_defs_equal(left storage.AggregateProjectionDef, right storage.AggregateProjectionDef) bool {
	return left.name == right.name && left.table_name == right.table_name
		&& left.column_name == right.column_name && left.source_json_path == right.source_json_path
		&& left.source_markdown_selector == right.source_markdown_selector
		&& left.aggregate == right.aggregate && left.priority == right.priority
		&& left.cost_hint == right.cost_hint
}

fn memory_capability_defs_equal(left storage.MemoryCapabilityDef, right storage.MemoryCapabilityDef) bool {
	return left.table_name == right.table_name && left.column_name == right.column_name
		&& left.options.enabled == right.options.enabled
		&& left.options.embedding_index == right.options.embedding_index
		&& left.options.reflection_kind == right.options.reflection_kind
		&& left.options.replay_anchor == right.options.replay_anchor
		&& left.options.link_evidence_blocks == right.options.link_evidence_blocks
		&& left.options.link_semantic_neighbors == right.options.link_semantic_neighbors
}

fn find_memory_capability_def(defs []storage.MemoryCapabilityDef, column_name string) ?storage.MemoryCapabilityDef {
	for def in defs {
		if def.column_name == column_name {
			return def
		}
	}
	return none
}

fn cli_render_schema_update_preview(preview storage.TypedSchemaUpdatePreview) string {
	if preview.tables.len == 0 && preview.aggregate_projections.len == 0
		&& preview.memory_capabilities.len == 0 {
		return cli_empty('Schema update preview', 'No tables selected.')
	}
	mut rows := [][]string{}
	for table in preview.tables {
		detail := match table.kind {
			.new_table {
				if table.added_indexes.len > 0 {
					'new table with ${table.incoming_indexes} indexes'
				} else {
					'new table'
				}
			}
			.unchanged {
				'no schema change'
			}
			.additive_indexes {
				'add indexes: ${table.added_indexes.join(',')}'
			}
			.schema_mismatch {
				table.mismatch_reasons.join(' | ')
			}
		}
		rows << [
			table.table_name,
			match table.kind {
				.new_table { cli_success('new_table') }
				.unchanged { cli_dim('unchanged') }
				.additive_indexes { cli_info('additive_indexes') }
				.schema_mismatch { cli_warn('schema_mismatch') }
			},
			detail,
		]
	}
	for projection in preview.aggregate_projections {
		rows << [
			projection.subject_name,
			if projection.blocked {
				cli_warn('blocked')
			} else if projection.changed {
				cli_info('register_projector')
			} else {
				cli_dim('unchanged')
			},
			if projection.blocked {
				projection.reason
			} else if projection.changed {
				'register aggregate projection'
			} else {
				'no schema change'
			},
		]
	}
	for capability in preview.memory_capabilities {
		rows << [
			capability.subject_name,
			if capability.blocked {
				cli_warn('blocked')
			} else if capability.changed {
				cli_info('register_memory_capability')
			} else {
				cli_dim('unchanged')
			},
			if capability.blocked {
				capability.reason
			} else if capability.changed {
				'register memory capability'
			} else {
				'no schema change'
			},
		]
	}
	return cli_render_table(['table', 'result', 'detail'], rows)
}

fn cli_render_schema_update_plan(plan storage.TypedSchemaUpdatePlan) string {
	if plan.tables.len == 0 && plan.aggregate_projection_actions.len == 0
		&& plan.memory_capability_actions.len == 0 {
		return cli_empty('Schema update plan', 'No tables selected.')
	}
	mut rows := [][]string{}
	for table in plan.tables {
		for action in table.actions {
			rows << [
				table.table_name,
				match action.kind {
					.create_table { cli_success('create_table') }
					.add_index { cli_info('add_index') }
					.register_projector { cli_info('register_projector') }
					.register_memory_capability { cli_info('register_memory_capability') }
					.noop { cli_dim('noop') }
					.blocked { cli_warn('blocked') }
				},
				action.detail,
			]
		}
	}
	for action in plan.aggregate_projection_actions {
		rows << [action.subject_name, match action.kind {
			.create_table { cli_success('create_table') }
			.add_index { cli_info('add_index') }
			.register_projector { cli_info('register_projector') }
			.register_memory_capability { cli_info('register_memory_capability') }
			.noop { cli_dim('noop') }
			.blocked { cli_warn('blocked') }
		}, action.detail]
	}
	for action in plan.memory_capability_actions {
		rows << [action.subject_name, match action.kind {
			.create_table { cli_success('create_table') }
			.add_index { cli_info('add_index') }
			.register_projector { cli_info('register_projector') }
			.register_memory_capability { cli_info('register_memory_capability') }
			.noop { cli_dim('noop') }
			.blocked { cli_warn('blocked') }
		}, action.detail]
	}
	return cli_render_table(['table', 'action', 'detail'], rows)
}

fn cli_render_aggregate_projection_defs(defs []storage.AggregateProjectionDef) string {
	mut rows := [][]string{}
	for def in defs {
		source := if def.source_json_path.len > 0 {
			'json:${def.source_json_path}'
		} else if def.source_markdown_selector.len > 0 {
			'markdown:${def.source_markdown_selector}'
		} else {
			'column'
		}
		rows << [
			def.name,
			def.table_name,
			def.column_name,
			source,
			def.priority.str(),
			def.cost_hint.str(),
		]
	}
	mut lines := []string{}
	lines << cli_title('Aggregate Projections')
	lines << cli_render_table(['name', 'table', 'column', 'source', 'priority', 'cost_hint'], rows)
	return lines.join('\n')
}

fn cli_render_memory_capability_defs(defs []storage.MemoryCapabilityDef) string {
	mut rows := [][]string{}
	for def in defs {
		rows << [
			def.table_name,
			def.column_name,
			if def.options.enabled { 'enabled' } else { 'disabled' },
			if def.options.embedding_index.len > 0 { def.options.embedding_index } else { '-' },
			def.options.reflection_kind,
			if def.options.replay_anchor { 'anchor' } else { '-' },
			if def.options.link_evidence_blocks { 'evidence' } else { '-' },
			if def.options.link_semantic_neighbors { 'neighbors' } else { '-' },
		]
	}
	mut lines := []string{}
	lines << cli_title('Memory Capabilities')
	lines << cli_render_table(['table', 'column', 'enabled', 'embedding_index', 'reflection_kind',
		'replay_anchor', 'link_blocks', 'link_neighbors'], rows)
	return lines.join('\n')
}

fn preview_kind_text(kind storage.TypedTableUpdatePreviewKind) string {
	return match kind {
		.new_table { 'new_table' }
		.unchanged { 'unchanged' }
		.additive_indexes { 'additive_indexes' }
		.schema_mismatch { 'schema_mismatch' }
	}
}

fn plan_action_kind_text(kind storage.TypedSchemaPlanActionKind) string {
	return match kind {
		.create_table { 'create_table' }
		.add_index { 'add_index' }
		.register_projector { 'register_projector' }
		.register_memory_capability { 'register_memory_capability' }
		.noop { 'noop' }
		.blocked { 'blocked' }
	}
}

fn cli_preview_json_dto(ddl_path string, specs []storage.TypedTableSpec, preview storage.TypedSchemaUpdatePreview) SchemaUpdatePreviewDto {
	return SchemaUpdatePreviewDto{
		ddl_path:         ddl_path
		tables:           specs.map(it.name())
		new_tables:       preview.count_by_kind(.new_table)
		additive_indexes: preview.count_by_kind(.additive_indexes)
		unchanged:        preview.count_by_kind(.unchanged)
		aggregate_projections: preview.aggregate_projections.len
		memory_capabilities:   preview.memory_capabilities.len
		has_changes:      preview.has_changes()
		has_mismatches:   preview.has_mismatches()
		preview:          preview.tables.map(SchemaUpdatePreviewTableDto{
			table_name:       it.table_name
			kind:             preview_kind_text(it.kind)
			added_indexes:    it.added_indexes
			mismatch_reasons: it.mismatch_reasons
			existing_indexes: it.existing_indexes
			incoming_indexes: it.incoming_indexes
		})
		aggregate_projection_preview: preview.aggregate_projections.map(SchemaResourcePreviewDto{
			subject_kind: it.subject_kind
			subject_name: it.subject_name
			table_name:   it.table_name
			changed:      it.changed
			blocked:      it.blocked
			reason:       it.reason
		})
		memory_capability_preview: preview.memory_capabilities.map(SchemaResourcePreviewDto{
			subject_kind: it.subject_kind
			subject_name: it.subject_name
			table_name:   it.table_name
			changed:      it.changed
			blocked:      it.blocked
			reason:       it.reason
		})
	}
}

fn cli_plan_json_dto(ddl_path string, specs []storage.TypedTableSpec, plan storage.TypedSchemaUpdatePlan) SchemaUpdatePlanDto {
	return SchemaUpdatePlanDto{
		ddl_path:     ddl_path
		tables:       specs.map(it.name())
		create_table: plan.count_actions(.create_table)
		add_index:    plan.count_actions(.add_index)
		register_projector: plan.count_actions(.register_projector)
		register_memory_capability: plan.count_actions(.register_memory_capability)
		noop:         plan.count_actions(.noop)
		blocked:      plan.count_actions(.blocked)
		has_changes:  plan.has_changes()
		has_blockers: plan.has_blockers()
		plan:         plan.tables.map(SchemaUpdatePlanTableDto{
			table_name:       it.table_name
			preview_kind:     preview_kind_text(it.preview_kind)
			mismatch_reasons: it.mismatch_reasons
			actions:          it.actions.map(SchemaUpdatePlanActionDto{
				table_name:   it.table_name
				subject_kind: it.subject_kind
				subject_name: it.subject_name
				kind:         plan_action_kind_text(it.kind)
				detail:       it.detail
			})
		})
		aggregate_projection_actions: plan.aggregate_projection_actions.map(SchemaUpdatePlanActionDto{
			table_name:   it.table_name
			subject_kind: it.subject_kind
			subject_name: it.subject_name
			kind:         plan_action_kind_text(it.kind)
			detail:       it.detail
		})
		memory_capability_actions: plan.memory_capability_actions.map(SchemaUpdatePlanActionDto{
			table_name:   it.table_name
			subject_kind: it.subject_kind
			subject_name: it.subject_name
			kind:         plan_action_kind_text(it.kind)
			detail:       it.detail
		})
	}
}

fn cli_schema_describe_json_dto(ddl_path string, specs []storage.TypedTableSpec, projector_defs []storage.AggregateProjectionDef, memory_defs []storage.MemoryCapabilityDef) SchemaDescribeDto {
	return SchemaDescribeDto{
		ddl_path:              ddl_path
		tables:                specs.map(it.name())
		table_specs:           specs.map(SchemaTableDto{
			name:        it.name()
			primary_key: it.table.primary_key
			columns:     it.table.columns.map(SchemaTableColumnDto{
				name:        it.name
				typ:         format_column_type(it)
				nullable:    it.nullable
				aggregate:   it.aggregate.str()
				modifiers:   column_modifier_labels(it)
				enum_values: it.enum_values
			})
			indexes:     it.indexes.map(SchemaTableIndexDto{
				name:           it.name
				target:         it.target_label()
				mode:           format_index_mode(it)
				stored_columns: it.stored_columns
			})
		})
		aggregate_projections: projector_defs.map(SchemaAggregateProjectionDto{
			name:                     it.name
			table_name:               it.table_name
			column_name:              it.column_name
			aggregate:                it.aggregate.str()
			source_json_path:         it.source_json_path
			source_markdown_selector: it.source_markdown_selector
			priority:                 it.priority
			cost_hint:                it.cost_hint.str()
		})
		memory_capabilities:   memory_defs.map(SchemaMemoryCapabilityDto{
			table_name:              it.table_name
			column_name:             it.column_name
			enabled:                 it.options.enabled
			embedding_index:         it.options.embedding_index
			reflection_kind:         it.options.reflection_kind
			replay_anchor:           it.options.replay_anchor
			link_evidence_blocks:    it.options.link_evidence_blocks
			link_semantic_neighbors: it.options.link_semantic_neighbors
		})
	}
}

fn column_modifier_labels(column storage.ColumnDef) []string {
	mut modifiers := []string{}
	if column.nullable {
		modifiers << 'nullable'
	}
	if column.aggregate != .none {
		modifiers << column.aggregate.str()
	}
	if column.default_current_timestamp {
		modifiers << 'current_timestamp'
	}
	if column.auto_update_current_timestamp {
		modifiers << 'auto_update'
	}
	return modifiers
}

fn (mut cli PollyDbCli) run_rebuild_indexes() ! {
	ctx := cli.resolve_db_context(1, true)!
	tables_csv := if cli.args.len > ctx.next_idx { cli.args[ctx.next_idx] } else { '' }
	table_names := if tables_csv.len == 0 || tables_csv == '-' {
		[]string{}
	} else {
		parse_csv_values(tables_csv)
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	if !db.branch_has_committed_head(ctx.branch) {
		println(cli_render_field_card('Rebuild Indexes', [
			CliField{'branch', ctx.branch},
			CliField{'tables', if table_names.len > 0 {
				table_names.join(',')
			} else {
				cli_dim('(all)')
			}},
			CliField{'status', cli_dim('skipped')},
			CliField{'reason', 'branch has no committed head yet'},
		]))
		return
	}
	update := db.rebuild_indexes_at_branch(ctx.branch, table_names, storage.ChunkConfig.default())!
	db.checkpoint()!
	mut fields := [
		CliField{'branch', ctx.branch},
		CliField{'tables', if table_names.len > 0 {
			table_names.join(',')
		} else {
			cli_dim('(all)')
		}},
		CliField{'commit', update.branch.commit_cid},
		CliField{'root', update.snapshot.commit.root_cid},
	]
	println(cli_render_field_card('Rebuild Indexes', fields))
}

fn (mut cli PollyDbCli) run_projectors() ! {
	ctx := cli.resolve_db_context(1, true)!
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	states := db.projection_states_at_branch(ctx.branch)!
	if states.len == 0 {
		println(cli_empty('no aggregate projectors',
			'register one with `polly register-aggregate-projection`'))
		return
	}
	report := db.status_report()!
	println(cli_render_field_card('Projectors', [
		CliField{'recommended_policy', report.recommended_aggregate_projection_refresh_policy},
		CliField{'fresh', report.fresh_projectors.str()},
		CliField{'stale', report.stale_projectors.str()},
	]))
	println('')
	mut rows := [][]string{cap: states.len}
	for state in states {
		rows << [
			state.projection.name,
			state.projection.table_name,
			state.projection.column_name,
			state.projection.priority.str(),
			state.projection.cost_hint.str(),
			if state.fresh { 'fresh' } else { 'stale' },
			if state.stale_reason.len > 0 { state.stale_reason } else { '-' },
		]
	}
	println(cli_render_table(['name', 'table', 'column', 'priority', 'cost', 'state', 'reason'],
		rows))
}

fn (mut cli PollyDbCli) run_register_aggregate_projection() ! {
	ctx := cli.resolve_db_context(1, false)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('register-aggregate-projection requires [root_dir] [branch] <name> <table_name> <column_name> [json_path] [priority] [cost_hint]')
	}
	name := cli.args[ctx.next_idx]
	table_name := cli.args[ctx.next_idx + 1]
	column_name := cli.args[ctx.next_idx + 2]
	json_path := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3] } else { '' }
	priority := if cli.args.len > ctx.next_idx + 4 { cli.args[ctx.next_idx + 4].int() } else { 100 }
	cost_hint := if cli.args.len > ctx.next_idx + 5 {
		parse_aggregate_projection_cost_hint(cli.args[ctx.next_idx + 5])!
	} else {
		storage.AggregateProjectionCostHint.medium
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch) or {
		storage.PersistentDatabase.init(ctx.root_dir, ctx.branch)!
	}
	defer {
		db.close() or {}
	}
	def := if json_path.len == 0 {
		storage.AggregateProjectionDef.sum_i64(name, table_name, column_name)!
	} else {
		storage.AggregateProjectionDef.sum_json_i64(name, table_name, column_name, json_path)!
	}.with_priority(priority).with_cost_hint(cost_hint)
	if name !in db.projector_names() {
		db.register_aggregate_projection(def)!
	}
	states := db.projection_states_at_branch(ctx.branch) or { []storage.AggregateProjectorState{} }
	if states.len == 0 {
		println(cli_render_fields('Projector Registered', [
			CliField{'name', name},
			CliField{'state', 'pending'},
		]))
		return
	}
	for state in states {
		if state.projection.name == name {
			println(cli_render_fields('Projector Registered', [
				CliField{'name', state.projection.name},
				CliField{'table', state.projection.table_name},
				CliField{'column', state.projection.column_name},
				CliField{'priority', state.projection.priority.str()},
				CliField{'cost_hint', state.projection.cost_hint.str()},
				CliField{'state', if state.fresh { 'fresh' } else { 'stale' }},
				CliField{'reason', if state.stale_reason.len > 0 { state.stale_reason } else { '-' }},
			]))
			return
		}
	}
	println(cli_render_fields('Projector Registered', [
		CliField{'name', name},
	]))
}

fn (mut cli PollyDbCli) run_refresh_aggregate_projections() ! {
	ctx := cli.resolve_db_context(1, true)!
	policy := if cli.args.len > ctx.next_idx {
		parse_aggregate_projection_refresh_policy(cli.args[ctx.next_idx])!
	} else {
		storage.AggregateProjectionRefreshPolicy.stale_all
	}
	limit := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	effective_limit := match policy {
		.none {
			-1
		}
		.stale_one {
			1
		}
		.stale_up_to {
			if limit > 0 { limit } else { return error('stale_up_to requires a positive [limit]') }
		}
		.stale_all {
			0
		}
	}

	if effective_limit < 0 {
		println(cli_render_fields('Projector Refresh', [
			CliField{'policy', 'none'},
			CliField{'status', 'skipped'},
		]))
		println('')
		mut rows := [][]string{}
		for state in db.projection_states_at_branch(ctx.branch)! {
			rows << [
				state.projection.name,
				if state.fresh { 'fresh' } else { 'stale' },
				if state.stale_reason.len > 0 { state.stale_reason } else { '-' },
			]
		}
		if rows.len > 0 {
			println(cli_render_table(['name', 'state', 'reason'], rows))
		}
		return
	}
	commit := db.refresh_aggregate_projections_limited(ctx.branch, storage.ChunkConfig.default(), storage.CommitMeta{
		author:    'polly-cli'
		message:   'refresh aggregate projections'
		timestamp: 0
	}, effective_limit)!
	println(cli_render_fields('Projector Refresh', [
		CliField{'policy', policy.str()},
		CliField{'commit', commit.cid},
		CliField{'root', commit.root_cid},
	]))
	if commit.virtual_roots.len > 0 {
		println('')
		mut rows := [][]string{cap: commit.virtual_roots.len}
		for virtual_root in commit.virtual_roots {
			rows << [
				virtual_root.name,
				if virtual_root.root_cid.len > 0 { virtual_root.root_cid } else { '(pending)' },
				virtual_root.source_data_root_cid,
				virtual_root.fresh.str(),
			]
		}
		println(cli_render_table(['name', 'virtual_root', 'source_data_root', 'fresh'], rows))
	}
}

fn (mut cli PollyDbCli) run_put_row() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('put-row requires [root_dir] [branch] <table_name> <primary_key> <field_values_csv>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	field_values_csv := cli.args[ctx.next_idx + 2]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	input_row := build_typed_row(spec, field_values_csv)!
	row := ingest_external_columns(mut db, spec, apply_insert_defaults(spec, input_row))!
	auto_filled := detect_auto_filled_columns(spec, input_row, row)
	cfg := storage.ChunkConfig.default()
	if !branch_exists(mut db, ctx.branch) {
		codec := storage.TypedRowCodec.new(spec.table)
		table_view := storage.TableView.new(storage.Tree{}, table_name)
		mut tree := storage.Tree.build([
			storage.KVPair{
				key:   table_view.row_key(primary_key.bytes())
				value: codec.encode(row)!
			},
		], cfg)!
		tree = storage.rebuild_typed_indexes_for_specs(tree, [spec], cfg)!
		tree = storage.rebuild_typed_aggregates_for_specs(tree, [spec], cfg)!
		_ = db.commit_to_branch(ctx.branch, tree, storage.CommitMeta{
			author:    'polly-cli'
			message:   'init branch ${ctx.branch} with ${table_name}:${primary_key}'
			timestamp: 0
		})!
	} else {
		_ = session.put_row(mut db, table_name, primary_key.bytes(), row, cfg, storage.CommitMeta{
			author:    'polly-cli'
			message:   'put row ${table_name}:${primary_key}'
			timestamp: 0
		})!
	}
	session2 := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	loaded := session2.get_row(mut db, table_name, primary_key.bytes())!
	if auto_filled.len > 0 {
		println(cli_render_fields('Auto-filled', [
			CliField{'columns', auto_filled.join(',')},
		]))
		println('')
	}
	println(cli_render_rows('Row', spec, [loaded]))
}

fn (mut cli PollyDbCli) run_set_json_path() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 5 {
		return error('set-json-path requires [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path> <value_type> <value>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	json_column := cli.args[ctx.next_idx + 2]
	json_path := cli.args[ctx.next_idx + 3]
	value_type := cli.args[ctx.next_idx + 4]
	raw_value := cli.args[ctx.next_idx + 5]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	value := parse_json_scalar_value(value_type, raw_value)!
	_ = session.set_json_path(mut db, table_name, primary_key.bytes(), json_column, json_path,
		value, storage.ChunkConfig.default(), storage.CommitMeta{
		author:    'polly-cli'
		message:   'set json path ${json_column}.${json_path}'
		timestamp: 0
	})!
	loaded := session.get_row(mut db, table_name, primary_key.bytes())!
	println(cli_render_rows('Row', spec, [loaded]))
}

fn (mut cli PollyDbCli) run_null_json_path() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('null-json-path requires [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	json_column := cli.args[ctx.next_idx + 2]
	json_path := cli.args[ctx.next_idx + 3]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	_ = session.set_json_path_null(mut db, table_name, primary_key.bytes(), json_column, json_path,
		storage.ChunkConfig.default(), storage.CommitMeta{
		author:    'polly-cli'
		message:   'null json path ${json_column}.${json_path}'
		timestamp: 0
	})!
	loaded := session.get_row(mut db, table_name, primary_key.bytes())!
	println(cli_render_rows('Row', spec, [loaded]))
}

fn (mut cli PollyDbCli) run_delete_json_path() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('delete-json-path requires [root_dir] [branch] <table_name> <primary_key> <json_column> <json_path>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	json_column := cli.args[ctx.next_idx + 2]
	json_path := cli.args[ctx.next_idx + 3]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	_ = session.delete_json_path(mut db, table_name, primary_key.bytes(), json_column, json_path,
		storage.ChunkConfig.default(), storage.CommitMeta{
		author:    'polly-cli'
		message:   'delete json path ${json_column}.${json_path}'
		timestamp: 0
	})!
	loaded := session.get_row(mut db, table_name, primary_key.bytes())!
	println(cli_render_rows('Row', spec, [loaded]))
}

fn (mut cli PollyDbCli) run_patch_json_paths() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('patch-json-paths requires [root_dir] [branch] <table_name> <primary_key> <json_column> <updates_csv>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	json_column := cli.args[ctx.next_idx + 2]
	updates_csv := cli.args[ctx.next_idx + 3]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	updates := parse_json_path_updates(updates_csv)!
	_ = session.patch_json_paths(mut db, table_name, primary_key.bytes(), json_column, updates,
		storage.ChunkConfig.default(), storage.CommitMeta{
		author:    'polly-cli'
		message:   'patch json paths ${json_column}'
		timestamp: 0
	})!
	loaded := session.get_row(mut db, table_name, primary_key.bytes())!
	println(cli_render_rows('Row', spec, [loaded]))
}

fn (mut cli PollyDbCli) run_get_row() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('get-row requires [root_dir] [branch] <table_name> <primary_key>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	row := session.get_row(mut db, table_name, primary_key.bytes())!
	println(cli_render_rows('Row', spec, [row]))
}

fn (mut cli PollyDbCli) run_delete_row() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('delete-row requires [root_dir] [branch] <table_name> <primary_key>')
	}
	table_name := cli.args[ctx.next_idx]
	primary_key := cli.args[ctx.next_idx + 1]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	cfg := storage.ChunkConfig.default()
	_ = session.delete_row(mut db, table_name, primary_key.bytes(), cfg, storage.CommitMeta{
		author:    'polly-cli'
		message:   'delete row ${table_name}:${primary_key}'
		timestamp: 0
	}) or {
		if err.msg().contains('empty tree') {
			return error('cannot delete the last row from branch ${ctx.branch} yet')
		}
		return err
	}
	println('deleted ${table_name}:${primary_key}')
}

fn (mut cli PollyDbCli) run_count_rows() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('count-rows requires [root_dir] [branch] <table_name>')
	}
	table_name := cli.args[ctx.next_idx]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	count := session.count_rows(mut db, table_name)!
	println(cli_render_fields('Count', [
		CliField{'table', table_name},
		CliField{'count', count.str()},
	]))
}

fn (mut cli PollyDbCli) run_count_rows_range() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('count-rows-range requires [root_dir] [branch] <table_name> <start_primary_key> <end_primary_key>')
	}
	table_name := cli.args[ctx.next_idx]
	start_primary_key := cli.args[ctx.next_idx + 1].bytes()
	end_primary_key := cli.args[ctx.next_idx + 2].bytes()
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	count := session.count_rows_range(mut db, table_name, start_primary_key, end_primary_key)!
	println(cli_render_fields('Count Range', [
		CliField{'table', table_name},
		CliField{'start', cli.args[ctx.next_idx + 1]},
		CliField{'end', cli.args[ctx.next_idx + 2]},
		CliField{'count', count.str()},
	]))
}

fn (mut cli PollyDbCli) run_sum_column() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 1 {
		return error('sum-column requires [root_dir] [branch] <table_name> <column_name>')
	}
	table_name := cli.args[ctx.next_idx]
	column_name := cli.args[ctx.next_idx + 1]
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	sum := session.sum_i64_column(mut db, table_name, column_name)!
	println(cli_render_fields('Sum', [
		CliField{'table', table_name},
		CliField{'column', column_name},
		CliField{'sum', sum.str()},
	]))
}

fn (mut cli PollyDbCli) run_sum_column_range() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('sum-column-range requires [root_dir] [branch] <table_name> <column_name> <start_primary_key> <end_primary_key>')
	}
	table_name := cli.args[ctx.next_idx]
	column_name := cli.args[ctx.next_idx + 1]
	start_primary_key := cli.args[ctx.next_idx + 2].bytes()
	end_primary_key := cli.args[ctx.next_idx + 3].bytes()
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	sum := session.sum_i64_column_range(mut db, table_name, column_name, start_primary_key,
		end_primary_key)!
	println(cli_render_fields('Sum Range', [
		CliField{'table', table_name},
		CliField{'column', column_name},
		CliField{'start', cli.args[ctx.next_idx + 2]},
		CliField{'end', cli.args[ctx.next_idx + 3]},
		CliField{'sum', sum.str()},
	]))
}

fn (mut cli PollyDbCli) run_scan_table() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('scan-table requires [root_dir] [branch] <table_name> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	limit := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	rows := session.scan_table(mut db, table_name, limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'this table has no rows yet'))
		return
	}
	println(cli_render_rows('Rows', spec, rows))
}

fn (mut cli PollyDbCli) run_lookup_index() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('lookup-index requires [root_dir] [branch] <table_name> <index_name> <value> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_value := cli.args[ctx.next_idx + 2]
	limit := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	value := parse_typed_value(column, raw_value)!
	rows := session.lookup_index(mut db, table_name, index_name, value, limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no rows matched this index value'))
		return
	}
	println(cli_render_fields('Index Lookup', [
		CliField{'index', index.name},
		CliField{'mode', if index.stores_row { 'covering' } else { 'standard' }},
		CliField{'matches', rows.len.str()},
	]))
	println('')
	println(cli_render_rows('', spec, rows))
}

fn (mut cli PollyDbCli) run_scan_index_between() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('scan-index-between requires [root_dir] [branch] <table_name> <index_name> <start_value> <end_value> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_start := cli.args[ctx.next_idx + 2]
	raw_end := cli.args[ctx.next_idx + 3]
	limit := if cli.args.len > ctx.next_idx + 4 { cli.args[ctx.next_idx + 4].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	start_value := parse_typed_value(column, raw_start)!
	end_value := parse_typed_value(column, raw_end)!
	rows := session.lookup_index_between(mut db, table_name, index_name, start_value, end_value,
		limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no values matched the requested range'))
		return
	}
	println(cli_render_fields('Index Scan', [
		CliField{'index', index.name},
		CliField{'mode', if index.stores_row { 'covering' } else { 'standard' }},
		CliField{'scan', 'between'},
		CliField{'matches', rows.len.str()},
	]))
	println('')
	println(cli_render_rows('', spec, rows))
}

fn (mut cli PollyDbCli) run_scan_index_after() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('scan-index-after requires [root_dir] [branch] <table_name> <index_name> <value> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_value := cli.args[ctx.next_idx + 2]
	limit := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	value := parse_typed_value(column, raw_value)!
	rows := session.lookup_index_after(mut db, table_name, index_name, value, limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no values were found after the requested boundary'))
		return
	}
	println(cli_render_fields('Index Scan', [
		CliField{'index', index.name},
		CliField{'mode', if index.stores_row { 'covering' } else { 'standard' }},
		CliField{'scan', 'after'},
		CliField{'matches', rows.len.str()},
	]))
	println('')
	println(cli_render_rows('', spec, rows))
}

fn (mut cli PollyDbCli) run_scan_index_before() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('scan-index-before requires [root_dir] [branch] <table_name> <index_name> <value> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_value := cli.args[ctx.next_idx + 2]
	limit := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	value := parse_typed_value(column, raw_value)!
	rows := session.lookup_index_before(mut db, table_name, index_name, value, limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no values were found before the requested boundary'))
		return
	}
	println(cli_render_fields('Index Scan', [
		CliField{'index', index.name},
		CliField{'mode', if index.stores_row { 'covering' } else { 'standard' }},
		CliField{'scan', 'before'},
		CliField{'matches', rows.len.str()},
	]))
	println('')
	println(cli_render_rows('', spec, rows))
}

fn (mut cli PollyDbCli) run_scan_index() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('scan-index requires [root_dir] [branch] <table_name> <index_name> <value> [start_primary_key] [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_value := cli.args[ctx.next_idx + 2]
	start_primary_key := if cli.args.len > ctx.next_idx + 3 {
		cli.args[ctx.next_idx + 3].bytes()
	} else {
		[]u8{}
	}
	limit := if cli.args.len > ctx.next_idx + 4 { cli.args[ctx.next_idx + 4].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	value := parse_typed_value(column, raw_value)!
	mut cursor := session.index_cursor(mut db, table_name, index_name, value, start_primary_key,
		limit)!
	rows := cursor.collect(limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no rows matched this index value'))
		return
	}
	println('index=${index.name} mode=${if index.stores_row { 'covering' } else { 'standard' }} matches=${rows.len}')
	for row in rows {
		println(format_typed_row(row.row, spec))
	}
}

fn (mut cli PollyDbCli) run_prefix_index() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 2 {
		return error('prefix-index requires [root_dir] [branch] <table_name> <index_name> <prefix> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_prefix := cli.args[ctx.next_idx + 2]
	limit := if cli.args.len > ctx.next_idx + 3 { cli.args[ctx.next_idx + 3].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	prefix := parse_typed_value(column, raw_prefix)!
	rows := session.lookup_index_prefix(mut db, table_name, index_name, prefix, limit)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no rows matched this prefix'))
		return
	}
	println('index=${index.name} mode=${if index.stores_row { 'covering' } else { 'standard' }} scan=prefix matches=${rows.len}')
	for row in rows {
		println(format_typed_row(row, spec))
	}
}

fn (mut cli PollyDbCli) run_prefix_index_projected() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 3 {
		return error('prefix-index-projected requires [root_dir] [branch] <table_name> <index_name> <prefix> <columns_csv> [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	index_name := cli.args[ctx.next_idx + 1]
	raw_prefix := cli.args[ctx.next_idx + 2]
	columns := parse_csv_values(cli.args[ctx.next_idx + 3])
	if columns.len == 0 {
		return error('columns_csv cannot be empty')
	}
	limit := if cli.args.len > ctx.next_idx + 4 { cli.args[ctx.next_idx + 4].int() } else { 0 }
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	index := table_index_def(spec, index_name)!
	column := index_column(spec, index_name)!
	prefix := parse_typed_value(column, raw_prefix)!
	rows := session.lookup_index_prefix_projected(mut db, table_name, index_name, prefix, limit,
		columns)!
	if rows.len == 0 {
		println(cli_empty('no rows', 'no rows matched this prefix'))
		return
	}
	println('index=${index.name} mode=${if index.stores_row { 'covering' } else { 'standard' }} scan=prefix projected=${columns.join(',')} matches=${rows.len}')
	for row in rows {
		println(format_typed_row(row, spec))
	}
}

fn (mut cli PollyDbCli) run_query_fts_preview() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 4 {
		return error('query-fts-preview requires [root_dir] [branch] <table_name> <column_name> <scope> <kind> <terms_csv> [select_columns_csv] [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	column_name := cli.args[ctx.next_idx + 1]
	scope := parse_fts_scope(cli.args[ctx.next_idx + 2])!
	kind := parse_fts_query_kind(cli.args[ctx.next_idx + 3])!
	terms := parse_csv_values(cli.args[ctx.next_idx + 4])
	select_columns, limit := parse_optional_columns_and_limit(cli.args, ctx.next_idx + 5)!
	query := queryapi.FtsRequest{
		table_name:     table_name
		column_name:    column_name
		scope:          scope
		kind:           kind
		terms:          terms
		select_columns: select_columns
		limit:          limit
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	_ = db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	mut query_db := queryapi.open_database(ctx.root_dir, ctx.branch)!
	defer {
		query_db.close() or {}
	}
	query_session := query_db.begin_session(ctx.branch)!
	preview := queryapi.preview_fts_details_in_session(query_session, query)!
	mut lines := []string{}
	lines << cli_render_field_card('FTS Query Preview', [
		CliField{'table', preview.plan.table_name},
		CliField{'column', preview.plan.column_name},
		CliField{'scope', queryapi.fts_scope_name(preview.plan.scope)},
		CliField{'kind', queryapi.fts_kind_name(preview.plan.kind)},
		CliField{'selector', preview.plan.selector},
		CliField{'strategy', preview.plan.strategy},
		CliField{'index', if preview.plan.index_name.len > 0 {
			preview.plan.index_name
		} else {
			cli_dim('(scan)')
		}},
		CliField{'terms', preview.plan.term_count.str()},
		CliField{'limit', preview.plan.limit.str()},
	])
	if preview.warnings.len > 0 {
		lines << ''
		lines << cli_render_field_card('Warnings', preview.warnings.map(CliField{'warning', it}))
	}
	if preview.notes.len > 0 {
		lines << ''
		lines << cli_render_field_card('Notes', preview.notes.map(CliField{'note', it}))
	}
	println(lines.join('\n'))
}

fn (mut cli PollyDbCli) run_query_fts() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx + 4 {
		return error('query-fts requires [root_dir] [branch] <table_name> <column_name> <scope> <kind> <terms_csv> [select_columns_csv] [limit]')
	}
	table_name := cli.args[ctx.next_idx]
	column_name := cli.args[ctx.next_idx + 1]
	scope := parse_fts_scope(cli.args[ctx.next_idx + 2])!
	kind := parse_fts_query_kind(cli.args[ctx.next_idx + 3])!
	terms := parse_csv_values(cli.args[ctx.next_idx + 4])
	select_columns, limit := parse_optional_columns_and_limit(cli.args, ctx.next_idx + 5)!
	query := queryapi.FtsRequest{
		table_name:     table_name
		column_name:    column_name
		scope:          scope
		kind:           kind
		terms:          terms
		select_columns: select_columns
		limit:          limit
	}
	mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
	defer {
		db.close() or {}
	}
	session := db.begin_session(storage.SessionOptions.for_branch(ctx.branch))!
	spec := session.table_spec(table_name)!
	mut query_db := queryapi.open_database(ctx.root_dir, ctx.branch)!
	defer {
		query_db.close() or {}
	}
	query_session := query_db.begin_session(ctx.branch)!
	result := queryapi.query_fts(query_session, mut query_db, query)!
	if result.rows.len == 0 {
		println(cli_empty('no rows', 'no rows matched this FTS query'))
		return
	}
	mut lines := []string{}
	lines << cli_render_field_card('FTS Query', [
		CliField{'table', result.plan.table_name},
		CliField{'column', result.plan.column_name},
		CliField{'scope', queryapi.fts_scope_name(result.plan.scope)},
		CliField{'kind', queryapi.fts_kind_name(result.plan.kind)},
		CliField{'strategy', result.plan.strategy},
		CliField{'index', if result.plan.index_name.len > 0 {
			result.plan.index_name
		} else {
			cli_dim('(scan)')
		}},
		CliField{'matches', result.rows.len.str()},
	])
	lines << ''
	lines << cli_render_fts_hits(result.hits)
	lines << ''
	lines << cli_render_query_rows('Rows', spec, result.rows)
	println(lines.join('\n'))
}

fn (mut cli PollyDbCli) run_distill_agentview_memory() ! {
	ctx := cli.resolve_db_context(1, true)!
	max_jobs := if cli.args.len > ctx.next_idx { cli.args[ctx.next_idx].int() } else { 4 }
	neighbor_limit := if cli.args.len > ctx.next_idx + 1 {
		cli.args[ctx.next_idx + 1].int()
	} else {
		8
	}
	min_evidence := if cli.args.len > ctx.next_idx + 2 {
		cli.args[ctx.next_idx + 2].int()
	} else {
		1
	}
	recent_sessions := if cli.args.len > ctx.next_idx + 3 {
		cli.args[ctx.next_idx + 3].int()
	} else {
		if max_jobs * 16 > 64 { max_jobs * 16 } else { 64 }
	}
	candidate_limit := if cli.args.len > ctx.next_idx + 4 {
		cli.args[ctx.next_idx + 4].int()
	} else {
		0
	}
	candidate_offset := if cli.args.len > ctx.next_idx + 5 {
		cli.args[ctx.next_idx + 5].int()
	} else {
		0
	}
	preview_only := cli_memory_preview_only()
	store := if preview_only {
		agentview.PollyDbStore.open_existing(ctx.root_dir)
	} else {
		agentview.PollyDbStore.open(ctx.root_dir)!
	}
	if !preview_only {
		_ = store.ensure_memory_schema()!
	}
	$if llama_cpp ? {
		embedding_model_path := cli_memory_embedding_model_path()!
		mut embedding_engine := memory.new_llama_embedding_engine(memory.LlamaEmbeddingConfig{
			model_path:   embedding_model_path
			n_ctx:        512
			n_batch:      512
			n_gpu_layers: 0
		})!
		defer {
			embedding_engine.close()
		}
		options := agentview.MemoryDistillOptions{
			recent_sessions:  if recent_sessions > 0 { recent_sessions } else { 64 }
			max_jobs:         if max_jobs > 0 { max_jobs } else { 4 }
			neighbor_limit:   if neighbor_limit > 0 { neighbor_limit } else { 8 }
			min_evidence:     if min_evidence > 0 { min_evidence } else { 1 }
			candidate_limit:  candidate_limit
			candidate_offset: candidate_offset
		}
		if preview_only {
			mut previews := []agentview.MemoryDistillPreviewCard{}
			if cli_memory_use_heuristic_distill() {
				previews = store.preview_recent_memory_heuristic(mut embedding_engine, options)!
			} else {
				generation_model_path := cli_memory_generation_model_path()!
				mut generator := memory.new_llama_generation_engine(memory.LlamaGenerationConfig{
					model_path:       generation_model_path
					n_ctx:            2048
					n_batch:          512
					n_gpu_layers:     0
					max_tokens:       260
					max_output_bytes: 12000
				})!
				defer {
					generator.close()
				}
				previews =
					store.preview_recent_memory(mut embedding_engine, mut generator, options)!
			}
			mut keep_count := 0
			mut discard_count := 0
			mut discard_reasons := map[string]int{}
			for preview in previews {
				if preview.decision.keep {
					keep_count++
				} else {
					discard_count++
					reason := if preview.decision.reason.len > 0 {
						preview.decision.reason
					} else {
						'discard'
					}
					discard_reasons[reason] = discard_reasons[reason] + 1
				}
			}
			println(cli_render_field_card('AgentView Memory Preview', [
				CliField{'root_dir', ctx.root_dir},
				CliField{'branch', ctx.branch},
				CliField{'cards', previews.len.str()},
				CliField{'keep', keep_count.str()},
				CliField{'discard', discard_count.str()},
				CliField{'discard_reasons', cli_memory_preview_reason_counts(discard_reasons)},
			]))
			if previews.len == 0 {
				println('')
				println(cli_empty('no preview cards',
					'no current AgentView memory candidates reached preview generation'))
				return
			}
			for preview in previews {
				println('')
				println(cli_render_field_card('Preview', [
					CliField{'action', preview.write_plan.action},
					CliField{'reason', preview.write_plan.reason},
					CliField{'score', preview.write_plan.score.str()},
					CliField{'confidence', preview.write_plan.trace.confidence},
					CliField{'title', preview.title},
					CliField{'topic', preview.topic_key},
					CliField{'evidence', preview.evidence_count.str()},
					CliField{'supersedes', preview.supersedes_id},
					CliField{'signals', cli_memory_preview_join(preview.write_plan.trace.signals)},
					CliField{'blockers', cli_memory_preview_join(preview.write_plan.trace.blockers)},
					CliField{'inference', preview.write_plan.trace.inference},
				]))
				println('')
				if preview.write_plan.action == 'discard' {
					println(cli_empty('discarded candidate',
						'quality gate blocked this candidate; no memory card will be written'))
				} else {
					println(preview.summary_md.trim_space())
					if preview.insight_md.trim_space().len > 0 {
						println('')
						println(preview.insight_md.trim_space())
					}
				}
			}
			return
		}
		mut persisted := []memory.PersistedReflection{}
		if cli_memory_use_heuristic_distill() {
			persisted = store.distill_recent_memory_heuristic(mut embedding_engine, options)!
		} else {
			generation_model_path := cli_memory_generation_model_path()!
			mut generator := memory.new_llama_generation_engine(memory.LlamaGenerationConfig{
				model_path:       generation_model_path
				n_ctx:            2048
				n_batch:          512
				n_gpu_layers:     0
				max_tokens:       260
				max_output_bytes: 12000
			})!
			defer {
				generator.close()
			}
			persisted = store.distill_recent_memory(mut embedding_engine, mut generator, options)!
		}
		println(cli_render_field_card('AgentView Memory Distillation', [
			CliField{'root_dir', ctx.root_dir},
			CliField{'branch', ctx.branch},
			CliField{'reflections', persisted.len.str()},
		]))
		if persisted.len == 0 {
			println('')
			println(cli_empty('no new reflections',
				'all current AgentView memory sources have already been distilled'))
			return
		}
		for reflection in persisted {
			println('')
			println(cli_render_field_card('Reflection', [
				CliField{'id', reflection.reflection_id},
				CliField{'kind', reflection.reflection_kind},
				CliField{'title', reflection.title},
				CliField{'topic', reflection.topic_key},
				CliField{'sources', reflection.source_refs.len.str()},
			]))
			println('')
			println(reflection.summary_md.trim_space())
			if reflection.insight_md.trim_space().len > 0 {
				println('')
				println(reflection.insight_md.trim_space())
			}
		}
	} $else {
		return error('distill-agentview-memory requires a polly binary built with `-d llama_cpp`')
	}
}

fn (mut cli PollyDbCli) run_extract_agentview_memory() ! {
	ctx := cli.resolve_db_context(1, true)!
	if cli.args.len <= ctx.next_idx {
		return error('extract-agentview-memory requires [root_dir] [branch] <query_text> [seed_limit] [neighbor_limit] [reflection_limit]')
	}
	query_text := cli.args[ctx.next_idx]
	seed_limit := if cli.args.len > ctx.next_idx + 1 { cli.args[ctx.next_idx + 1].int() } else { 4 }
	neighbor_limit := if cli.args.len > ctx.next_idx + 2 {
		cli.args[ctx.next_idx + 2].int()
	} else {
		8
	}
	reflection_limit := if cli.args.len > ctx.next_idx + 3 {
		cli.args[ctx.next_idx + 3].int()
	} else {
		4
	}
	store := agentview.PollyDbStore.open(ctx.root_dir)!
	_ = store.ensure_memory_schema()!
	$if llama_cpp ? {
		embedding_model_path := cli_memory_embedding_model_path()!
		mut db := storage.PersistentDatabase.open(ctx.root_dir, ctx.branch)!
		defer {
			db.close() or {}
		}
		mut embedding_engine := memory.new_llama_embedding_engine(memory.LlamaEmbeddingConfig{
			model_path:   embedding_model_path
			n_ctx:        512
			n_batch:      512
			n_gpu_layers: 0
		})!
		defer {
			embedding_engine.close()
		}
		result := memorydb.replay_query(mut db, mut embedding_engine, memory.ReplayQueryRequest{
			branch_name:      ctx.branch
			text:             query_text
			seed_limit:       if seed_limit > 0 { seed_limit } else { 4 }
			neighbor_limit:   if neighbor_limit > 0 { neighbor_limit } else { 8 }
			reflection_limit: if reflection_limit > 0 { reflection_limit } else { 4 }
		})!
		println(cli_render_field_card('AgentView Memory Extraction', [
			CliField{'root_dir', ctx.root_dir},
			CliField{'branch', ctx.branch},
			CliField{'query', query_text},
			CliField{'source_hits', result.source_hits.len.str()},
			CliField{'evidence_hits', result.evidence_hits.len.str()},
			CliField{'reflections', result.reflections.len.str()},
		]))
		if result.reflections.len > 0 {
			println('')
			mut reflection_rows := [][]string{cap: result.reflections.len}
			for reflection in result.reflections {
				reflection_rows << [reflection.reflection_id, reflection.reflection_kind,
					reflection.title, '${reflection.score:.4f}', reflection.topic_key]
			}
			println(cli_title('Reflections'))
			println(cli_render_table(['id', 'kind', 'title', 'score', 'topic'], reflection_rows))
		}
		if result.evidence_hits.len > 0 {
			println('')
			mut evidence_rows := [][]string{cap: result.evidence_hits.len}
			for hit in result.evidence_hits {
				evidence_rows << [hit.table_name, hit.primary_key.bytestr(), hit.column_name,
					'${hit.score:.4f}', hit.via_link_kind, hit.anchor]
			}
			println(cli_title('Evidence'))
			println(cli_render_table(['table', 'primary_key', 'column', 'score', 'via', 'anchor'],
				evidence_rows))
		}
		if result.source_hits.len > 0 {
			println('')
			mut source_rows := [][]string{cap: result.source_hits.len}
			for hit in result.source_hits {
				source_rows << [hit.table_name, hit.primary_key.bytestr(), hit.column_name,
					'${hit.score:.4f}', hit.scope.str(), hit.anchor]
			}
			println(cli_title('Source Hits'))
			println(cli_render_table(['table', 'primary_key', 'column', 'score', 'scope', 'anchor'],
				source_rows))
		}
		for reflection in result.reflections {
			println('')
			println(cli_render_field_card('Reflection Detail', [
				CliField{'id', reflection.reflection_id},
				CliField{'title', reflection.title},
			]))
			println('')
			println(reflection.summary_md.trim_space())
			if reflection.insight_md.trim_space().len > 0 {
				println('')
				println(reflection.insight_md.trim_space())
			}
		}
	} $else {
		return error('extract-agentview-memory requires a polly binary built with `-d llama_cpp`')
	}
}

fn main() {
	mut cli := PollyDbCli.new(os.args[1..])
	cli.run() or {
		eprintln(err.msg())
		if err.msg().starts_with('unknown command:') || err.msg().contains('requires <')
			|| err.msg().contains('requires [') {
			eprintln(cli.usage())
		}
		exit(1)
	}
}
