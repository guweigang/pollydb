// AI 写入 PR demo 数据生成器（P1）
//
// 用真实 pollydb 引擎跑完 docs/ai_write_pr_demo.md 里的 7 幕，
// 把每一幕的 commit、表快照和 merge report 导出给 demo/ai-write-pr 回放。
//
//   v run ./cmd/ai_pr_demo
//   v run ./cmd/ai_pr_demo --out demo/ai-write-pr --store /tmp/pollytree-ai-pr
//
// 输出：<out>/demo-data.json 和 <out>/demo-data.js（window.AI_PR_DEMO = ...）
module main

import json2
import os
import storage

// 2026-11-20 09:00 CST
const base_timestamp = i64(1795136400)

// ---------- export model ----------

struct ExportCommit {
	cid         string
	root_cid    string
	parent_cids []string
	author      string
	message     string
	timestamp   i64
	branch      string
	merged_from string
	act         string
}

struct ExportTableStat {
	table_name       string
	row_changes      int
	conflict_changes int
}

struct ExportConflict {
	key        string
	table_name string
	base_row   string
	ours_row   string
	theirs_row string
}

struct ExportMergeReport {
	ours_branch     string
	theirs_branch   string
	base_commit_cid string
	conflicts       int
	changed_keys    int
	fast_forward    bool
	table_stats     []ExportTableStat
	conflict_rows   []ExportConflict
	resolution      string
}

struct ExportSnapshot {
	contracts        []map[string]string
	field_provenance []map[string]string
	review_checks    []map[string]string
}

struct ExportAct {
	id               string
	title            string
	takeaway         string
	narration        string
	branch           string
	commit_cid       string
	baseline_act     string
	focus            []string
	commands         []string
	snapshot         ExportSnapshot
	has_merge_report bool
	merge_report     ExportMergeReport
}

struct ExportParagraph {
	anchor string
	text   string
}

struct ExportDoc {
	doc_id     string
	title      string
	paragraphs []ExportParagraph
}

struct DemoExport {
	title        string
	tagline      string
	generated_by string
	store_root   string
	acts         []ExportAct
	commits      []ExportCommit
	source_docs  []ExportDoc
}

// ---------- schema ----------

fn contracts_spec() !storage.TypedTableSpec {
	table := storage.TableDef.new('contracts', [
		storage.ColumnDef.new('doc_id', .string_, false)!,
		storage.ColumnDef.new('counterparty', .string_, false)!,
		storage.ColumnDef.new('effective_date', .string_, false)!,
		storage.ColumnDef.new('renewal', .string_, false)!,
		storage.ColumnDef.new('liability_cap', .string_, false)!,
		storage.ColumnDef.new('amount', .i64_, false)!,
		storage.ColumnDef.new('status', .string_, false)!,
	], ['doc_id'])!
	return storage.TypedTableSpec.new(table, []storage.SchemaIndexDef{})
}

fn provenance_spec() !storage.TypedTableSpec {
	table := storage.TableDef.new('field_provenance', [
		storage.ColumnDef.new('prov_id', .string_, false)!,
		storage.ColumnDef.new('doc_id', .string_, false)!,
		storage.ColumnDef.new('field', .string_, false)!,
		storage.ColumnDef.new('value', .string_, false)!,
		storage.ColumnDef.new('source_ref', .string_, false)!,
		storage.ColumnDef.new('confidence', .i64_, false)!,
		storage.ColumnDef.new('model', .string_, false)!,
		storage.ColumnDef.new('prompt_version', .string_, false)!,
		storage.ColumnDef.new('author_kind', .string_, false)!,
		storage.ColumnDef.new('author', .string_, false)!,
		storage.ColumnDef.new('derived_from_root_hash', .string_, false)!,
	], ['prov_id'])!
	return storage.TypedTableSpec.new(table, []storage.SchemaIndexDef{})
}

