module core

import net.http
import os
import strconv
import x.json2

pub const app_version = $d('pollyapp_version', '0.1.0')
pub const app_website_url = 'https://pollydb.com'
pub const app_bullsoft_url = 'https://www.bullsoft.org'
pub const app_copyright = 'Copyright © Bullsoft.org'
pub const default_update_feed_url = 'https://pollydb.com/updates/latest.json'
pub const github_latest_release_api = 'https://api.github.com/repos/guweigang/pollydb/releases/latest'

pub enum UpdateState {
	idle
	checking
	up_to_date
	available
	error
}

pub struct UpdateCheckResult {
pub:
	state           UpdateState
	current_version string
	latest_version  string
	download_url    string
	release_notes   string
	source          string
	message         string
}

struct WebsiteUpdateFeed {
	version string
	url     string
	notes   string
}

struct GithubReleaseRecord {
	tag_name string
	html_url string
	body     string
}

pub fn normalize_version(raw string) string {
	mut s := raw.trim_space()
	if s.starts_with('v') || s.starts_with('V') {
		s = s[1..]
	}
	return s.trim_space()
}

// compare_semver compares two version strings (e.g. "0.1.0" vs "v0.2.0").
// Returns -1 if a < b, 0 if equal, 1 if a > b.
pub fn compare_semver(a string, b string) int {
	na := normalize_version(a)
	nb := normalize_version(b)
	a_core := na.all_before('-')
	b_core := nb.all_before('-')
	a_pre := if na.contains('-') { na.all_after('-') } else { '' }
	b_pre := if nb.contains('-') { nb.all_after('-') } else { '' }

	a_parts := a_core.split('.')
	b_parts := b_core.split('.')
	max_len := if a_parts.len > b_parts.len { a_parts.len } else { b_parts.len }
	for i in 0 .. max_len {
		av := if i < a_parts.len { strconv.atoi(a_parts[i]) or { 0 } } else { 0 }
		bv := if i < b_parts.len { strconv.atoi(b_parts[i]) or { 0 } } else { 0 }
		if av < bv {
			return -1
		}
		if av > bv {
			return 1
		}
	}
	// Release version > prerelease version for the same core numbers.
	if a_pre == '' && b_pre != '' {
		return 1
	}
	if a_pre != '' && b_pre == '' {
		return -1
	}
	if a_pre < b_pre {
		return -1
	}
	if a_pre > b_pre {
		return 1
	}
	return 0
}

pub fn parse_update_feed_json(raw string, current string) !UpdateCheckResult {
	feed := json2.decode[WebsiteUpdateFeed](raw.trim_space())!
	latest := normalize_version(feed.version)
	if latest == '' {
		return error('更新描述缺少 version 字段')
	}
	dl := if feed.url.trim_space() != '' { feed.url.trim_space() } else { app_website_url }
	return make_update_result(current, latest, dl, feed.notes.trim_space(), 'pollydb.com')
}

pub fn parse_github_release_json(raw string, current string) !UpdateCheckResult {
	rel := json2.decode[GithubReleaseRecord](raw.trim_space())!
	latest := normalize_version(rel.tag_name)
	if latest == '' {
		return error('GitHub Release 缺少 tag_name')
	}
	dl := if rel.html_url.trim_space() != '' { rel.html_url.trim_space() } else { app_website_url }
	return make_update_result(current, latest, dl, rel.body.trim_space(), 'GitHub Releases')
}

fn make_update_result(current string, latest string, download_url string, notes string, source string) UpdateCheckResult {
	cmp := compare_semver(current, latest)
	if cmp < 0 {
		return UpdateCheckResult{
			state:           .available
			current_version: normalize_version(current)
			latest_version:  latest
			download_url:    download_url
			release_notes:   notes
			source:          source
			message:         '发现新版本 v${latest}（当前 v${normalize_version(current)}）'
		}
	}
	return UpdateCheckResult{
		state:           .up_to_date
		current_version: normalize_version(current)
		latest_version:  latest
		download_url:    download_url
		release_notes:   notes
		source:          source
		message:         '当前已是最新版本 v${normalize_version(current)}'
	}
}

pub fn check_for_updates(current string, custom_feed_url string) UpdateCheckResult {
	cur := if current.trim_space() != '' { normalize_version(current) } else { app_version }
	primary_url := if custom_feed_url.trim_space() != '' {
		custom_feed_url.trim_space()
	} else {
		default_update_feed_url
	}

	// 1. Try primary pollydb.com JSON feed first.
	if resp := fetch_update_json(primary_url) {
		if resp.status_code == 200 {
			if parsed := parse_update_feed_json(resp.body, cur) {
				return parsed
			}
		}
	}

	// 2. Fallback to GitHub Releases API when using default feed.
	if custom_feed_url.trim_space() == '' {
		if resp := fetch_update_json(github_latest_release_api) {
			if resp.status_code == 200 {
				if parsed := parse_github_release_json(resp.body, cur) {
					return parsed
				}
			} else if resp.status_code == 404 {
				return UpdateCheckResult{
					state:           .up_to_date
					current_version: cur
					latest_version:  cur
					download_url:    app_website_url
					source:          'pollydb.com'
					message:         '当前版本 v${cur}（暂未检测到更高正式发布版本）'
				}
			}
		}
	}

	return UpdateCheckResult{
		state:           .error
		current_version: cur
		download_url:    app_website_url
		message:         '暂时无法连接到更新服务器，请检查网络或访问 pollydb.com 查看最新版本'
	}
}

fn fetch_update_json(url string) !http.Response {
	mut header := http.new_header(key: .user_agent, value: 'PollyDB/${app_version}')
	header.add(.accept, 'application/json')
	return http.fetch(http.FetchConfig{
		url:             url
		method:          .get
		header:          header
		read_timeout:    6 * 1000 * 1000 * 1000
		write_timeout:   6 * 1000 * 1000 * 1000
	})
}

pub fn open_external_url(url string) ! {
	target := url.trim_space()
	if target == '' {
		return error('URL 不能为空')
	}
	$if macos {
		mut p := os.new_process('/usr/bin/open')
		defer {
			p.close()
		}
		p.set_args([target])
		p.run()
		p.wait()
		if p.code != 0 {
			return error('无法打开浏览器')
		}
	} $else $if windows {
		cmd_exe := os.find_abs_path_of_executable('cmd.exe') or { r'C:\Windows\System32\cmd.exe' }
		mut p := os.new_process(cmd_exe)
		p.set_args(['/C', 'start', '', target])
		p.run()
		if p.err != '' {
			err_msg := p.err
			p.close()
			return error('无法打开浏览器: ${err_msg}')
		}
	} $else {
		opener := os.find_abs_path_of_executable('xdg-open') or {
			return error('未找到系统浏览器启动器，请手动访问: ${target}')
		}
		mut p := os.new_process(opener)
		p.set_args([target])
		p.run()
	}
}
