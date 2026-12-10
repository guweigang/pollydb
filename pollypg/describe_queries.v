module pollypg

struct PgDescriptionProbe {
	statement string
	lowered   string
	period_projection bool
}

// These PostgreSQL description queries use catalog-specific expressions.
// Lower them to equivalent SQL over the live catalogs. PostgreSQL features
// absent from PollyDB, such as publications, have empty catalogs.
const pg_table_description_queries = [
	PgDescriptionProbe{
		statement: "select c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, false as relhasoids, c.relispartition, '', c.reltablespace, case when c.reloftype = 0 then '' else c.reloftype::pg_catalog.regtype::pg_catalog.text end, c.relpersistence, c.relreplident, am.amname
from pg_catalog.pg_class c
 left join pg_catalog.pg_class tc on (c.reltoastrelid = tc.oid)
left join pg_catalog.pg_am am on (c.relam = am.oid)
where c.oid = @oid@"
		lowered:   "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers,
    c.relrowsecurity, c.relforcerowsecurity, FALSE AS relhasoids, c.relispartition,
    '' AS reloptions, c.reltablespace, '' AS reloftype, c.relpersistence, c.relreplident, am.amname
    FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_am am ON c.relam = am.oid
    WHERE c.oid = @OID@"
	},
	PgDescriptionProbe{
		statement: 'select a.attname,
  pg_catalog.format_type(a.atttypid, a.atttypmod),
  (select pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)
   from pg_catalog.pg_attrdef d
   where d.adrelid = a.attrelid and d.adnum = a.attnum and a.atthasdef),
  a.attnotnull,
  (select c.collname from pg_catalog.pg_collation c, pg_catalog.pg_type t
   where c.oid = a.attcollation and t.oid = a.atttypid and a.attcollation <> t.typcollation) as attcollation,
  a.attidentity,
  a.attgenerated
from pg_catalog.pg_attribute a
where a.attrelid = @oid@ and a.attnum > 0 and not a.attisdropped
order by a.attnum'
		lowered:   'SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),
    pg_catalog.pg_get_expr(d.adbin, d.adrelid, TRUE) AS default_value, a.attnotnull,
    CAST(NULL AS VARCHAR(64)) AS attcollation, a.attidentity, a.attgenerated
    FROM pg_catalog.pg_attribute a LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = @OID@ AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum'
	},
	PgDescriptionProbe{
		statement: "select c2.relname, i.indisprimary, i.indisunique, i.indisclustered, i.indisvalid, pg_catalog.pg_get_indexdef(i.indexrelid, 0, true),
  pg_catalog.pg_get_constraintdef(con.oid, true), contype, condeferrable, condeferred, i.indisreplident, c2.reltablespace
from pg_catalog.pg_class c, pg_catalog.pg_class c2, pg_catalog.pg_index i
  left join pg_catalog.pg_constraint con on (conrelid = i.indrelid and conindid = i.indexrelid and contype in ('p','u','x'))
where c.oid = @oid@ and c.oid = i.indrelid and i.indexrelid = c2.oid
order by i.indisprimary desc, c2.relname"
		period_projection: true
		lowered:   'SELECT c.relname, i.indisprimary, i.indisunique, i.indisclustered, i.indisvalid,
    pg_catalog.pg_get_indexdef(i.indexrelid, 0, TRUE), pg_catalog.pg_get_constraintdef(con.oid, TRUE),
    con.contype, con.condeferrable, con.condeferred, i.indisreplident, c.reltablespace
    FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    LEFT JOIN pg_catalog.pg_constraint con ON con.conrelid = i.indrelid AND con.conindid = i.indexrelid
    WHERE i.indrelid = @OID@ ORDER BY i.indisprimary DESC, c.relname'
	},
	PgDescriptionProbe{
		statement: "select c.conname, a.attname, c.connoinherit,
  c.conislocal, c.coninhcount <> 0,
  c.convalidated
from pg_catalog.pg_constraint c join
  pg_catalog.pg_attribute a on
    (a.attrelid = c.conrelid and a.attnum = c.conkey[1])
where c.contype = 'n' and
  c.conrelid = @oid@::pg_catalog.regclass
order by a.attnum"
		// PollyDB reports nullability through pg_attribute and has no named
		// NOT NULL constraint objects for this verbose footer.
		lowered:   "SELECT c.conname, a.attname, FALSE, TRUE, FALSE, c.convalidated
    FROM pg_catalog.pg_constraint c JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid
    WHERE c.contype = 'n' AND c.conrelid = @OID@"
	},
	PgDescriptionProbe{
		statement: "select true as sametable, conname,
  pg_catalog.pg_get_constraintdef(r.oid, true) as condef,
  conrelid::pg_catalog.regclass as ontable
from pg_catalog.pg_constraint r
where r.conrelid = @oid@ and r.contype = 'f'
     and conparentid = 0
order by conname"
		lowered:   'SELECT TRUE AS "sametable", conname AS "conname", pg_catalog.pg_get_constraintdef(oid, TRUE) AS "condef",
    pg_catalog.polly_regclass_name(conrelid) AS "ontable"
    FROM pg_catalog.pg_constraint WHERE conrelid = @OID@ AND contype = \'f\' AND conparentid = 0
    ORDER BY conname'
	},
	PgDescriptionProbe{
		statement: "select conname, conrelid::pg_catalog.regclass as ontable,
       pg_catalog.pg_get_constraintdef(oid, true) as condef
  from pg_catalog.pg_constraint c
 where confrelid in (select pg_catalog.pg_partition_ancestors(@oid@)
                     union all values (@oid@::pg_catalog.regclass))
       and contype = 'f' and conparentid = 0
order by conname"
		lowered:   'SELECT conname AS "conname", pg_catalog.polly_regclass_name(conrelid) AS "ontable",
    pg_catalog.pg_get_constraintdef(oid, TRUE) AS "condef"
    FROM pg_catalog.pg_constraint WHERE confrelid = @OID@ AND contype = \'f\' AND conparentid = 0
    ORDER BY conname'
	},
	PgDescriptionProbe{
		statement: "select pol.polname, pol.polpermissive,
  case when pol.polroles = '{0}' then null else pg_catalog.array_to_string(array(select rolname from pg_catalog.pg_roles where oid = any (pol.polroles) order by 1),',') end,
  pg_catalog.pg_get_expr(pol.polqual, pol.polrelid),
  pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid),
  case pol.polcmd
    when 'r' then 'select'
    when 'a' then 'insert'
    when 'w' then 'update'
    when 'd' then 'delete'
    end as cmd