fn checks_spec() !storage.TypedTableSpec {
	table := storage.TableDef.new('review_checks', [
		storage.ColumnDef.new('check_id', .string_, false)!,
		storage.ColumnDef.new('doc_id', .string_, false)!,
		storage.ColumnDef.new('field', .string_, false)!,
		storage.ColumnDef.new('rule', .string_, false)!,
		storage.ColumnDef.new('confidence', .i64_, false)!,
		storage.ColumnDef.new('result', .string_, false)!,
		storage.ColumnDef.new('checker', .string_, false)!,
	], ['check_id'])!
	return storage.TypedTableSpec.new(table, []storage.SchemaIndexDef{})
}

// ---------- row builders ----------

struct Contract {
	doc_id         string
	counterparty   string
	effective_date string
	renewal        string
	liability_cap  string
	amount         i64
	status         string
}

fn (c Contract) row() storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('doc_id', c.doc_id)
	row.set('counterparty', c.counterparty)
	row.set('effective_date', c.effective_date)
	row.set('renewal', c.renewal)
	row.set('liability_cap', c.liability_cap)
	row.set('amount', c.amount)
	row.set('status', c.status)
	return row
}

struct Provenance {
	doc_id         string
	field          string
	value          string
	source_ref     string
	confidence     i64
	model          string
	prompt_version string
	author_kind    string
	author         string
	derived_from   string
}

fn (p Provenance) id() string {
	return '${p.doc_id}/${p.field}'
}

fn (p Provenance) row() storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('prov_id', p.id())
	row.set('doc_id', p.doc_id)
	row.set('field', p.field)
	row.set('value', p.value)
	row.set('source_ref', p.source_ref)
	row.set('confidence', p.confidence)
	row.set('model', p.model)
	row.set('prompt_version', p.prompt_version)
	row.set('author_kind', p.author_kind)
	row.set('author', p.author)
	row.set('derived_from_root_hash', p.derived_from)
	return row
}

fn check_row(doc_id string, field string, confidence i64, result string, checker string) storage.TypedRowData {
	mut row := storage.TypedRowData.new()
	row.set('check_id', '${doc_id}/${field}')
	row.set('doc_id', doc_id)
	row.set('field', field)
	row.set('rule', 'confidence >= 90')
	row.set('confidence', confidence)
	row.set('result', result)
	row.set('checker', checker)
	return row
}

fn contract_map(items []Contract) map[string]storage.TypedRowData {
	mut out := map[string]storage.TypedRowData{}
	for item in items {
		out[item.doc_id] = item.row()
	}
	return out
}

fn provenance_map(items []Provenance) map[string]storage.TypedRowData {
	mut out := map[string]storage.TypedRowData{}
	for item in items {
		out[item.id()] = item.row()
	}
	return out
}

fn render_value(value storage.ColumnValue) string {
	return match value {
		string { value }
		i64 { value.str() }
		f64 { value.str() }
		bool { if value { 'true' } else { 'false' } }
		storage.NullValue { '' }
		storage.BlobRef { 'blob:${value.digest}' }
		storage.MarkdownRef { 'markdown:${value.doc_root_id}' }
		[]u8 { 'hex:${value.hex()}' }
	}
}


fn ct(doc_id string, counterparty string, effective_date string, renewal string, liability_cap string, amount i64, status string) Contract {
	return Contract{
		doc_id:         doc_id
		counterparty:   counterparty
		effective_date: effective_date
		renewal:        renewal
		liability_cap:  liability_cap
		amount:         amount
		status:         status
	}
}

fn pv(doc_id string, field string, value string, source_ref string, confidence i64, model string, prompt_version string, author_kind string, author string, derived_from string) Provenance {
	return Provenance{
		doc_id:         doc_id
		field:          field
		value:          value
		source_ref:     source_ref
		confidence:     confidence
		model:          model
		prompt_version: prompt_version
		author_kind:    author_kind
		author:         author
		derived_from:   derived_from
	}
}

fn para(anchor string, text string) ExportParagraph {
	return ExportParagraph{
		anchor: anchor
		text:   text
	}
}

fn doc(doc_id string, title string, paragraphs []ExportParagraph) ExportDoc {
	return ExportDoc{
		doc_id:     doc_id
		title:      title
		paragraphs: paragraphs
	}
}

// ---------- demo driver ----------

