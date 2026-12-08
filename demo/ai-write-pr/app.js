/* PollyDB · AI 写入 PR demo —— 回放 cmd/ai_pr_demo 导出的引擎数据 */
(function () {
  const DATA = window.AI_PR_DEMO;
  if (!DATA) {
    document.body.innerHTML = '<p style="padding:40px">缺少 demo-data.js，请先运行 <code>v run ./cmd/ai_pr_demo</code>。</p>';
    return;
  }

  const FIELDS = [
    { key: "counterparty", label: "合同对方" },
    { key: "effective_date", label: "生效日期" },
    { key: "renewal", label: "续约条款" },
    { key: "liability_cap", label: "责任上限" },
    { key: "amount", label: "金额（万元）" },
    { key: "status", label: "状态" },
  ];
  const FIELD_LABEL = Object.fromEntries(FIELDS.map(f => [f.key, f.label]));
  const NUMS = ["①", "②", "③", "④", "⑤", "⑥", "⑦", "⑧", "⑨"];
  const CLIMAX = "a6";

  const acts = DATA.acts;
  const commits = DATA.commits;
  const docs = Object.fromEntries((DATA.source_docs || []).map(d => [d.doc_id, d]));
  const actIndex = Object.fromEntries(acts.map((a, i) => [a.id, i]));
  let cur = 0;
  let selected = null; // "C-1043.renewal"
  let playTimer = null;
  let resolution = "ours";
  let manualValue = "";

  const $ = id => document.getElementById(id);
  const esc = v => String(v ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
  const short = cid => (cid || "").slice(0, 7);
  const fmtTime = ts => {
    if (!ts) return "—";
    const d = new Date(ts * 1000);
    const p = n => String(n).padStart(2, "0");
    return `${d.getMonth() + 1}/${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
  };

  if ((DATA.generated_by || "").includes("placeholder")) $("placeholderBanner").classList.remove("hidden");
  $("demoTitle").textContent = DATA.title || "PollyDB · AI 写入 PR";
  $("demoTagline").textContent = DATA.tagline || "";

  /* ---------- snapshot helpers ---------- */
  function index(rows, key) {
    const m = {};
    (rows || []).forEach(r => { m[r[key]] = r; });
    return m;
  }
  function view(act) {
    const s = act.snapshot || {};
    return {
      contracts: index(s.contracts, "doc_id"),
      prov: index(s.field_provenance, "prov_id"),
      checks: index(s.review_checks, "check_id"),
    };
  }
  function baselineOf(act) {
    const i = actIndex[act.baseline_act];
    return i === undefined ? null : view(acts[i]);
  }

  /* ---------- stepper ---------- */
  function renderStepper() {
    $("stepper").innerHTML = acts.map((a, i) => {
      const cls = ["step", i === cur ? "active" : "", i < cur ? "done" : "", a.id === CLIMAX ? "climax" : ""].join(" ");
      return `<button class="${cls}" data-i="${i}">${NUMS[i]} ${esc(a.title.split("：")[0])}</button>`;
    }).join("");
    $("stepper").querySelectorAll(".step").forEach(b => b.addEventListener("click", () => jumpTo(+b.dataset.i)));
    $("prevBtn").disabled = cur === 0;
    $("nextBtn").disabled = cur === acts.length - 1;
  }

  /* ---------- intro + PR bar ---------- */
  function renderIntro(act) {
    $("actNum").textContent = NUMS[cur];
    $("actTitle").textContent = act.title;
    $("actNarration").textContent = act.narration || "";
    $("actTakeaway").textContent = act.takeaway || "";
  }

  function renderPrBar(act, v, base) {
    const isMain = act.branch === "main";
    const changes = countChanges(v, base);
    const checks = Object.values(v.checks);
    const blocked = checks.filter(c => c.result === "block").length;
    const passed = checks.filter(c => c.result === "pass" || c.result === "resolved").length;
    const rep = act.has_merge_report ? act.merge_report : null;
    let parts = [];
    if (isMain) {
      parts.push(`<span class="branch main">main</span>`);
      parts.push(`<span class="pill info">HEAD ${short(act.commit_cid)}</span>`);
    } else {
      parts.push(`<span class="branch">${esc(act.branch)}</span><span class="muted">→</span><span class="branch main">main</span>`);
    }
    parts.push(`<span class="pill info">${changes} 个字段变更</span>`);
    if (checks.length) {
      parts.push(blocked
        ? `<span class="pill bad">checks ✗ ${blocked} blocked · ${passed} passed</span>`
        : `<span class="pill ok">checks ✓ ${passed} passed</span>`);
    }
    if (rep && rep.theirs_branch) {
      parts.push(rep.conflicts
        ? `<span class="pill bad">merge-report：${rep.conflicts} 个冲突 key · ${rep.changed_keys} 个变更 key</span>`
        : `<span class="pill ok">merge-preview：无冲突${rep.fast_forward ? " · 可 fast-forward" : ""}</span>`);
    }
    $("prBar").innerHTML = parts.join("");
  }

  function countChanges(v, base) {
    if (!base) return 0;
    let n = 0;
    const ids = new Set([...Object.keys(v.contracts), ...Object.keys(base.contracts)]);
    ids.forEach(id => {
      FIELDS.forEach(f => {
        const a = (base.contracts[id] || {})[f.key];
        const b = (v.contracts[id] || {})[f.key];
        if (a !== b) n++;
      });
    });
    return n;
  }

  /* ---------- graph ---------- */
  function renderGraph(act) {
    const lanes = {};
    commits.forEach(c => { if (!(c.branch in lanes)) lanes[c.branch] = c.branch === "main" ? 0 : Object.keys(lanes).length + (lanes.main === undefined ? 1 : 0); });
    lanes.main = 0;
    let next = 1;
    Object.keys(lanes).forEach(b => { if (b !== "main") lanes[b] = next++; });
    const colors = ["#4fd18b", "#b48cff", "#7c9cff", "#ffc857"];
    const laneX = l => 12 + l * 18;
    const rowH = 46;
    const curCid = act.commit_cid;
    const curActIdx = cur;
    const pos = {};
    commits.forEach((c, i) => { pos[c.cid] = { x: laneX(lanes[c.branch]), y: i * rowH + rowH / 2, lane: lanes[c.branch] }; });
    const width = laneX(Math.max(...Object.values(lanes))) + 14;
    const height = commits.length * rowH;
    let lines = "";
    commits.forEach(c => {
      const p = pos[c.cid];
      const visible = actIndex[c.act] <= curActIdx;
      const op = visible ? 1 : 0.18;
      (c.parent_cids || []).forEach(pc => {
        const q = pos[pc];
        if (!q) return;
        lines += `<path d="M${q.x},${q.y} C${q.x},${(q.y + p.y) / 2} ${p.x},${(q.y + p.y) / 2} ${p.x},${p.y}" stroke="${colors[p.lane % 4]}" stroke-width="2" fill="none" opacity="${op}"/>`;
      });
      if (!(c.parent_cids || []).length && c.branch !== "main") {
        // 分支起点：连到 fork 来源（branch 创建时的 commit 不在 parent 里时）
      }
      if (c.merged_from) {
        const src = [...commits].slice(0, commits.indexOf(c)).reverse().find(x => x.branch === c.merged_from);
        if (src) {
          const q = pos[src.cid];
          lines += `<path d="M${q.x},${q.y} C${q.x},${(q.y + p.y) / 2} ${p.x},${(q.y + p.y) / 2} ${p.x},${p.y}" stroke="${colors[q.lane % 4]}" stroke-width="2" stroke-dasharray="4 3" fill="none" opacity="${op}"/>`;
        }
      }
    });
    // fork edges: 分支的第一个 commit 连到它的 parent（parent 在别的 lane 上）已由 parent_cids 覆盖
    let dots = "";
    commits.forEach(c => {
      const p = pos[c.cid];
      const visible = actIndex[c.act] <= curActIdx;
      const isCur = c.cid === curCid;
      dots += `<circle cx="${p.x}" cy="${p.y}" r="${isCur ? 7 : 5}" fill="${isCur ? "#fff" : colors[p.lane % 4]}" stroke="${colors[p.lane % 4]}" stroke-width="2" opacity="${visible ? 1 : 0.18}"/>`;
    });
    const svg = `<svg width="${width}" height="${height}">${lines}${dots}</svg>`;
    const rows = commits.map(c => {
      const visible = actIndex[c.act] <= curActIdx;
      const cls = ["graph-row", visible ? "" : "future", c.cid === curCid ? "current" : ""].join(" ");
      return `<div class="${cls}" title="${esc(c.message)}"><div class="g-meta"><div class="g-msg">${esc(c.message)}</div><div class="g-sub">${short(c.cid)} · ${esc(c.author)} · ${fmtTime(c.timestamp)}</div></div></div>`;
    }).join("");
    $("graph").innerHTML = `<div style="display:flex;gap:8px"><div>${svg}</div><div style="min-width:0">${rows}</div></div>`;
  }

  /* ---------- diff table ---------- */
  function renderDiff(act, v, base) {
    const focus = new Set(act.focus || []);
    const ids = [...new Set([...Object.keys(base ? base.contracts : {}), ...Object.keys(v.contracts)])].sort();
    const head = `<tr><th>doc_id</th>${FIELDS.map(f => `<th>${f.label}</th>`).join("")}</tr>`;
    const body = ids.map(id => {
      const row = v.contracts[id];
      const old = base ? base.contracts[id] : null;
      const added = base && !old && row;
      const cells = FIELDS.map(f => {
        const key = `${id}.${f.key}`;
        const nv = row ? row[f.key] : "";
        const ov = old ? old[f.key] : undefined;
        const changed = base && old && ov !== nv;
        const prov = v.prov[`${id}/${f.key}`];
        const check = v.checks[`${id}/${f.key}`];
        const cls = ["cell"];
        if ((changed || added) && prov) cls.push(prov.author_kind === "human" ? "human" : "ai");
        else if (prov && prov.author_kind === "human" && focus.has(key)) cls.push("human");
        if (check && check.result === "block") cls.push("blocked");
        if (focus.has(key) || focus.has(id)) cls.push("focus");
        if (selected === key) cls.push("selected");
        let tags = "";
        if (prov && prov.author_kind === "ai") {
          const c = +prov.confidence;
          tags += `<span class="tag ${c < 80 ? "conf-low" : "conf-ok"}">${c}</span>`;
        }
        if (prov && prov.author_kind === "human") tags += `<span class="tag resolved">human</span>`;
        if (check) tags += `<span class="tag ${check.result}">${check.result}</span>`;
        return `<td><div class="${cls.join(" ")}" data-key="${key}">${changed ? `<span class="old">${esc(ov)}</span>` : ""}${esc(nv)}${tags ? `<div class="tags">${tags}</div>` : ""}</div></td>`;
      }).join("");
      return `<tr class="${added ? "added" : ""}"><td>${esc(id)}</td>${cells}</tr>`;
    }).join("");
    $("diffTable").innerHTML = `<table class="diff">${head}${body}</table>`;
    $("diffTable").querySelectorAll(".cell").forEach(el => el.addEventListener("click", () => { selected = el.dataset.key; render(); }));
  }

  /* ---------- conflicts ---------- */
  function parseRow(s) {
    const out = {};
    (s || "").split(/, (?=[a-z_][a-z_0-9]*=)/).forEach(part => {
      const i = part.indexOf("=");
      if (i > 0) out[part.slice(0, i)] = part.slice(i + 1);
    });
    return out;
  }

  function conflictField(act) {
    const conflicts = act.merge_report?.conflict_rows || [];
    for (const focus of act.focus || []) {
      const [id, field] = focus.split(".");
      if (!FIELD_LABEL[field]) continue;
      const row = conflicts.find(c => c.table_name === "contracts" && parseRow(c.ours_row).pk === id);
      if (!row) continue;
      const ours = parseRow(row.ours_row)[field];
      const theirs = parseRow(row.theirs_row)[field];
      const provId = `${id}/${field}`;
      const provenance = conflicts.find(c => c.table_name === "field_provenance" && parseRow(c.theirs_row).pk === provId);
      if (ours !== undefined && theirs !== undefined && ours !== theirs && provenance) {
        return { id, field, provId, ours, theirs, ai: parseRow(provenance.theirs_row) };
      }
    }
    return null;
  }

  function applyResolutionPreview(view, field) {
    if (!field || resolution === "ours") return;
    const { id, field: key, provId } = field;
    const value = resolution === "theirs" ? field.theirs : manualValue;
    view.contracts[id] = { ...view.contracts[id], [key]: value };
    view.prov[provId] = resolution === "theirs" ? field.ai : {
      ...view.prov[provId], author: "手动预览", author_kind: "human", value,
      confidence: null, model: "", derived_from_root_hash: "",
    };
    delete view.checks[provId];
  }

  function renderConflicts(act, field) {
    const rep = act.has_merge_report ? act.merge_report : null;
    if (!rep || !rep.conflicts) { $("conflictPanel").innerHTML = ""; return; }
    const blocks = (rep.conflict_rows || []).map(c => {
      const b = parseRow(c.base_row), o = parseRow(c.ours_row), t = parseRow(c.theirs_row);
      const keys = Object.keys({ ...o, ...t }).filter(k => k !== "pk" && o[k] !== t[k]);
      const grid = keys.map(k => `
        <div class="h">${esc(FIELD_LABEL[k] || k)}</div>
        <div class="v">${esc(b[k])}</div>
        <div class="v ours">${esc(o[k])}</div>
        <div class="v theirs">${esc(t[k])}</div>`).join("");
      return `<div class="muted" style="font-size:12px;margin:8px 0 4px;font-family:var(--mono)">${esc(c.table_name)} · ${esc(o.pk || c.key)}</div>
        <div class="conflict-scroll" role="region" tabindex="0" aria-label="${esc(c.table_name)} 冲突对照"><div class="conflict-grid"><div class="h"></div><div class="h">base（AI v1 快照）</div><div class="h">ours（main · 人工）</div><div class="h">theirs（${esc(rep.theirs_branch)}）</div>${grid}</div></div>`;
    }).join("");
    const stats = (rep.table_stats || []).map(s => `${s.table_name}: ${s.row_changes} changes, ${s.conflict_changes} conflicts`).join("   ");
    const choices = Object.entries({ ours: "保留人工", theirs: "采用 AI", manual: "手动填写" });
    const preview = field && {
      ours: field.ours, theirs: field.theirs, manual: manualValue,
    }[resolution];
    $("conflictPanel").innerHTML = `<div class="conflict">
      <h3>⚠ ${rep.conflicts} 个冲突：AI 重跑会覆盖人工修正</h3>
      ${blocks}
      ${field ? `<div class="resolution-preview">
        <div class="resolve" role="group" aria-label="${esc(FIELD_LABEL[field.field])}冲突预览">
          ${choices.map(([key, label]) => `<button type="button" class="btn" data-resolution="${key}" aria-pressed="${resolution === key}">${label}</button>`).join("")}
        </div>
        <form class="resolve-form" hidden>
          <label for="manualResolution">新的${esc(FIELD_LABEL[field.field])}</label>
          <input id="manualResolution" name="value" value="${esc(preview)}" required>
          <button type="submit" class="btn">应用预览</button>
        </form>
        <div class="preview-result" role="status">预览 · ${esc(field.id)} · ${esc(FIELD_LABEL[field.field])}：${esc(preview)}</div>
      </div>` : ""}
      <div class="report-stats">已录制的合并结果：${esc(rep.resolution)}</div>
      <div class="report-stats">base ${short(rep.base_commit_cid)} · ${stats}</div>
    </div>`;
    if (!field) return;
    const panel = $("conflictPanel");
    const form = panel.querySelector(".resolve-form");
    const input = form.elements.value;
    panel.querySelectorAll("[data-resolution]").forEach(button => {
      button.addEventListener("click", () => {
        stopAutoplay();
        if (button.dataset.resolution === "manual") {
          form.hidden = false;
          input.focus();
          input.select();
          return;
        }
        selectResolution(button.dataset.resolution, field);
      });
    });
    input.addEventListener("input", () => input.setCustomValidity(""));
    form.addEventListener("submit", event => {
      event.preventDefault();
      const value = input.value.trim();
      if (!value) {
        input.setCustomValidity("请输入预览值。");
        input.reportValidity();
        return;
      }
      manualValue = value;
      selectResolution("manual", field);
    });
  }

  function selectResolution(choice, field) {
    resolution = choice;
    selected = `${field.id}.${field.field}`;
    render();
    $("conflictPanel").querySelector(`[data-resolution="${choice}"]`).focus({ preventScroll: true });
  }

  /* ---------- evidence ---------- */
  function renderEvidence(act, v) {
    if (!selected) {
      $("evidence").innerHTML = `<div class="muted">点击表格里的字段查看来源。</div>`;
      return;
    }
    const [id, field] = selected.split(".");
    const row = v.contracts[id] || {};
    const prov = v.prov[`${id}/${field}`];
    const check = v.checks[`${id}/${field}`];
    let html = `<div class="ev-field">${esc(id)} · ${esc(FIELD_LABEL[field] || field)}</div><div class="ev-value">${esc(row[field])}</div>`;
    if (prov) {
      html += `<div class="kv">
        <div class="k">作者</div><div class="v">${esc(prov.author)} <span class="chip ${prov.author_kind === "human" ? "human" : "ai"}">${esc(prov.author_kind)}</span></div>
        <div class="k">置信度</div><div class="v">${esc(prov.confidence ?? "—")}</div>
        ${prov.model ? `<div class="k">模型</div><div class="v">${esc(prov.model)} · ${esc(prov.prompt_version)}</div>` : ""}
        <div class="k">来源</div><div class="v">${esc(prov.source_ref)}</div>
        ${prov.derived_from_root_hash ? `<div class="k">读取快照</div><div class="v">root ${short(prov.derived_from_root_hash)}</div>` : ""}
        ${check ? `<div class="k">策略检查</div><div class="v">${esc(check.rule)} → ${esc(check.result)}</div>` : ""}
      </div>`;
    } else {
      html += `<div class="kv"><div class="k">来源</div><div class="v">历史人工录入（无 AI 溯源记录）</div></div>`;
    }
    const doc = docs[id];
    if (doc) {
      const anchor = prov ? prov.source_ref.split(" ").pop() : "";
      html += `<div class="doc"><div class="doc-title">原文 · ${esc(doc.title)}</div>${doc.paragraphs.map(p =>
        `<div class="para ${p.anchor === anchor ? "hit" : ""}"><b>${esc(p.anchor)}</b>${esc(p.text)}</div>`).join("")}</div>`;
    }
    $("evidence").innerHTML = html;
  }

  /* ---------- terminal ---------- */
  function renderTerminal(act) {
    const lines = [];
    (act.commands || []).forEach(c => lines.push(`<span class="p">$ ${esc(c)}</span>`));
    const c = commits.find(x => x.cid === act.commit_cid);
    if (c) lines.push(`[${esc(c.branch)} ${short(c.cid)}] ${esc(c.message)}\n  author: ${esc(c.author)} · root ${short(c.root_cid)} · ${fmtTime(c.timestamp)}`);
    const rep = act.has_merge_report ? act.merge_report : null;
    if (rep && rep.theirs_branch) {
      lines.push(`merge ${esc(rep.ours_branch)} ← ${esc(rep.theirs_branch)}  base=${short(rep.base_commit_cid)}  changed_keys=${rep.changed_keys}  fast_forward=${rep.fast_forward}`);
      (rep.table_stats || []).forEach(s => lines.push(`  ${esc(s.table_name)}: rows=${s.row_changes} conflicts=${s.conflict_changes}`));
      lines.push(rep.conflicts ? `<span class="bad">CONFLICT ${rep.conflicts} key(s)</span>` : `<span class="ok">no conflicts</span>`);
      (rep.conflict_rows || []).forEach(r => lines.push(`<span class="hl">  ! ${esc(r.key)}</span>`));
    }
    $("terminal").innerHTML = lines.join("\n");
  }

  /* ---------- main ---------- */
  function render() {
    const act = acts[cur];
    const v = view(act);
    const base = baselineOf(act);
    const conflict = conflictField(act);
    applyResolutionPreview(v, conflict);
    renderStepper();
    renderIntro(act);
    renderPrBar(act, v, base);
    renderGraph(act);
    renderDiff(act, v, base);
    renderConflicts(act, conflict);
    renderEvidence(act, v);
    renderTerminal(act);
  }

  function go(i) {
    const next = Math.max(0, Math.min(acts.length - 1, i));
    if (next !== cur) {
      resolution = "ours";
      manualValue = "";
    }
    cur = next;
    const f = (acts[cur].focus || []).find(x => x.includes("."));
    if (f) selected = f;
    render();
  }

  function stopAutoplay() {
    clearTimeout(playTimer);
    playTimer = null;
    $("playBtn").textContent = "▶ 自动演示";
  }

  function playAct(index) {
    go(index);
    playTimer = setTimeout(() => {
      if (index + 1 < acts.length) playAct(index + 1);
      else stopAutoplay();
    }, acts[index].id === CLIMAX ? 9000 : 6000);
  }

  function autoplay() {
    if (playTimer !== null) {
      stopAutoplay();
      return;
    }
    $("playBtn").textContent = "■ 停止";
    playAct(0);
  }

  function jumpTo(index) {
    stopAutoplay();
    go(index);
  }

  $("prevBtn").addEventListener("click", () => jumpTo(cur - 1));
  $("nextBtn").addEventListener("click", () => jumpTo(cur + 1));
  $("playBtn").addEventListener("click", autoplay);
  document.addEventListener("keydown", e => {
    if (e.target.closest?.("input, textarea, [contenteditable], [tabindex='0']")) return;
    if (e.key === "ArrowRight") jumpTo(cur + 1);
    if (e.key === "ArrowLeft") jumpTo(cur - 1);
  });

  go(0);
})();