from pg_catalog.pg_policy pol
where pol.polrelid = @oid@ order by 1"
		lowered:   'SELECT polname, polpermissive, polroles, polqual, polwithcheck, polcmd FROM pg_catalog.pg_policy'
	},
	PgDescriptionProbe{
		statement: "select oid, stxrelid::pg_catalog.regclass, stxnamespace::pg_catalog.regnamespace::pg_catalog.text as nsp, stxname,
pg_catalog.pg_get_statisticsobjdef_columns(oid) as columns,
  'd' = any(stxkind) as ndist_enabled,
  'f' = any(stxkind) as deps_enabled,
  'm' = any(stxkind) as mcv_enabled,
stxstattarget
from pg_catalog.pg_statistic_ext
where stxrelid = @oid@
order by nsp, stxname"
		lowered:   'SELECT oid, stxrelid, stxnamespace, stxname, stxkind, stxstattarget
    FROM pg_catalog.pg_statistic_ext'
	},
	PgDescriptionProbe{
		statement: "select pubname
     , null
     , null
from pg_catalog.pg_publication p
     join pg_catalog.pg_publication_namespace pn on p.oid = pn.pnpubid
     join pg_catalog.pg_class pc on pc.relnamespace = pn.pnnspid
where pc.oid =@oid@ and pg_catalog.pg_relation_is_publishable(@oid@)
union
select pubname
     , pg_get_expr(pr.prqual, c.oid)
     , (case when pr.prattrs is not null then
         (select string_agg(attname, ', ')
           from pg_catalog.generate_series(0, pg_catalog.array_upper(pr.prattrs::pg_catalog.int2[], 1)) s,
                pg_catalog.pg_attribute
          where attrelid = pr.prrelid and attnum = prattrs[s])
        else null end) from pg_catalog.pg_publication p
     join pg_catalog.pg_publication_rel pr on p.oid = pr.prpubid
     join pg_catalog.pg_class c on c.oid = pr.prrelid
where pr.prrelid = @oid@
union
select pubname
     , null
     , null
from pg_catalog.pg_publication p
where p.puballtables and pg_catalog.pg_relation_is_publishable(@oid@)
order by 1"
		lowered:   'SELECT pubname, CAST(NULL AS VARCHAR(1)) AS qual, CAST(NULL AS VARCHAR(1)) AS attrs
    FROM pg_catalog.pg_publication'
	},
	PgDescriptionProbe{
		statement: "select t.tgname, pg_catalog.pg_get_triggerdef(t.oid, true), t.tgenabled, t.tgisinternal,
  case when t.tgparentid != 0 then
    (select u.tgrelid::pg_catalog.regclass
     from pg_catalog.pg_trigger as u,
          pg_catalog.pg_partition_ancestors(t.tgrelid) with ordinality as a(relid, depth)
     where u.tgname = t.tgname and u.tgrelid = a.relid
           and u.tgparentid = 0
     order by a.depth limit 1)
  end as parent
from pg_catalog.pg_trigger t
where t.tgrelid = @oid@ and (not t.tgisinternal or (t.tgisinternal and t.tgenabled = 'd'))
order by 1"
		lowered:   'SELECT tgname, CAST(NULL AS VARCHAR(1)) AS definition, tgenabled, tgisinternal,
    CAST(NULL AS VARCHAR(1)) AS parent FROM pg_catalog.pg_trigger'
	},
	PgDescriptionProbe{
		statement: "select c.oid::pg_catalog.regclass
from pg_catalog.pg_class c, pg_catalog.pg_inherits i
where c.oid = i.inhparent and i.inhrelid = @oid@
  and c.relkind != 'p' and c.relkind != 'i'
order by inhseqno"
		lowered:   'SELECT pg_catalog.polly_regclass_name(inhparent) FROM pg_catalog.pg_inherits WHERE inhrelid = @OID@'
	},
	PgDescriptionProbe{
		statement: "select c.oid::pg_catalog.regclass, c.relkind, inhdetachpending, pg_catalog.pg_get_expr(c.relpartbound, c.oid)
from pg_catalog.pg_class c, pg_catalog.pg_inherits i
where c.oid = i.inhrelid and i.inhparent = @oid@
order by pg_catalog.pg_get_expr(c.relpartbound, c.oid) = 'default', c.oid::pg_catalog.regclass::pg_catalog.text"
		lowered:   'SELECT pg_catalog.polly_regclass_name(inhrelid), CAST(NULL AS VARCHAR(1)) AS relkind,
    inhdetachpending, CAST(NULL AS VARCHAR(1)) AS relpartbound
    FROM pg_catalog.pg_inherits WHERE inhparent = @OID@'
	},
	PgDescriptionProbe{
		statement: "select r.conname, pg_catalog.pg_get_constraintdef(r.oid, true)
from pg_catalog.pg_constraint r
where r.conrelid = @oid@ and r.contype = 'c'
order by 1"
		lowered:   "SELECT r.conname, pg_catalog.pg_get_constraintdef(r.oid, TRUE)
    FROM pg_catalog.pg_constraint r WHERE r.conrelid = @OID@ AND r.contype = 'c' ORDER BY 1"
	},
	PgDescriptionProbe{
		statement: "select a.attname,
  pg_catalog.format_type(a.atttypid, a.atttypmod),
  case when a.attnum <= (select i.indnkeyatts from pg_catalog.pg_index i where i.indexrelid = @oid@) then 'yes' else 'no' end as is_key,
  pg_catalog.pg_get_indexdef(a.attrelid, a.attnum, true) as indexdef
from pg_catalog.pg_attribute a
where a.attrelid = @oid@ and a.attnum > 0 and not a.attisdropped
order by a.attnum"
		lowered:   "SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),
    CASE WHEN a.attnum <= i.indnkeyatts THEN 'yes' ELSE 'no' END AS is_key,
    pg_catalog.pg_get_indexdef(a.attrelid, a.attnum, TRUE) AS indexdef
    FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_index i ON i.indexrelid = a.attrelid
    WHERE a.attrelid = @OID@ AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum"
	},
	PgDescriptionProbe{
		statement: "select i.indisunique, i.indisprimary, i.indisclustered, i.indisvalid,
  (not i.indimmediate) and exists (select 1 from pg_catalog.pg_constraint where conrelid = i.indrelid and conindid = i.indexrelid and contype in ('p','u','x') and condeferrable) as condeferrable,
  (not i.indimmediate) and exists (select 1 from pg_catalog.pg_constraint where conrelid = i.indrelid and conindid = i.indexrelid and contype in ('p','u','x') and condeferred) as condeferred,
i.indisreplident,
i.indnullsnotdistinct,
  a.amname, c2.relname, pg_catalog.pg_get_expr(i.indpred, i.indrelid, true)
from pg_catalog.pg_index i, pg_catalog.pg_class c, pg_catalog.pg_class c2, pg_catalog.pg_am a
where i.indexrelid = c.oid and c.oid = @oid@ and c.relam = a.oid
and i.indrelid = c2.oid"
		lowered:   'SELECT i.indisunique, i.indisprimary, i.indisclustered, i.indisvalid,
    FALSE AS condeferrable, FALSE AS condeferred, i.indisreplident, i.indnullsnotdistinct,
    a.amname, c2.relname, pg_catalog.pg_get_expr(i.indpred, i.indrelid, TRUE)
    FROM pg_catalog.pg_index i JOIN pg_catalog.pg_class c ON i.indexrelid = c.oid
    JOIN pg_catalog.pg_am a ON c.relam = a.oid
    JOIN pg_catalog.pg_class c2 ON i.indrelid = c2.oid WHERE i.indexrelid = @OID@'
	},
	PgDescriptionProbe{
		statement: 'select pg_catalog.format_type(seqtypid, null) as "type",
       seqstart as "start",
       seqmin as "minimum",
       seqmax as "maximum",
       seqincrement as "increment",
       case when seqcycle then \'yes\' else \'no\' end as "cycles?",
       seqcache as "cache"
from pg_catalog.pg_sequence
where seqrelid = @oid@'
		lowered:   'SELECT pg_catalog.format_type(seqtypid, CAST(NULL AS INTEGER)) AS "Type",
    seqstart AS "Start", seqmin AS "Minimum", seqmax AS "Maximum", seqincrement AS "Increment",
    CASE WHEN seqcycle THEN \'yes\' ELSE \'no\' END AS "Cycles?", seqcache AS "Cache"
    FROM pg_catalog.pg_sequence WHERE seqrelid = @OID@'
	},
	PgDescriptionProbe{
		statement: "select pg_catalog.quote_ident(nspname) || '.' ||
   pg_catalog.quote_ident(relname) || '.' ||
   pg_catalog.quote_ident(attname),
   d.deptype
from pg_catalog.pg_class c
inner join pg_catalog.pg_depend d on c.oid=d.refobjid
inner join pg_catalog.pg_namespace n on n.oid=c.relnamespace
inner join pg_catalog.pg_attribute a on (
 a.attrelid=c.oid and
 a.attnum=d.refobjsubid)
where d.classid='pg_catalog.pg_class'::pg_catalog.regclass
 and d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass
 and d.objid=@oid@
 and d.deptype in ('a', 'i')"
		lowered:   'SELECT CAST(NULL AS VARCHAR(256)) AS owned_by, deptype
    FROM pg_catalog.pg_depend WHERE objid = @OID@'
	},
	PgDescriptionProbe{
		statement: "select c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers, c.relrowsecurity, c.relforcerowsecurity, false as relhasoids, c.relispartition, pg_catalog.array_to_string(c.reloptions || array(select 'toast.' || x from pg_catalog.unnest(tc.reloptions) x), ', ')
, c.reltablespace, case when c.reloftype = 0 then '' else c.reloftype::pg_catalog.regtype::pg_catalog.text end, c.relpersistence, c.relreplident, am.amname
from pg_catalog.pg_class c
 left join pg_catalog.pg_class tc on (c.reltoastrelid = tc.oid)
left join pg_catalog.pg_am am on (c.relam = am.oid)
where c.oid = @oid@"
		lowered:   "SELECT c.relchecks, c.relkind, c.relhasindex, c.relhasrules, c.relhastriggers,
    c.relrowsecurity, c.relforcerowsecurity, FALSE AS relhasoids, c.relispartition,
    c.pollydb_storage AS reloptions, c.reltablespace, '' AS reloftype, c.relpersistence, c.relreplident, am.amname
    FROM pg_catalog.pg_class c LEFT JOIN pg_catalog.pg_am am ON c.relam = am.oid
    WHERE c.oid = @OID@"
	},
	PgDescriptionProbe{
		statement: 'select a.attname,
  pg_catalog.format_type(a.atttypid, a.atttypmod),
  (select pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)
   from pg_catalog.pg_attrdef d
   where d.adrelid = a.attrelid and d.adnum = a.attnum and a.atthasdef),
  a.attnotnull,
  (select c.collname from pg_catalog.pg_collation c, pg_catalog.pg_type t
   where c.oid = a.attcollation and t.oid = a.atttypid and a.attcollation <> t.typcollation) as attcollation,
  a.attidentity,
  a.attgenerated,
  a.attstorage,
  a.attcompression as attcompression,
  case when a.attstattarget=-1 then null else a.attstattarget end as attstattarget,
  pg_catalog.col_description(a.attrelid, a.attnum)
