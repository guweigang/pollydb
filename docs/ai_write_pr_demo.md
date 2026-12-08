# AI 写入 PR Demo 方案

> 状态：草案 · 2026-11-23
>
> 一句话定位：**Agent 写数据，人来 review。** AI 的每一次写入都是一个 PR——可以看 diff、追溯证据、合并，也可以回滚。

## 背景与动机

PollyTree 目前对外有三条叙事：

| 来源 | 叙事 | 目标用户 |
|---|---|---|
| `demo/`（官网） | Git for Data，用合同审批对比 MySQL | 企业数据团队 |
| `docs/memory_reflector_roadmap.md` | 本地优先的 agent 记忆引擎 | AI 开发者 |
| `agentview/` | Codex 会话归档的浏览与搜索 | 自用 |

单独看，"Git for Data" 会正面撞上 Dolt（同样基于 Prolly Tree），"agent 记忆" 则要和 mem0、Letta、Zep 竞争。

"AI 写入 PR" 能把三条线串起来：

- agent 开始直接写数据库、CRM、知识库以后，"AI 改了什么、为什么改、能不能撤回"会变成刚需，而传统数据库没有原生答案；
- 合同 demo 改成"AI 抽取 → 法务在分支上修正 → merge"；
- 记忆层变成"agent 产出的推理和结论，每条都能追溯到原始证据和版本"（呼应 `docs/agent_history_graph_showcase.md`）；
- AgentView 是第一个真实用户。

与竞品的区别：Dolt 卖的是给人用的版本控制，mem0 卖的是检索；PollyDB 卖的是 **agent 写入的数据原生可审阅、可溯源**。

## 现有能力盘点（可直接复用）

引擎侧（`storage/`、`cmd/polly/`）：

- `merge-preview` / `merge-report` CLI；`PersistentDatabase.preview_merge` / `merge_report`
- 能解码到行的冲突预览：`build_merge_conflict_preview`、`format_merge_conflict_row`
- 不同列修改自动合并：`try_auto_merge_typed_row_conflict`、`auto_resolve_typed_row_conflicts`
- 字段级 merge 策略插件：`FieldCapabilityRegistry.register_merge_strategy`
- Markdown 结构化合并：`merge_markdown_documents` 等
- 冲突解决：`MergeResult.resolve_conflicts`（ours / manual value）

前端侧（`demo/`）：

- `demo/commercialization`：commit graph、终端面板、Diff 面板、自动演示框架
- `demo/agent-history`：证据与原文面板、`demo-data.json` 导出加前端回放的模式

## 故事线（约 90 秒，7 幕）

场景沿用合同，但从 1 份合同扩成 **5 份合同的表**，这样 diff 才有看头。

| 幕 | 发生什么 | 观众记住的点 |
|---|---|---|
| ① 基线 | `main` 上有 4 份已审核的合同 | 这是可信的主数据 |
| ② Agent 开 PR | 新合同 ACME-1043 到了。`agent/extract-1043` 分支上写入新行，每个字段带置信度和原文出处 | **AI 不直接动主库** |
| ③ 审阅 PR | 按行和字段看 diff。点任意字段，右侧高亮原文段落；置信度低于 80 的标黄 | 每个值都能溯源 |
| ④ 策略检查 | policy-bot 跑检查：置信度 ≥90 自动通过，"续约条款"被拦下 | 像 CI 一样给数据把关 |
| ⑤ 人工修正 | 法务在同一分支上把 30 天改成 60 天，然后 merge 到 main | 字段归属清楚：哪个是 AI 写的，哪个是人改的 |
| ⑥ **高潮：模型升级重跑** | 新模型在 `agent/re-extract-v2` 上重跑全部 5 份合同。merge-preview 显示改了 7 个字段，**其中 1 个会覆盖法务刚修的值**，触发冲突 | **AI 覆盖人工修正会被拦住** |
| ⑦ 回滚 | 合并后发现批量结果有误，一键 revert。回滚本身也是一个 commit，审计链不断 | 出错能撤回 |

第 ⑥ 幕是整个 demo 的卖点，其他幕都在为它铺垫。

## 界面布局

三栏布局，复用现有组件：

```
┌ PR 头：agent/re-extract-v2 → main · 7 changes · 1 conflict · checks ✗ ┐
├──────────────┬────────────────────────────┬────────────────────────┤
│ Commit Graph │ 行/字段级 Diff 表           │ 证据面板               │
│ （复用）      │ 旧值 → 新值 · 作者 · 置信度  │ 原文片段高亮           │
│              │ 冲突行红框，提供             │ model / prompt 版本    │
│              │ [保留人工] [采用AI] [手填]  │ derived_from_root_hash │
├──────────────┴────────────────────────────┴────────────────────────┤
│ pollydb shell（复用）：merge-preview / merge-report / revert         │
└──────────────────────────────────────────────────────────────────────┘
```

## 数据模型（YAML DDL 草图）

