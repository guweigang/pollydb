const $ = (id) => document.getElementById(id);
const yen = new Intl.NumberFormat("zh-CN", { style: "currency", currency: "CNY" });
const price = (minor) => yen.format(minor / 100);
const escape = (value) => String(value).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
let state;
let choices = {};
let busy = false;

async function request(path, body) {
  const response = await fetch(`/api/${path}`, body === undefined ? {} : {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body),
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error);
  return data;
}

function updateControls() {
  const decided = Object.keys(choices).length;
  const pending = state.conflicts.length - decided;
  $("remaining").textContent = state.release ? "已发布" : pending ? `${pending} 条待确认` : "全部已确认";
  $("progress").textContent = state.release ? "当前线上价表已更新" : `已确认 ${decided} / ${state.conflicts.length} 条冲突报价`;
  $("publish").disabled = busy || !!state.release || pending > 0;
  $("publish").textContent = state.release ? "已发布" : busy ? "处理中…" : "发布大促价";
  $("reset").disabled = busy;
  $("rows").querySelectorAll("input").forEach((input) => { input.disabled = busy; });
  for (const { sku } of state.conflicts) {
    const indicator = $(`decision-${sku}`);
    if (!indicator) continue;
    indicator.dataset.decided = String(!!choices[sku]);
    indicator.textContent = { online: "已选：保留线上价", draft: "已选：采用大促价" }[choices[sku]] || "待确认";
  }
}

function render() {
  const { conflicts, preserved, promoCount, onlineCount, base, online, proposed, release } = state;
  const clean = promoCount - conflicts.length;
  $("review").hidden = false;
  $("story").textContent = `运营提交了 ${promoCount} 条大促价。审核期间，采购因成本上涨更新了 ${onlineCount} 条线上价。`;
  $("queue-heading").textContent = release ? `${conflicts.length} 条冲突的发布结果` : "需要你决定的报价";
  $("queue-caption").textContent = release ? "以下价格已写入线上价表。" : "同一 SKU 被两边改过。每条选一个发布价。";
  $("rows").innerHTML = conflicts.map((row) => `<fieldset class="quote">
    <legend>${escape(row.name)} <code>${escape(row.sku)}</code></legend>
    ${release ? `<p class="final-price">实际发布价 <strong>${price(release.prices[row.sku])}</strong></p>` : `<p class="decision" id="decision-${escape(row.sku)}"></p>`}
    <div class="prices">
      <div class="base"><span>改价前 · 仅供参考</span><strong>${price(row.base)}</strong></div>
      ${[["online", "当前线上价", "保留线上价"], ["draft", "待发布价", "采用大促价"]].map(([key, label, action]) => release
        ? `<div class="option"><span>${key === "online" ? "发布前线上价" : "大促草稿价"}</span><strong>${price(row[key])}</strong></div>`
        : `<label class="option"><span>${label}</span><strong>${price(row[key])}</strong><span class="choice"><input type="radio" name="${escape(row.sku)}" value="${key}" ${choices[row.sku] === key ? "checked" : ""}> ${action}</span></label>`).join("")}
    </div>
  </fieldset>`).join("");
  const retained = release ? conflicts.filter((row) => release.prices[row.sku] === row.online).length : 0;
  $("metrics").innerHTML = [
    [release ? "已应用大促价" : "可直接应用大促价", release ? promoCount - retained : clean],
  ].map(([label, value], i) => `<div class="metric tone-${i}"><dt>${label}</dt><dd>${value}</dd></div>`).join("");
  $("impact-heading").textContent = `${preserved.length} 条线上调价${release ? "已保留" : "会保留"}`;
  $("risk").textContent = release
    ? "大促清单没改这些 SKU，发布没有覆盖采购的新价。"
    : "大促清单没改这些 SKU，发布后仍用下列线上价，无需确认。";
  $("preserved").innerHTML = preserved.map((row) => `<li><code>${escape(row.sku)}</code><strong>${price(release ? release.prices[row.sku] : row.online)}</strong></li>`).join("");
  $("versions").innerHTML = [
    ["最初价表", base], ["发布前线上价", online], ["大促草稿", proposed],
    ...(release ? [["审核后的草稿", release.source], ["实际发布提交", release.commit], ...release.parents.map((id, i) => [`父提交 ${i + 1}`, id])] : []),
  ].map(([label, id]) => `<div><dt>${label}</dt><dd><code title="${escape(id)}">${escape(id)}</code></dd></div>`).join("");
  $("status").className = `notice${release ? " success" : ""}`;
  $("status").innerHTML = release
    ? `<strong>发布成功</strong><span>${promoCount - retained} 条大促价已生效，${preserved.length + retained} 条采购调价已保留。</span>`
    : `<strong>只需决定 ${conflicts.length} 条报价</strong><span>${preserved.length} 条线上调价会保留，${clean} 条大促价无冲突。</span>`;
  updateControls();
}

$("rows").addEventListener("change", (event) => {
  const input = event.target;
  if (input.type !== "radio") return;
  choices[input.name] = input.value;
  updateControls();
});

async function act(path, payload) {
  busy = true;
  updateControls();
  try {
    state = await request(path, { generation: state.generation, ...payload });
    choices = {};
    if (path === "reset") $("versions-detail").open = false;
    render();
  } catch (error) {
    $("status").className = "notice error";
    $("status").textContent = error.message;
  } finally {
    busy = false;
    updateControls();
  }
}

$("publish").addEventListener("click", () => act("publish", { choices }));
$("reset").addEventListener("click", () => act("reset", {}));
request("review").then((data) => { state = data; render(); }).catch(() => {
  $("status").className = "notice error";
  $("status").textContent = "无法连接本地演示服务。请从启动命令输出的地址打开此页。";
});