from pg_catalog.pg_attribute a
where a.attrelid = @oid@ and a.attnum > 0 and not a.attisdropped
order by a.attnum'
		lowered:   'SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),
    pg_catalog.pg_get_expr(d.adbin, d.adrelid, TRUE) AS default_value, a.attnotnull,
    CAST(NULL AS VARCHAR(64)) AS attcollation, a.attidentity, a.attgenerated, a.attstorage, a.attcompression,
    CASE WHEN a.attstattarget = -1 THEN NULL ELSE a.attstattarget END AS attstattarget,
    pg_catalog.col_description(a.attrelid, a.attnum)
    FROM pg_catalog.pg_attribute a LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = @OID@ AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum'
	},
	PgDescriptionProbe{
		statement: 'select a.attname,
  pg_catalog.format_type(a.atttypid, a.atttypmod),
  (select pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)
   from pg_catalog.pg_attrdef d
   where d.adrelid = a.attrelid and d.adnum = a.attnum and a.atthasdef),
  a.attnotnull,
  (select c.collname from pg_catalog.pg_collation c, pg_catalog.pg_type t
   where c.oid = a.attcollation and t.oid = a.atttypid and a.attcollation <> t.typcollation) as attcollation,
  a.attidentity,
  a.attgenerated,
  a.attstorage,
  pg_catalog.col_description(a.attrelid, a.attnum)