```yaml
schema_version: 1
tables:
  - name: contracts
    primary_key: [doc_id]
    columns:
      - { name: doc_id, type: string }
      - { name: counterparty, type: string }
      - { name: effective_date, type: string }
      - { name: renewal, type: string }
      - { name: liability_cap, type: string }
      - { name: amount, type: i64 }
      - { name: status, type: string }

  - name: field_provenance
    primary_key: [doc_id, field]
    columns:
      - { name: doc_id, type: string }
      - { name: field, type: string }
      - { name: value, type: string }
      - { name: source_ref, type: string }        # 页码 / 段落锚点
      - { name: confidence, type: i64 }           # 0-100
      - { name: model, type: string }
      - { name: prompt_version, type: string }
      - { name: author_kind, type: string }       # ai | human | policy
      - { name: derived_from_root_hash, type: string }

  - name: review_checks
    primary_key: [check_id]
    columns:
      - { name: check_id, type: string }
      - { name: branch, type: string }
      - { name: doc_id, type: string }
      - { name: field, type: string }
      - { name: rule, type: string }
      - { name: result, type: string }            # pass | block
```

字段类型和语法以 `docs/typed_ddl_yaml.md` 为准，上面只是草图。

### "保护人工修正"的两种做法

1. **字段 merge 策略（推荐，更能展示引擎扩展性）**：通过 `register_merge_strategy` 给业务字段挂一个策略：如果 ours 一侧对应的 `field_provenance.author_kind = human`，theirs 一侧是 AI，就拒绝自动合并，升级为冲突。
2. **基于 provenance 表的冲突检测**：两个分支都改了 `field_provenance` 的同一个 `(doc_id, field)` 行，自然产生行级冲突，再由 UI 展示"人工 vs AI"。

## 实施阶段

| 阶段 | 内容 | 预估 |
|---|---|---|
| **P1 静态 demo** | 写一个 V 脚本（如 `cmd/ai_pr_demo/main.v`），用真实 pollydb 跑完 7 幕：建库、开分支、commit、merge-preview、merge、revert。把 commits 和 merge-report 导出成 `demo/ai-write-pr/demo-data.json`，前端只负责回放 | 3–4 天 |
| **P2 真实抽取** | 第 ② 和 ⑥ 幕换成本地 llama.cpp 或 API 真正抽取合同。需要先解决 `prompt plus max_tokens exceeds llama.cpp generation context` 问题（输入分块 / 调整上下文长度） | 3–5 天 |
| **P3 可交互** | 页面上能手动编辑、merge、revert，后端接 pollylink sidecar | 视情况 |

## 要先补的引擎缺口

1. **字段级 blame**：目前没有"某个字段最后是谁改的"这种查询。第 ⑤ 幕的归属展示和第 ⑥ 幕的人工值保护都依赖它。短期可以靠 `field_provenance` 表绕过。
2. **commit 时间戳**：`demo/agent-history/demo-data.json` 里 commit 的 `timestamp` 全为 0。审计叙事里时间是必需的，要修。
3. **CLI diff 命令**：现在只有 `merge-preview` / `merge-report`，没有直接比较两个 commit 的 `polly diff A..B`。demo 终端里最好补上。
4. **merge commit 只有一个 parent**：`PersistentEngine.merge_branch_into` 通过 `commit_to_branch` 提交，parent 只取 ours 分支的 head，theirs 不会进 `parent_cids`。commit 图里看不出合并关系，后续以 theirs 为一方的 merge-base 计算也可能不对。P1 的导出里用 `merged_from` 字段临时补上。

## 验收标准

- 没看过的人 90 秒内能说出三点：AI 不直接写主库、每个值都能溯源、AI 覆盖人工修正会被拦。
- 7 幕全部来自真实引擎的输出，没有前端伪造的 commit。
- P1 产物可以离线打开（纯静态 HTML 加 JSON）。

## 后续可选方向

- 把场景换成 CRM 或供应商主数据，验证通用性。
- PR 头上的 checks 和 `review_checks` 表接入真实的策略引擎（规则用 YAML 声明）。
- 与 `docs/memory_reflector_roadmap.md` 的 M2/M3 对齐：reflection 节点同样走"分支写入 → 审阅 → merge"。

## P1 进展（2026-11-23）

已落地的文件：

- `cmd/ai_pr_demo/main.v`：用真实 pollydb 跑完 7 幕，导出 `demo/ai-write-pr/demo-data.json` 和 `demo-data.js`
  - 三张表：`contracts`、`field_provenance`（主键 `prov_id = doc_id/field`）、`review_checks`
  - 第 ⑥ 幕：重跑分支从第 ② 幕的抽取 commit 分出（批处理读的是当时的快照），因此和 main 上的人工修正形成真实的三方冲突；按 `ours` 解决
  - 第 ⑦ 幕：没有现成的 revert API，用"把目标 commit 的树提交到 main"实现，回滚本身是一个新 commit
  - commit 时间戳从 2026-11-20 09:00 CST 起递增
- `demo/ai-write-pr/`：`index.html` / `styles.css` / `app.js`，三栏布局（commit graph、字段级 diff 和冲突面板、证据面板）加终端，支持逐幕切换、键盘左右键和自动演示

运行：

```bash
v run ./cmd/ai_pr_demo            # 覆盖 demo/ai-write-pr/demo-data.{json,js}
open demo/ai-write-pr/index.html
```

注意：

- 仓库里现在的 `demo-data.*` 是按同样逻辑模拟出来的预览数据（`generated_by` 含 `placeholder`，页面顶部会显示提示条），不是引擎输出。跑一次脚本即可替换。
- `main.v` 还没编译验证过。预计最可能要调的地方：`json.encode` 对 `[]map[string]string` 的支持、`...struct` 更新语法、`merge_report` 里冲突 key 的格式。
- 第 ⑤ 幕 main 没有新改动，merge 实际是 fast-forward 语义，但引擎仍会生成一个新 commit。
