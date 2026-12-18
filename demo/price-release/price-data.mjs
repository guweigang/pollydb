const list = "cn-direct-cny";
const draft = "promo";

export const quote = (value) => `'${String(value).replaceAll("'", "''")}'`;
export const itemQuery = (commit) => `SELECT sku_id, product_name, unit_price_minor
  FROM price_list_items${commit ? ` AS OF COMMIT ${quote(commit)}` : ""}
  WHERE price_list_id = ${quote(list)} ORDER BY sku_id;`;

export function scenario(sql, schema) {
  const featured = [["SKU-001", "轻量跑鞋", 12900], ["SKU-002", "城市通勤包", 19900], ["SKU-003", "保温随行杯", 8900]];
  const products = [...featured, ...Array.from({ length: 506 }, (_, i) => {
    const n = i + 4;
    return [`SKU-${String(n).padStart(3, "0")}`, `商品 ${String(n).padStart(3, "0")}`, 4900 + (n % 16) * 1000];
  })];
  sql("main", `BEGIN;
${schema}
INSERT INTO price_lists VALUES ('${list}', '中国区直营价表', 'CN', 'direct', 'CNY');
INSERT INTO price_list_items VALUES ${products.map(([sku, name, price]) => `('${list}', ${quote(sku)}, ${quote(name)}, ${price})`).join(",\n")};
COMMIT MESSAGE 'Initial online prices';
CREATE BRANCH ${draft} FROM main;`);

  // Three SKUs overlap. SKUs 501-509 are online-only cost adjustments.
  sql(draft, `BEGIN;
UPDATE price_list_items SET unit_price_minor = unit_price_minor - 1000 WHERE price_list_id = '${list}' AND sku_id <= 'SKU-500';
COMMIT MESSAGE 'Prepare 500 promotional prices';`);
  sql("main", `BEGIN;
UPDATE price_list_items SET unit_price_minor = unit_price_minor + 1000 WHERE price_list_id = '${list}' AND (sku_id <= 'SKU-003' OR sku_id >= 'SKU-501');
COMMIT MESSAGE 'Apply 12 purchase cost adjustments';`);
}

export function snapshot(sql, commit) {
  return sql("main", itemQuery(commit)).map(({ sku_id, product_name, unit_price_minor }) => ({
    sku: sku_id, name: product_name, price: Number(unit_price_minor),
  }));
}

export function preview(sql) {
  const [{ base_commit: base, target_commit: online, source_commit: proposed, conflict_count }] =
    sql("main", `SELECT * FROM POLLY_MERGE_PREVIEW('main', '${draft}');`);
  const bySku = (commit) => new Map(snapshot(sql, commit).map((row) => [row.sku, row]));
  const original = bySku(base);
  const live = bySku(online);
  const proposedItems = bySku(proposed);
  const keys = sql("main", `SELECT * FROM POLLY_MERGE_CONFLICTS('main', '${draft}');`).map((row) => {
    // This SQL function exposes conflict rows as display text, not typed columns.
    const sku = /\bsku_id=(SKU-\d{3})\b/i.exec(row.base_row)?.[1];
    if (!sku || !original.has(sku) || row.target_commit !== online || row.source_commit !== proposed) {
      throw new Error(`Unexpected PollyDB conflict report: ${JSON.stringify(row)}`);
    }
    return sku;
  });
  if (new Set(keys).size !== Number(conflict_count) || keys.length !== Number(conflict_count)) {
    throw new Error("PollyDB conflict count does not match the review rows");
  }
  const conflictKeys = new Set(keys);
  const conflicts = [];
  const preserved = [];
  let promoCount = 0;
  let onlineCount = 0;
  for (const [sku, row] of original) {
    const detail = { sku, name: row.name, base: row.price, online: live.get(sku).price, draft: proposedItems.get(sku).price };
    if (detail.base !== detail.draft) promoCount++;
    if (detail.base !== detail.online) onlineCount++;
    if (conflictKeys.has(sku)) conflicts.push(detail);
    else if (detail.base !== detail.online && detail.base === detail.draft) preserved.push(detail);
  }
  return { base, online, proposed, conflicts, preserved, promoCount, onlineCount };
}

export function publish(sql, review, choices) {
  const keep = review.conflicts.filter(({ sku }) => choices[sku] === "online");
  const current = preview(sql);
  if (current.online !== review.online || current.proposed !== review.proposed) return null;

  if (keep.length) {
    sql(draft, `BEGIN;
${keep.map(({ sku, online }) => `UPDATE price_list_items SET unit_price_minor = ${online} WHERE price_list_id = '${list}' AND sku_id = ${quote(sku)};`).join("\n")}
COMMIT MESSAGE 'Review: retain selected online prices';`);
  }
  const [{ head_commit: source }] = sql("main", `SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = '${draft}';`);
  // A global USE SOURCE is safe only after explicit per-row choices: the draft
  // now agrees with main on every row where the reviewer kept the online price.
  sql("main", `MERGE BRANCH ${draft} INTO main EXPECT SOURCE ${quote(source)} TARGET ${quote(review.online)} ON CONFLICT USE SOURCE;`);
  const [{ head_commit: commit }] = sql("main", "SELECT head_commit FROM POLLY_BRANCHES() WHERE branch_name = 'main';");
  const [{ parent_cids }] = sql("main", `SELECT parent_cids FROM POLLY_COMMIT(${quote(commit)});`);
  const rows = new Map(snapshot(sql, commit).map((row) => [row.sku, row.price]));
  return {
    commit, source, parents: JSON.parse(parent_cids),
    prices: Object.fromEntries([...review.conflicts, ...review.preserved].map(({ sku }) => [sku, rows.get(sku)])),
  };
}