from pg_catalog.pg_attribute a
where a.attrelid = @oid@ and a.attnum > 0 and not a.attisdropped
order by a.attnum'
		lowered:   'SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),
    pg_catalog.pg_get_expr(d.adbin, d.adrelid, TRUE) AS default_value, a.attnotnull,
    CAST(NULL AS VARCHAR(64)) AS attcollation, a.attidentity, a.attgenerated, a.attstorage, pg_catalog.col_description(a.attrelid, a.attnum)
    FROM pg_catalog.pg_attribute a LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
    WHERE a.attrelid = @OID@ AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum'
	},
	PgDescriptionProbe{
		statement: "select a.attname,
  pg_catalog.format_type(a.atttypid, a.atttypmod),
  case when a.attnum <= (select i.indnkeyatts from pg_catalog.pg_index i where i.indexrelid = @oid@) then 'yes' else 'no' end as is_key,
  pg_catalog.pg_get_indexdef(a.attrelid, a.attnum, true) as indexdef,
  a.attstorage,
  case when a.attstattarget=-1 then null else a.attstattarget end as attstattarget
from pg_catalog.pg_attribute a
where a.attrelid = @oid@ and a.attnum > 0 and not a.attisdropped
order by a.attnum"
		lowered:   "SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod),
    CASE WHEN a.attnum <= i.indnkeyatts THEN 'yes' ELSE 'no' END AS is_key,
    pg_catalog.pg_get_indexdef(a.attrelid, a.attnum, TRUE) AS indexdef,
    a.attstorage, CASE WHEN a.attstattarget = -1 THEN NULL ELSE a.attstattarget END AS attstattarget
    FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_index i ON i.indexrelid = a.attrelid
    WHERE a.attrelid = @OID@ AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum"
	},
	PgDescriptionProbe{
		statement: 'select pg_catalog.pg_get_viewdef(@oid@::pg_catalog.oid, true)'
		lowered:   'SELECT pg_catalog.pg_get_viewdef(CAST(@OID@ AS BIGINT), TRUE)'
	},
	PgDescriptionProbe{
		statement: "select r.rulename, trim(trailing ';' from pg_catalog.pg_get_ruledef(r.oid, true))
from pg_catalog.pg_rewrite r
where r.ev_class = @oid@ and r.rulename != '_return' order by 1"
		lowered:   "SELECT r.rulename, CAST(NULL AS VARCHAR(4096)) AS definition FROM pg_catalog.pg_rewrite r
    WHERE r.ev_class = @OID@ AND r.rulename <> '_RETURN' ORDER BY 1"
	},
]

