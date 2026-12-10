window.AI_PR_DEMO = {
  "title": "PollyDB · AI 写入 PR",
  "tagline": "Agent 写数据，人来 review。",
  "generated_by": "cmd/ai_pr_demo (pollydb engine)",
  "store_root": "/tmp/polly-ai-pr-recheck.jkkQbd/database",
  "acts": [
    {
      "id": "a1",
      "title": "基线：可信的主数据",
      "takeaway": "main 上是 4 份人工审核过的合同",
      "narration": "contracts 表里的每一行都已审核。接下来 AI 要往这张表里写数据。",
      "branch": "main",
      "commit_cid": "d9c5bb7814a92c1cb331cfb7a5dd1d0f2ced63207ae486bff10e46e39ba4fca7",
      "baseline_act": "",
      "focus": [],
      "commands": [
        "pollydb log --oneline main"
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          }
        ],
        "field_provenance": [],
        "review_checks": []
      },
      "has_merge_report": false,
      "merge_report": {
        "ours_branch": "",
        "theirs_branch": "",
        "base_commit_cid": "",
        "conflicts": 0,
        "changed_keys": 0,
        "fast_forward": false,
        "table_stats": [],
        "conflict_rows": [],
        "resolution": ""
      }
    },
    {
      "id": "a2",
      "title": "Agent 开 PR",
      "takeaway": "AI 不直接动主库",
      "narration": "新合同 C-1043 到了。抽取 agent 在 agent/extract-1043 分支上写入新行，每个字段都带置信度和原文出处。main 不受影响。",
      "branch": "agent/extract-1043",
      "commit_cid": "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606",
      "baseline_act": "a1",
      "focus": [
        "C-1043"
      ],
      "commands": [
        "pollydb branch agent/extract-1043",
        "pollydb commit -m \"extract: C-1043 by contract-extractor-v1\""
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 30 天通知",
            "status": "pending_review"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "74",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "68",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 30 天通知"
          }
        ],
        "review_checks": []
      },
      "has_merge_report": false,
      "merge_report": {
        "ours_branch": "",
        "theirs_branch": "",
        "base_commit_cid": "",
        "conflicts": 0,
        "changed_keys": 0,
        "fast_forward": false,
        "table_stats": [],
        "conflict_rows": [],
        "resolution": ""
      }
    },
    {
      "id": "a3",
      "title": "审阅 PR：每个值都能溯源",
      "takeaway": "每个值都能追溯到原文",
      "narration": "按字段看 diff，点任意字段可以看到原文段落、模型和置信度。续约条款只有 68 分，责任上限 74 分。",
      "branch": "agent/extract-1043",
      "commit_cid": "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606",
      "baseline_act": "a1",
      "focus": [
        "C-1043.renewal",
        "C-1043.liability_cap"
      ],
      "commands": [
        "pollydb merge-preview main agent/extract-1043"
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 30 天通知",
            "status": "pending_review"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "74",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "68",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 30 天通知"
          }
        ],
        "review_checks": []
      },
      "has_merge_report": true,
      "merge_report": {
        "ours_branch": "main",
        "theirs_branch": "agent/extract-1043",
        "base_commit_cid": "d9c5bb7814a92c1cb331cfb7a5dd1d0f2ced63207ae486bff10e46e39ba4fca7",
        "conflicts": 0,
        "changed_keys": 6,
        "fast_forward": true,
        "table_stats": [
          {
            "table_name": "contracts",
            "row_changes": 1,
            "conflict_changes": 0
          },
          {
            "table_name": "field_provenance",
            "row_changes": 5,
            "conflict_changes": 0
          }
        ],
        "conflict_rows": [],
        "resolution": ""
      }
    },
    {
      "id": "a4",
      "title": "策略检查：像 CI 一样把关",
      "takeaway": "低置信度字段不能直接合并",
      "narration": "policy-bot 按 confidence >= 90 规则检查：3 个字段通过，续约条款和责任上限被拦下。检查结果本身也写成一个 commit。",
      "branch": "agent/extract-1043",
      "commit_cid": "d38a81d816f5826d9312957a864f8d4dc7e626715bf837698cd06f086f67afe1",
      "baseline_act": "a1",
      "focus": [
        "C-1043.renewal",
        "C-1043.liability_cap"
      ],
      "commands": [
        "pollydb commit -m \"check: confidence policy (2 blocked)\""
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 30 天通知",
            "status": "pending_review"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "74",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "68",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 30 天通知"
          }
        ],
        "review_checks": [
          {
            "check_id": "C-1043/amount",
            "checker": "policy-bot",
            "confidence": "91",
            "doc_id": "C-1043",
            "field": "amount",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/counterparty",
            "checker": "policy-bot",
            "confidence": "96",
            "doc_id": "C-1043",
            "field": "counterparty",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/effective_date",
            "checker": "policy-bot",
            "confidence": "93",
            "doc_id": "C-1043",
            "field": "effective_date",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/liability_cap",
            "checker": "policy-bot",
            "confidence": "74",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "result": "block",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/renewal",
            "checker": "policy-bot",
            "confidence": "68",
            "doc_id": "C-1043",
            "field": "renewal",
            "result": "block",
            "rule": "confidence >= 90"
          }
        ]
      },
      "has_merge_report": false,
      "merge_report": {
        "ours_branch": "",
        "theirs_branch": "",
        "base_commit_cid": "",
        "conflicts": 0,
        "changed_keys": 0,
        "fast_forward": false,
        "table_stats": [],
        "conflict_rows": [],
        "resolution": ""
      }
    },
    {
      "id": "a5",
      "title": "人工修正，合并进 main",
      "takeaway": "字段归属清楚：哪个是 AI 写的，哪个是人改的",
      "narration": "法务对照 §8.2 把续约通知期从 30 天改成 60 天，确认责任上限无误，然后合并到 main。这两个字段的归属从 ai 变成 human。",
      "branch": "main",
      "commit_cid": "cb74987a8ce067ebd113ce525659a41455111df7cbc653211d21b827e4a86d7e",
      "baseline_act": "a1",
      "focus": [
        "C-1043.renewal"
      ],
      "commands": [
        "pollydb commit -m \"fix: C-1043 renewal 30→60 days (§8.2)\"",
        "pollydb merge agent/extract-1043"
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 60 天书面通知",
            "status": "approved"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 60 天书面通知"
          }
        ],
        "review_checks": [
          {
            "check_id": "C-1043/amount",
            "checker": "policy-bot",
            "confidence": "91",
            "doc_id": "C-1043",
            "field": "amount",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/counterparty",
            "checker": "policy-bot",
            "confidence": "96",
            "doc_id": "C-1043",
            "field": "counterparty",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/effective_date",
            "checker": "policy-bot",
            "confidence": "93",
            "doc_id": "C-1043",
            "field": "effective_date",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/liability_cap",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "result": "resolved",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/renewal",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "renewal",
            "result": "resolved",
            "rule": "confidence >= 90"
          }
        ]
      },
      "has_merge_report": false,
      "merge_report": {
        "ours_branch": "",
        "theirs_branch": "",
        "base_commit_cid": "",
        "conflicts": 0,
        "changed_keys": 0,
        "fast_forward": false,
        "table_stats": [],
        "conflict_rows": [],
        "resolution": ""
      }
    },
    {
      "id": "a6",
      "title": "模型升级重跑",
      "takeaway": "AI 覆盖人工修正会被拦住",
      "narration": "新模型基于抽取时的快照重跑 5 份合同，改了 7 个字段。其中 C-1043 的续约条款又改回 30 天，和法务的修正冲突。merge-preview 把它标成冲突，审阅人选择保留人工值，其余变更合入。",
      "branch": "main",
      "commit_cid": "2900cb637289f8747855b60a2ed011c4dc8629e1be6420d787226b8501058e54",
      "baseline_act": "a5",
      "focus": [
        "C-1043.renewal"
      ],
      "commands": [
        "pollydb branch agent/re-extract-v2 c7af2f6a",
        "pollydb merge-report main agent/re-extract-v2",
        "pollydb merge agent/re-extract-v2 --resolve ours"
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月已付服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约（每年），提前 30 天书面通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech 软件有限公司",
            "doc_id": "C-1041",
            "effective_date": "2026-03-01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "120",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付服务费",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 60 天书面通知",
            "status": "approved"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "92",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1039",
            "field": "liability_cap",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1039/liability_cap",
            "source_ref": "C-1039 §9.1",
            "value": "12 个月已付服务费"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "94",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1040",
            "field": "renewal",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1040/renewal",
            "source_ref": "C-1040 §7",
            "value": "自动续约（每年），提前 30 天书面通知"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "95",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1041",
            "field": "counterparty",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1041/counterparty",
            "source_ref": "C-1041 §1",
            "value": "Initech 软件有限公司"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "98",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1041",
            "field": "effective_date",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1041/effective_date",
            "source_ref": "C-1041 §2",
            "value": "2026-03-01"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1042",
            "field": "amount",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1042/amount",
            "source_ref": "C-1042 §5.1",
            "value": "120"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "92",
            "derived_from_root_hash": "1619220cad988e0a2db8ca12b0354716",
            "doc_id": "C-1042",
            "field": "liability_cap",
            "model": "contract-extractor-v2",
            "prompt_version": "p-2026.12",
            "prov_id": "C-1042/liability_cap",
            "source_ref": "C-1042 §10.2",
            "value": "12 个月已付或应付服务费"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 60 天书面通知"
          }
        ],
        "review_checks": [
          {
            "check_id": "C-1043/amount",
            "checker": "policy-bot",
            "confidence": "91",
            "doc_id": "C-1043",
            "field": "amount",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/counterparty",
            "checker": "policy-bot",
            "confidence": "96",
            "doc_id": "C-1043",
            "field": "counterparty",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/effective_date",
            "checker": "policy-bot",
            "confidence": "93",
            "doc_id": "C-1043",
            "field": "effective_date",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/liability_cap",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "result": "resolved",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/renewal",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "renewal",
            "result": "resolved",
            "rule": "confidence >= 90"
          }
        ]
      },
      "has_merge_report": true,
      "merge_report": {
        "ours_branch": "main",
        "theirs_branch": "agent/re-extract-v2",
        "base_commit_cid": "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606",
        "conflicts": 2,
        "changed_keys": 16,
        "fast_forward": false,
        "table_stats": [
          {
            "table_name": "contracts",
            "row_changes": 4,
            "conflict_changes": 1
          },
          {
            "table_name": "field_provenance",
            "row_changes": 7,
            "conflict_changes": 1
          },
          {
            "table_name": "review_checks",
            "row_changes": 5,
            "conflict_changes": 0
          }
        ],
        "conflict_rows": [
          {
            "key": "t|contracts|C-1043",
            "table_name": "contracts",
            "base_row": "pk=C-1043, doc_id=C-1043, counterparty=Umbrella Logistics Co., effective_date=2026-12-01, renewal=自动续约，提前 30 天通知, liability_cap=12 个月服务费, amount=800, status=pending_review",
            "ours_row": "pk=C-1043, doc_id=C-1043, counterparty=Umbrella Logistics Co., effective_date=2026-12-01, renewal=自动续约，提前 60 天书面通知, liability_cap=12 个月服务费, amount=800, status=approved",
            "theirs_row": "pk=C-1043, doc_id=C-1043, counterparty=Umbrella Logistics Co., effective_date=2026-12-01, renewal=自动续约，提前 30 天书面通知, liability_cap=12 个月服务费, amount=800, status=pending_review"
          },
          {
            "key": "t|field_provenance|C-1043/renewal",
            "table_name": "field_provenance",
            "base_row": "pk=C-1043/renewal, prov_id=C-1043/renewal, doc_id=C-1043, field=renewal, value=自动续约，提前 30 天通知, source_ref=C-1043 §8.2, confidence=68, model=contract-extractor-v1, prompt_version=p-2026.11, author_kind=ai, author=ai-extractor, derived_from_root_hash=5b4626ee6c5e086867e30feacf423330",
            "ours_row": "pk=C-1043/renewal, prov_id=C-1043/renewal, doc_id=C-1043, field=renewal, value=自动续约，提前 60 天书面通知, source_ref=C-1043 §8.2, confidence=100, model=, prompt_version=, author_kind=human, author=reviewer-legal, derived_from_root_hash=91138bac052381bdec1210e743481e49",
            "theirs_row": "pk=C-1043/renewal, prov_id=C-1043/renewal, doc_id=C-1043, field=renewal, value=自动续约，提前 30 天书面通知, source_ref=C-1043 §8.2, confidence=81, model=contract-extractor-v2, prompt_version=p-2026.12, author_kind=ai, author=ai-extractor, derived_from_root_hash=1619220cad988e0a2db8ca12b0354716"
          }
        ],
        "resolution": "ours: 冲突字段保留人工修正，其余变更合入"
      }
    },
    {
      "id": "a7",
      "title": "一键回滚",
      "takeaway": "出错能撤回，审计链不断",
      "narration": "财务发现 C-1042 的金额被 v2 写成 120 万，原文是 1,200 万。直接把 main 回滚到合并前的快照。回滚本身也是一个 commit。",
      "branch": "main",
      "commit_cid": "bba42248fad84929716d52e46c2d2480baebb810a127efaf2537bcf0d4608c54",
      "baseline_act": "a6",
      "focus": [
        "C-1042.amount"
      ],
      "commands": [
        "pollydb revert 2900cb63"
      ],
      "snapshot": {
        "contracts": [
          {
            "amount": "360",
            "counterparty": "Northwind Traders 有限公司",
            "doc_id": "C-1039",
            "effective_date": "2025-07-01",
            "liability_cap": "12 个月服务费",
            "renewal": "到期终止，不自动续约",
            "status": "approved"
          },
          {
            "amount": "520",
            "counterparty": "Globex 科技",
            "doc_id": "C-1040",
            "effective_date": "2025-10-15",
            "liability_cap": "合同总额",
            "renewal": "自动续约，提前 30 天通知",
            "status": "approved"
          },
          {
            "amount": "150",
            "counterparty": "Initech Software",
            "doc_id": "C-1041",
            "effective_date": "2026/03/01",
            "liability_cap": "200 万元封顶",
            "renewal": "到期终止",
            "status": "approved"
          },
          {
            "amount": "1200",
            "counterparty": "ACME Robotics Ltd.",
            "doc_id": "C-1042",
            "effective_date": "2026-04-01",
            "liability_cap": "12 个月已付或应付费用",
            "renewal": "自动续约，提前 60 天通知",
            "status": "approved"
          },
          {
            "amount": "800",
            "counterparty": "Umbrella Logistics Co.",
            "doc_id": "C-1043",
            "effective_date": "2026-12-01",
            "liability_cap": "12 个月服务费",
            "renewal": "自动续约，提前 60 天书面通知",
            "status": "approved"
          }
        ],
        "field_provenance": [
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "91",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "amount",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/amount",
            "source_ref": "C-1043 §5.3",
            "value": "800"
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "96",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "counterparty",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/counterparty",
            "source_ref": "C-1043 §1",
            "value": "Umbrella Logistics Co."
          },
          {
            "author": "ai-extractor",
            "author_kind": "ai",
            "confidence": "93",
            "derived_from_root_hash": "5b4626ee6c5e086867e30feacf423330",
            "doc_id": "C-1043",
            "field": "effective_date",
            "model": "contract-extractor-v1",
            "prompt_version": "p-2026.11",
            "prov_id": "C-1043/effective_date",
            "source_ref": "C-1043 §2.1",
            "value": "2026-12-01"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/liability_cap",
            "source_ref": "C-1043 §11.4",
            "value": "12 个月服务费"
          },
          {
            "author": "reviewer-legal",
            "author_kind": "human",
            "confidence": "100",
            "derived_from_root_hash": "91138bac052381bdec1210e743481e49",
            "doc_id": "C-1043",
            "field": "renewal",
            "model": "",
            "prompt_version": "",
            "prov_id": "C-1043/renewal",
            "source_ref": "C-1043 §8.2",
            "value": "自动续约，提前 60 天书面通知"
          }
        ],
        "review_checks": [
          {
            "check_id": "C-1043/amount",
            "checker": "policy-bot",
            "confidence": "91",
            "doc_id": "C-1043",
            "field": "amount",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/counterparty",
            "checker": "policy-bot",
            "confidence": "96",
            "doc_id": "C-1043",
            "field": "counterparty",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/effective_date",
            "checker": "policy-bot",
            "confidence": "93",
            "doc_id": "C-1043",
            "field": "effective_date",
            "result": "pass",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/liability_cap",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "liability_cap",
            "result": "resolved",
            "rule": "confidence >= 90"
          },
          {
            "check_id": "C-1043/renewal",
            "checker": "reviewer-legal",
            "confidence": "100",
            "doc_id": "C-1043",
            "field": "renewal",
            "result": "resolved",
            "rule": "confidence >= 90"
          }
        ]
      },
      "has_merge_report": false,
      "merge_report": {
        "ours_branch": "",
        "theirs_branch": "",
        "base_commit_cid": "",
        "conflicts": 0,
        "changed_keys": 0,
        "fast_forward": false,
        "table_stats": [],
        "conflict_rows": [],
        "resolution": ""
      }
    }
  ],
  "commits": [
    {
      "cid": "d9c5bb7814a92c1cb331cfb7a5dd1d0f2ced63207ae486bff10e46e39ba4fca7",
      "root_cid": "5b4626ee6c5e086867e30feacf423330",
      "parent_cids": [],
      "author": "system",
      "message": "init: import 4 reviewed contracts",
      "timestamp": 1795137420,
      "branch": "main",
      "merged_from": "",
      "act": "a1"
    },
    {
      "cid": "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606",
      "root_cid": "1619220cad988e0a2db8ca12b0354716",
      "parent_cids": [
        "d9c5bb7814a92c1cb331cfb7a5dd1d0f2ced63207ae486bff10e46e39ba4fca7"
      ],
      "author": "ai-extractor",
      "message": "extract: C-1043 by contract-extractor-v1",
      "timestamp": 1795138440,
      "branch": "agent/extract-1043",
      "merged_from": "",
      "act": "a2"
    },
    {
      "cid": "d38a81d816f5826d9312957a864f8d4dc7e626715bf837698cd06f086f67afe1",
      "root_cid": "91138bac052381bdec1210e743481e49",
      "parent_cids": [
        "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606"
      ],
      "author": "policy-bot",
      "message": "check: confidence policy (2 blocked)",
      "timestamp": 1795139460,
      "branch": "agent/extract-1043",
      "merged_from": "",
      "act": "a4"
    },
    {
      "cid": "d2c6a475217eedcc611049afc0affa7c806662019d065c348eb458041975a237",
      "root_cid": "e86d2ce50b1149a35591c6bd8d573e8c",
      "parent_cids": [
        "d38a81d816f5826d9312957a864f8d4dc7e626715bf837698cd06f086f67afe1"
      ],
      "author": "reviewer-legal",
      "message": "fix: C-1043 renewal 30→60 days (§8.2)",
      "timestamp": 1795140480,
      "branch": "agent/extract-1043",
      "merged_from": "",
      "act": "a5"
    },
    {
      "cid": "cb74987a8ce067ebd113ce525659a41455111df7cbc653211d21b827e4a86d7e",
      "root_cid": "e86d2ce50b1149a35591c6bd8d573e8c",
      "parent_cids": [
        "d9c5bb7814a92c1cb331cfb7a5dd1d0f2ced63207ae486bff10e46e39ba4fca7",
        "d2c6a475217eedcc611049afc0affa7c806662019d065c348eb458041975a237"
      ],
      "author": "reviewer-legal",
      "message": "merge: agent/extract-1043 → main",
      "timestamp": 1795141500,
      "branch": "main",
      "merged_from": "agent/extract-1043",
      "act": "a5"
    },
    {
      "cid": "161126498d5097a5ddf89fc3ce7bafa418db5929eebc7fbcd34d5ed66faf05c5",
      "root_cid": "6e9d21daa8d3149f4b09a928e49bd8c8",
      "parent_cids": [
        "c7af2f6a0ec555f77d5c439c6a508b1fe4c276f9e7023ed2fade13d93eb7e606"
      ],
      "author": "ai-extractor",
      "message": "re-extract: 5 contracts by contract-extractor-v2",
      "timestamp": 1795142520,
      "branch": "agent/re-extract-v2",
      "merged_from": "",
      "act": "a6"
    },
    {
      "cid": "2900cb637289f8747855b60a2ed011c4dc8629e1be6420d787226b8501058e54",
      "root_cid": "e310cc04ba4ede43e733cdb44380a137",
      "parent_cids": [
        "cb74987a8ce067ebd113ce525659a41455111df7cbc653211d21b827e4a86d7e",
        "161126498d5097a5ddf89fc3ce7bafa418db5929eebc7fbcd34d5ed66faf05c5"
      ],
      "author": "reviewer-legal",
      "message": "merge: agent/re-extract-v2 → main (keep human fixes)",
      "timestamp": 1795143540,
      "branch": "main",
      "merged_from": "agent/re-extract-v2",
      "act": "a6"
    },
    {
      "cid": "bba42248fad84929716d52e46c2d2480baebb810a127efaf2537bcf0d4608c54",
      "root_cid": "e86d2ce50b1149a35591c6bd8d573e8c",
      "parent_cids": [
        "2900cb637289f8747855b60a2ed011c4dc8629e1be6420d787226b8501058e54"
      ],
      "author": "reviewer-finance",
      "message": "revert: undo agent/re-extract-v2 batch (C-1042 amount unit error)",
      "timestamp": 1795144560,
      "branch": "main",
      "merged_from": "",
      "act": "a7"
    }
  ],
  "source_docs": [
    {
      "doc_id": "C-1043",
      "title": "Umbrella Logistics 物流服务合同",
      "paragraphs": [
        {
          "anchor": "§1",
          "text": "乙方：Umbrella Logistics Co.（以下简称\"乙方\"）。"
        },
        {
          "anchor": "§2.1",
          "text": "本合同自 2026 年 12 月 1 日起生效。"
        },
        {
          "anchor": "§5.3",
          "text": "合同总金额为人民币 800 万元（含税）。"
        },
        {
          "anchor": "§8.2",
          "text": "本合同期满后自动续约一年。任何一方如不续约，应在期满前六十（60）日书面通知对方。（草案第 3 版中的 30 日通知期已作废。）"
        },
        {
          "anchor": "§11.4",
          "text": "任何一方的累计赔偿责任，以本合同项下 12 个月内已付或应付的服务费为上限。"
        }
      ]
    },
    {
      "doc_id": "C-1039",
      "title": "Northwind Traders 采购合同",
      "paragraphs": [
        {
          "anchor": "§9.1",
          "text": "供方累计责任以需方在过去 12 个月内已实际支付的服务费为限。"
        }
      ]
    },
    {
      "doc_id": "C-1040",
      "title": "Globex 科技软件许可合同",
      "paragraphs": [
        {
          "anchor": "§7",
          "text": "本合同每年自动续期，除非一方于到期前 30 日以书面形式通知不续期。"
        }
      ]
    },
    {
      "doc_id": "C-1041",
      "title": "Initech 软件实施合同",
      "paragraphs": [
        {
          "anchor": "§1",
          "text": "乙方：Initech 软件有限公司。"
        },
        {
          "anchor": "§2",
          "text": "生效日期：2026 年 3 月 1 日。"
        }
      ]
    },
    {
      "doc_id": "C-1042",
      "title": "ACME Robotics 设备与服务合同",
      "paragraphs": [
        {
          "anchor": "§5.1",
          "text": "合同总金额为人民币壹仟贰佰万元整（¥12,000,000.00）。"
        },
        {
          "anchor": "§10.2",
          "text": "赔偿责任上限为 12 个月内已付或应付的服务费。"
        }
      ]
    }
  ]
};
