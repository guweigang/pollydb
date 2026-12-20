module core

import time
import x.json2

pub struct BranchInfo {
pub:
	name        string
	head_commit string
	is_default  bool
	is_current  bool
}

pub struct ChangeEvent {
pub:
	id          string
	database_id string
	branch      string
	operation   string
	commit_cid  string
	parent_cid  string
	author      string
	message     string
	write_count i64
	occurred_at i64
	recorded_at i64
}

pub fn valid_branch_name(name string) bool {
	trimmed := name.trim_space()
	if trimmed == '' || trimmed.len > 63 || trimmed.starts_with('/') || trimmed.ends_with('/')
		|| trimmed.contains('..') {
		return false
	}
	for ch in trimmed.bytes() {
		if !((ch >= `a` && ch <= `z`) || (ch >= `A` && ch <= `Z`) || (ch >= `0` && ch <= `9`)
			|| ch == `_` || ch == `-` || ch == `/` || ch == `.`) {
			return false
		}
	}
	return true
}

pub fn short_commit(cid string) string {
	trimmed := cid.trim_space()
	if trimmed.len <= 12 {
		return trimmed
	}
	return trimmed[..12]
}

pub fn format_unix_ns(ns i64) string {
	if ns <= 0 {
		return '-'
	}
	return time.unix_nano(ns).format_ss()
}

pub fn parse_branches_json(raw string) ![]BranchInfo {
	trimmed := raw.trim_space()
	if trimmed == '' || trimmed == '[]' {
		return []BranchInfo{}
	}
	mut items := json2.decode[[]BranchInfo](trimmed)!
	items.sort_with_compare(fn (a &BranchInfo, b &BranchInfo) int {
		if a.is_current != b.is_current {
			return if a.is_current { -1 } else { 1 }
		}
		if a.is_default != b.is_default {
			return if a.is_default { -1 } else { 1 }
		}
		if a.name < b.name {
			return -1
		}
		if a.name > b.name {
			return 1
		}
		return 0
	})
	return items
}

pub fn parse_history_json(raw string) ![]ChangeEvent {
	trimmed := raw.trim_space()
	if trimmed == '' || trimmed == '[]' {
		return []ChangeEvent{}
	}
	mut items := json2.decode[[]ChangeEvent](trimmed)!
	items.sort(a.occurred_at > b.occurred_at)
	if items.len > 30 {
		return items[..30].clone()
	}
	return items
}

pub fn list_branches(polly_bin string, inst InstanceConfig, repo_dir string) ![]BranchInfo {
	if polly_bin == '' {
		return error('未找到 polly 可执行文件')
	}
	if repo_dir.trim_space() == '' {
		return error('该数据库没有本地 PollyTree 仓库路径')
	}
	out := run_command_with_meta(polly_bin, ['--json', 'branches', repo_dir], inst.effective_meta_dir(),
		'')!
	return parse_branches_json(out)
}

pub fn create_branch(polly_bin string, inst InstanceConfig, repo_dir string, new_branch string, from_branch string) ! {
	if polly_bin == '' {
		return error('未找到 polly 可执行文件')
	}
	clean_new := new_branch.trim_space()
	if !valid_branch_name(clean_new) {
		return error('分支名不合法（支持字母、数字、_、-、/、.，不可包含空格或 ..）')
	}
	mut args := ['create-branch', repo_dir, clean_new]
	if from_branch.trim_space() != '' {
		args << from_branch.trim_space()
	}
	run_command_with_meta(polly_bin, args, inst.effective_meta_dir(), '')!
}

pub fn switch_branch(polly_bin string, inst InstanceConfig, repo_dir string, branch string) ! {
	if polly_bin == '' {
		return error('未找到 polly 可执行文件')
	}
	clean := branch.trim_space()
	if clean == '' {
		return error('请选择要切换的分支')
	}
	run_command_with_meta(polly_bin, ['switch', repo_dir, clean], inst.effective_meta_dir(),
		'')!
}

pub fn list_database_history(polly_bin string, inst InstanceConfig, database_id string) ![]ChangeEvent {
	if polly_bin == '' || database_id.trim_space() == '' {
		return []ChangeEvent{}
	}
	out := run_command_with_meta(polly_bin, ['--json', 'meta', 'history', database_id],
		inst.effective_meta_dir(), '')!
	return parse_history_json(out)
}