// psql displays these read-only help results where it would normally show catalog rows.
fn pg_catalog_help(query string) ?string {
	statement := query.trim_space().trim_right(';').fields().join(' ')
	text := statement.to_lower_ascii()
	if text.starts_with('select n.nspname as "schema", p.proname as "name", pg_catalog.pg_get_function_result(p.oid) as "result data type", pg_catalog.pg_get_function_arguments(p.oid) as "argument data types", case p.prokind')
		&& text.contains('from pg_catalog.pg_proc p left join pg_catalog.pg_namespace n on n.oid = p.pronamespace')
		&& text.ends_with('order by 1, 2, 4') {
		return statement.replace('OPERATOR(pg_catalog.~)', '~').replace(' COLLATE pg_catalog.default', '')
	}
	if extensions := pg_psql_extension_listing(query) {
		return extensions
	}
	if text.starts_with('select n.nspname as "schema", c.relname as "name", case c.relkind')
		&& text.contains('as "column privileges", pg_catalog.array_to_string(array(')
		&& text.contains('as "policies" from pg_catalog.pg_class c left join pg_catalog.pg_namespace n on n.oid = c.relnamespace where c.relkind in')
		&& text.ends_with('order by 1, 2') {
		return "SELECT 'PostgreSQL object ACLs are not supported by PollyDB. To inspect PollyHub grants, run SELECT * FROM POLLY_GRANTS(''dbname'').' AS \"PollyDB\" FROM singlerow"
	}
	return none
}