struct Demo {
mut:
	db      storage.PersistentDatabase
	cfg     storage.ChunkConfig
	clock   i64
	commits []ExportCommit
	acts    []ExportAct
	seen    map[string]bool
	tmp_seq int
}

fn (mut d Demo) meta(author string, message string) storage.CommitMeta {
	d.clock += 17 * 60
	return storage.CommitMeta{
		author:    author
		message:   message
		timestamp: d.clock
	}
}

fn (mut d Demo) record(branch string, act string, merged_from string) !string {
	log := d.db.branch_log(branch, 1)!
	if log.len == 0 {
		return error('branch ${branch} has no commits')
	}
	c := log[0]
	if c.cid !in d.seen {
		d.seen[c.cid] = true
		d.commits << ExportCommit{
			cid:         c.cid
			root_cid:    c.root_cid
			parent_cids: c.parent_cids.clone()
			author:      c.meta.author
			message:     c.meta.message
			timestamp:   c.meta.timestamp
			branch:      branch
			merged_from: merged_from
			act:         act
		}
	}
	return c.cid
}

// write 把多张表的变更放进同一个 working set，形成一个 commit。
fn (mut d Demo) write(branch string, act string, author string, message string, contracts []Contract, provenance []Provenance, checks map[string]storage.TypedRowData) !string {
	session := d.db.open_session(branch)!
	mut tx := session.begin_working_set(mut d.db)!
	if contracts.len > 0 {
		tx.put_rows('contracts', contract_map(contracts), d.cfg)!
	}
	if provenance.len > 0 {
		tx.put_rows('field_provenance', provenance_map(provenance), d.cfg)!
	}
	if checks.len > 0 {
		tx.put_rows('review_checks', checks, d.cfg)!
	}
	_ = tx.commit(mut d.db, d.meta(author, message))!
	return d.record(branch, act, '')
}

fn (mut d Demo) report(ours string, theirs string, resolution string) !ExportMergeReport {
	r := d.db.merge_report(ours, theirs, d.cfg, 16)!
	mut stats := []ExportTableStat{}
	for s in r.table_stats {
		stats << ExportTableStat{
			table_name:       s.table_name
			row_changes:      s.row_changes
			conflict_changes: s.conflict_changes
		}
	}
	mut rows := []ExportConflict{}
	for c in r.conflict_keys {
		rows << ExportConflict{
			key:        c.key
			table_name: c.table_name
			base_row:   c.base_row
			ours_row:   c.ours_row
			theirs_row: c.theirs_row
		}
	}
	return ExportMergeReport{
		ours_branch:     r.preview.ours_branch
		theirs_branch:   r.preview.theirs_branch
		base_commit_cid: r.preview.base_commit_cid
		conflicts:       r.preview.conflicts
		changed_keys:    r.preview.changed_keys
		fast_forward:    r.preview.fast_forward
		table_stats:     stats
		conflict_rows:   rows
		resolution:      resolution
	}
}

// merge 把 theirs 合入 ours；所有冲突按 keep（ours/theirs）解决。
fn (mut d Demo) merge(ours string, theirs string, act string, author string, message string, keep string) !string {
	result := d.db.merge_branches(ours, theirs, d.cfg)!
	strategy := if keep == 'theirs' {
		storage.ConflictResolutionStrategy.theirs
	} else {
		storage.ConflictResolutionStrategy.ours
	}
	mut resolutions := []storage.ConflictResolution{}
	for c in result.conflicts {
		resolutions << storage.ConflictResolution{
			key:      c.key.clone()
			strategy: strategy
		}
	}
	_ = d.db.merge_branch_into(ours, theirs, resolutions, d.cfg, d.meta(author, message))!
	return d.record(ours, act, theirs)
}

// revert 用目标 commit 的整棵树在 branch 上生成一个新 commit（回滚本身也是 commit）。
fn (mut d Demo) revert(branch string, target_cid string, act string, author string, message string) !string {
	d.tmp_seq++
	tmp := '_revert_src_${d.tmp_seq}'
	_ = d.db.create_branch(tmp, target_cid)!
	tree := d.db.tree_at_branch(tmp)!
	_ = d.db.commit_to_branch(branch, tree, d.meta(author, message))!
	return d.record(branch, act, '')
}