const pg_psql_extension_prefix = 'select e.extname as "name", e.extversion as "version", '
const pg_psql_extension_source = ' from pg_catalog.pg_extension e left join pg_catalog.pg_namespace n on n.oid = e.extnamespace left join pg_catalog.pg_description '
const pg_psql_extension_class = "classoid = 'pg_catalog.pg_extension'::pg_catalog.regclass"

fn pg_psql_extension_listing(query string) ?string {
	source := pg_browser_normalize(query)
	text := source.to_lower_ascii()
	legacy := pg_psql_extension_prefix + 'n.nspname as "schema", c.description as "description"'
		+ pg_psql_extension_source + 'c on c.objoid = e.oid and c.' + pg_psql_extension_class
	current := pg_psql_extension_prefix
		+ 'ae.default_version as "default version",n.nspname as "schema", d.description as "description"'
		+ pg_psql_extension_source + 'd on d.objoid = e.oid and d.' + pg_psql_extension_class
		+ ' left join pg_catalog.pg_available_extensions() ae(name, default_version, comment) on ae.name = e.extname'
	mut prefix := legacy
	mut version := ''
	if text.starts_with(current) {
		prefix = current
		// PollyDB has no server-side extension packages to supply a default version.
		version = 'CAST(NULL AS VARCHAR(4096)) AS "Default version", '
	}
	order := ' order by 1'
	if !text.starts_with(prefix) || !text.ends_with(order) {
		return none
	}
	tail := source[prefix.len..source.len - order.len]
	mut filter := ''
	if tail != '' {
		pattern_prefix := ' where e.extname operator(pg_catalog.~) '
		pattern_suffix := ' collate pg_catalog.default'
		lower := tail.to_lower_ascii()
		if !lower.starts_with(pattern_prefix) || !lower.ends_with(pattern_suffix) {
			return none
		}
		filter = ' WHERE ext.extname ~ ' + tail[pattern_prefix.len..tail.len - pattern_suffix.len]
	}
	return 'SELECT ext.extname AS "Name", ext.extversion AS "Version", ${version}n.nspname AS "Schema",
		CAST(NULL AS VARCHAR(4096)) AS "Description" FROM pg_catalog.pg_extension ext
		LEFT JOIN pg_catalog.pg_namespace n ON n.oid = ext.extnamespace${filter} ORDER BY 1'
}