fn (mut d Demo) rows(branch string, table string) ![]map[string]string {
	spec := d.db.table_spec(table)!
	session := d.db.open_session(branch)!
	rows := session.scan_table(mut d.db, table, 1000) or { []storage.TypedSchemaRow{} }
	mut out := []map[string]string{}
	for row in rows {
		mut m := map[string]string{}
		for column in spec.table.columns {
			if !row.data.has(column.name) {
				continue
			}
			value := row.data.get(column.name) or { continue }
			m[column.name] = render_value(value)
		}
		out << m
	}
	return out
}

fn (mut d Demo) snapshot(branch string) !ExportSnapshot {
	return ExportSnapshot{
		contracts:        d.rows(branch, 'contracts')!
		field_provenance: d.rows(branch, 'field_provenance')!
		review_checks:    d.rows(branch, 'review_checks')!
	}
}

struct ActSpec {
	id           string
	title        string
	takeaway     string
	narration    string
	branch       string
	commit_cid   string
	baseline_act string
	focus        []string
	commands     []string
}

fn (mut d Demo) act(spec ActSpec, report ExportMergeReport, has_report bool) ! {
	d.acts << ExportAct{
		id:               spec.id
		title:            spec.title
		takeaway:         spec.takeaway
		narration:        spec.narration
		branch:           spec.branch
		commit_cid:       spec.commit_cid
		baseline_act:     spec.baseline_act
		focus:            spec.focus
		commands:         spec.commands
		snapshot:         d.snapshot(spec.branch)!
		has_merge_report: has_report
		merge_report:     report
	}
}

// ---------- the 7 acts ----------

const extract_branch = 'agent/extract-1043'
const rerun_branch = 'agent/re-extract-v2'

fn seed_contracts() []Contract {
	return [
		ct('C-1039', 'Northwind Traders 有限公司', '2025-07-01', '到期终止，不自动续约', '12 个月服务费', 360, 'approved'),
		ct('C-1040', 'Globex 科技', '2025-10-15', '自动续约，提前 30 天通知', '合同总额', 520, 'approved'),
		ct('C-1041', 'Initech Software', '2026/03/01', '到期终止', '200 万元封顶', 150, 'approved'),
		ct('C-1042', 'ACME Robotics Ltd.', '2026-04-01', '自动续约，提前 60 天通知', '12 个月已付或应付费用', 1200, 'approved'),
	]
}