// Match the full probe, allowing only the relation OID to vary. Other queries
// run through the usual parser without any rewrite.
fn pg_lower_table_description(query string) string {
	text := query.trim_space().trim_right(';').fields().join(' ').to_lower()
	if !text.contains('pg_catalog.pg_') {
		return query
	}
	mut signature := []u8{cap: text.len}
	mut oid := ''
	mut i := 0
	for i < text.len {
		if text[i] == `'` {
			mut end := i + 1
			for end < text.len && text[end] >= `0` && text[end] <= `9` {
				end++
			}
			if end > i + 1 && end < text.len && text[end] == `'` {
				current := text[i + 1..end]
				if current.len > 10 || current.u64() > u64(4294967295) || (oid != '' && current != oid) {
					return query
				}
				oid = current
				signature << '@oid@'.bytes()
				i = end + 1
				continue
			}
		}
		signature << text[i]
		i++
	}
	if oid != '' {
		actual := signature.bytestr()
		for probe in pg_table_description_queries {
			expected := probe.statement.fields().join(' ')
			if expected == actual {
				return probe.lowered.replace('@OID@', oid)
			}
			// Newer psql clients request the period flag even when connected
			// to a server that has no temporal keys.
			if probe.period_projection
				&& expected.replace_once('c2.reltablespace from', 'c2.reltablespace, false as conperiod from') == actual {
				return probe.lowered.replace_once('c.reltablespace\n', 'c.reltablespace, FALSE AS conperiod\n').replace('@OID@', oid)
			}
		}
	}
	return query
}