fn run(out_dir string, store_dir string) ! {
	os.rmdir_all(store_dir) or {}
	os.mkdir_all(store_dir)!
	mut d := Demo{
		db:    storage.PersistentDatabase.init(store_dir, 'main')!
		cfg:   storage.ChunkConfig.default()
		clock: base_timestamp
	}
	defer {
		d.db.close() or {}
	}
	d.db.register_table(contracts_spec()!)!
	d.db.register_table(provenance_spec()!)!
	d.db.register_table(checks_spec()!)!

	// ① 基线：main 上有 4 份已审核合同
	_ = d.write('main', 'a1', 'system', 'init: import 4 reviewed contracts', seed_contracts(),
		[]Provenance{}, map[string]storage.TypedRowData{})!
	c1 := d.record('main', 'a1', '')!
	d.act(ActSpec{
		id:           'a1'
		title:        '基线：可信的主数据'
		takeaway:     'main 上是 4 份人工审核过的合同'
		narration:    'contracts 表里的每一行都已审核。接下来 AI 要往这张表里写数据。'
		branch:       'main'
		commit_cid:   c1
		baseline_act: ''
		commands:     ['pollydb log --oneline main']
	}, ExportMergeReport{}, false)!

	// ② Agent 开 PR：在分支上写入 C-1043
	_ = d.db.create_branch(extract_branch, c1)!
	main_root := d.db.root_cid_at_branch('main')!
	model1 := 'contract-extractor-v1'
	ai_1043 := ct('C-1043', 'Umbrella Logistics Co.', '2026-12-01', '自动续约，提前 30 天通知', '12 个月服务费', 800, 'pending_review')
	prov_1043 := [
		pv('C-1043', 'counterparty', ai_1043.counterparty, 'C-1043 §1', 96, model1, 'p-2026.11', 'ai', 'ai-extractor', main_root),
		pv('C-1043', 'effective_date', ai_1043.effective_date, 'C-1043 §2.1', 93, model1, 'p-2026.11', 'ai', 'ai-extractor', main_root),
		pv('C-1043', 'amount', ai_1043.amount.str(), 'C-1043 §5.3', 91, model1, 'p-2026.11', 'ai', 'ai-extractor', main_root),
		pv('C-1043', 'renewal', ai_1043.renewal, 'C-1043 §8.2', 68, model1, 'p-2026.11', 'ai', 'ai-extractor', main_root),
		pv('C-1043', 'liability_cap', ai_1043.liability_cap, 'C-1043 §11.4', 74, model1, 'p-2026.11', 'ai', 'ai-extractor', main_root),
	]
	c2 := d.write(extract_branch, 'a2', 'ai-extractor', 'extract: C-1043 by contract-extractor-v1',
		[ai_1043], prov_1043, map[string]storage.TypedRowData{})!
	d.act(ActSpec{
		id:           'a2'
		title:        'Agent 开 PR'
		takeaway:     'AI 不直接动主库'
		narration:    '新合同 C-1043 到了。抽取 agent 在 ${extract_branch} 分支上写入新行，每个字段都带置信度和原文出处。main 不受影响。'
		branch:       extract_branch
		commit_cid:   c2
		baseline_act: 'a1'
		focus:        ['C-1043']
		commands:     ['pollydb branch ${extract_branch}', 'pollydb commit -m "extract: C-1043 by contract-extractor-v1"']
	}, ExportMergeReport{}, false)!

	// ③ 审阅 PR（无新 commit，聚焦溯源）
	report3 := d.report('main', extract_branch, '')!
	d.act(ActSpec{
		id:           'a3'
		title:        '审阅 PR：每个值都能溯源'
		takeaway:     '每个值都能追溯到原文'
		narration:    '按字段看 diff，点任意字段可以看到原文段落、模型和置信度。续约条款只有 68 分，责任上限 74 分。'
		branch:       extract_branch
		commit_cid:   c2
		baseline_act: 'a1'
		focus:        ['C-1043.renewal', 'C-1043.liability_cap']
		commands:     ['pollydb merge-preview main ${extract_branch}']
	}, report3, true)!

	// ④ 策略检查
	mut checks := map[string]storage.TypedRowData{}
	for p in prov_1043 {
		result := if p.confidence >= 90 { 'pass' } else { 'block' }
		checks[p.id()] = check_row(p.doc_id, p.field, p.confidence, result, 'policy-bot')
	}
	c4 := d.write(extract_branch, 'a4', 'policy-bot', 'check: confidence policy (2 blocked)',
		[]Contract{}, []Provenance{}, checks)!
	d.act(ActSpec{
		id:           'a4'
		title:        '策略检查：像 CI 一样把关'
		takeaway:     '低置信度字段不能直接合并'
		narration:    'policy-bot 按 confidence >= 90 规则检查：3 个字段通过，续约条款和责任上限被拦下。检查结果本身也写成一个 commit。'
		branch:       extract_branch
		commit_cid:   c4
		baseline_act: 'a1'
		focus:        ['C-1043.renewal', 'C-1043.liability_cap']
		commands:     ['pollydb commit -m "check: confidence policy (2 blocked)"']
	}, ExportMergeReport{}, false)!

	// ⑤ 人工修正 + 合并
	ext_root := d.db.root_cid_at_branch(extract_branch)!
	fixed_1043 := Contract{
		...ai_1043
		renewal: '自动续约，提前 60 天书面通知'
		status:  'approved'
	}
	human_prov := [
		pv('C-1043', 'renewal', fixed_1043.renewal, 'C-1043 §8.2', 100, '', '', 'human', 'reviewer-legal', ext_root),
		pv('C-1043', 'liability_cap', fixed_1043.liability_cap, 'C-1043 §11.4', 100, '', '', 'human', 'reviewer-legal', ext_root),
	]
	mut resolved := map[string]storage.TypedRowData{}
	resolved['C-1043/renewal'] = check_row('C-1043', 'renewal', 100, 'resolved', 'reviewer-legal')
	resolved['C-1043/liability_cap'] = check_row('C-1043', 'liability_cap', 100, 'resolved', 'reviewer-legal')
	_ = d.write(extract_branch, 'a5', 'reviewer-legal', 'fix: C-1043 renewal 30→60 days (§8.2)',
		[fixed_1043], human_prov, resolved)!
	c5 := d.merge('main', extract_branch, 'a5', 'reviewer-legal', 'merge: ${extract_branch} → main',
		'theirs')!
	d.act(ActSpec{
		id:           'a5'
		title:        '人工修正，合并进 main'
		takeaway:     '字段归属清楚：哪个是 AI 写的，哪个是人改的'
		narration:    '法务对照 §8.2 把续约通知期从 30 天改成 60 天，确认责任上限无误，然后合并到 main。这两个字段的归属从 ai 变成 human。'
		branch:       'main'
		commit_cid:   c5
		baseline_act: 'a1'
		focus:        ['C-1043.renewal']
		commands:     ['pollydb commit -m "fix: C-1043 renewal 30→60 days (§8.2)"', 'pollydb merge ${extract_branch}']
	}, ExportMergeReport{}, false)!

	// ⑥ 模型升级重跑：批处理基于抽取时的快照（c2）启动
	_ = d.db.create_branch(rerun_branch, c2)!
	rerun_root := d.db.root_cid_at_branch(rerun_branch)!
	model2 := 'contract-extractor-v2'
	seeds := seed_contracts()
	v2 := [
		Contract{
			...seeds[0]
			liability_cap: '12 个月已付服务费'
		},
		Contract{
			...seeds[1]
			renewal: '自动续约（每年），提前 30 天书面通知'
		},
		Contract{
			...seeds[2]
			counterparty:   'Initech 软件有限公司'
			effective_date: '2026-03-01'
		},
		Contract{
			...seeds[3]
			amount:        120
			liability_cap: '12 个月已付或应付服务费'
		},
		Contract{
			...ai_1043
			renewal: '自动续约，提前 30 天书面通知'
		},
	]
	v2_prov := [
		pv('C-1039', 'liability_cap', v2[0].liability_cap, 'C-1039 §9.1', 92, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1040', 'renewal', v2[1].renewal, 'C-1040 §7', 94, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1041', 'counterparty', v2[2].counterparty, 'C-1041 §1', 95, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1041', 'effective_date', v2[2].effective_date, 'C-1041 §2', 98, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1042', 'amount', v2[3].amount.str(), 'C-1042 §5.1', 93, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1042', 'liability_cap', v2[3].liability_cap, 'C-1042 §10.2', 92, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
		pv('C-1043', 'renewal', v2[4].renewal, 'C-1043 §8.2', 81, model2, 'p-2026.12', 'ai', 'ai-extractor', rerun_root),
	]
	_ = d.write(rerun_branch, 'a6', 'ai-extractor', 're-extract: 5 contracts by contract-extractor-v2',
		v2, v2_prov, map[string]storage.TypedRowData{})!
	report6 := d.report('main', rerun_branch, 'ours: 冲突字段保留人工修正，其余变更合入')!
	c6 := d.merge('main', rerun_branch, 'a6', 'reviewer-legal', 'merge: ${rerun_branch} → main (keep human fixes)',
		'ours')!
	d.act(ActSpec{
		id:           'a6'
		title:        '模型升级重跑'
		takeaway:     'AI 覆盖人工修正会被拦住'
		narration:    '新模型基于抽取时的快照重跑 5 份合同，改了 7 个字段。其中 C-1043 的续约条款又改回 30 天，和法务的修正冲突。merge-preview 把它标成冲突，审阅人选择保留人工值，其余变更合入。'
		branch:       'main'
		commit_cid:   c6
		baseline_act: 'a5'
		focus:        ['C-1043.renewal']
		commands:     ['pollydb branch ${rerun_branch} ${c2[..8]}', 'pollydb merge-report main ${rerun_branch}',
			'pollydb merge ${rerun_branch} --resolve ours']
	}, report6, true)!

	// ⑦ 回滚：C-1042 金额被 v2 写错（1200 → 120）
	c7 := d.revert('main', c5, 'a7', 'reviewer-finance', 'revert: undo ${rerun_branch} batch (C-1042 amount unit error)')!
	d.act(ActSpec{
		id:           'a7'
		title:        '一键回滚'
		takeaway:     '出错能撤回，审计链不断'
		narration:    '财务发现 C-1042 的金额被 v2 写成 120 万，原文是 1,200 万。直接把 main 回滚到合并前的快照。回滚本身也是一个 commit。'
		branch:       'main'
		commit_cid:   c7
		baseline_act: 'a6'
		focus:        ['C-1042.amount']
		commands:     ['pollydb revert ${c6[..8]}']
	}, ExportMergeReport{}, false)!

	export := DemoExport{
		title:        'PollyDB · AI 写入 PR'
		tagline:      'Agent 写数据，人来 review。'
		generated_by: 'cmd/ai_pr_demo (pollydb engine)'
		store_root:   store_dir
		acts:         d.acts
		commits:      d.commits
		source_docs:  source_docs()
	}
	payload := json2.encode(export, prettify: true, indent_string: '  ', time_as_unix: true)
	os.mkdir_all(out_dir)!
	os.write_file(os.join_path(out_dir, 'demo-data.json'), payload)!
	os.write_file(os.join_path(out_dir, 'demo-data.js'), 'window.AI_PR_DEMO = ${payload};\n')!
	println('wrote ${d.commits.len} commits, ${d.acts.len} acts -> ${out_dir}')
}

fn source_docs() []ExportDoc {
	return [
		doc('C-1043', 'Umbrella Logistics 物流服务合同', [
			para('§1', '乙方：Umbrella Logistics Co.（以下简称"乙方"）。'),
			para('§2.1', '本合同自 2026 年 12 月 1 日起生效。'),
			para('§5.3', '合同总金额为人民币 800 万元（含税）。'),
			para('§8.2', '本合同期满后自动续约一年。任何一方如不续约，应在期满前六十（60）日书面通知对方。（草案第 3 版中的 30 日通知期已作废。）'),
			para('§11.4', '任何一方的累计赔偿责任，以本合同项下 12 个月内已付或应付的服务费为上限。'),
		]),
		doc('C-1039', 'Northwind Traders 采购合同', [
			para('§9.1', '供方累计责任以需方在过去 12 个月内已实际支付的服务费为限。'),
		]),
		doc('C-1040', 'Globex 科技软件许可合同', [
			para('§7', '本合同每年自动续期，除非一方于到期前 30 日以书面形式通知不续期。'),
		]),
		doc('C-1041', 'Initech 软件实施合同', [
			para('§1', '乙方：Initech 软件有限公司。'),
			para('§2', '生效日期：2026 年 3 月 1 日。'),
		]),
		doc('C-1042', 'ACME Robotics 设备与服务合同', [
			para('§5.1', '合同总金额为人民币壹仟贰佰万元整（¥12,000,000.00）。'),
			para('§10.2', '赔偿责任上限为 12 个月内已付或应付的服务费。'),
		]),
	]
}

fn arg_value(args []string, name string, fallback string) string {
	for i, a in args {
		if a == name && i + 1 < args.len {
			return args[i + 1]
		}
	}
	return fallback
}

fn main() {
	out_dir := arg_value(os.args, '--out', os.join_path('demo', 'ai-write-pr'))
	store_dir := arg_value(os.args, '--store', os.join_path(os.vtmp_dir(), 'pollytree-ai-write-pr-demo'))
	run(out_dir, store_dir) or {
		eprintln('ai_pr_demo failed: ${err}')
		exit(1)
	}
}
