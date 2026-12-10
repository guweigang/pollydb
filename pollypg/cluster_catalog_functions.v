module pollypg

import json2
import vsql

// The numeric indices follow PostgreSQL's pg_enc ordering.
const pg_encoding_names = [
	'SQL_ASCII',
	'EUC_JP',
	'EUC_CN',
	'EUC_KR',
	'EUC_TW',
	'EUC_JIS_2004',
	'UTF8',
	'MULE_INTERNAL',
	'LATIN1',
	'LATIN2',
	'LATIN3',
	'LATIN4',
	'LATIN5',
	'LATIN6',
	'LATIN7',
	'LATIN8',
	'LATIN9',
	'LATIN10',
	'WIN1256',
	'WIN1258',
	'WIN866',
	'WIN874',
	'KOI8R',
	'WIN1251',
	'WIN1252',
	'ISO_8859_5',
	'ISO_8859_6',
	'ISO_8859_7',
	'ISO_8859_8',
	'WIN1250',
	'WIN1253',
	'WIN1254',
	'WIN1255',
	'WIN1257',
	'KOI8U',
	'SJIS',
	'BIG5',
	'GBK',
	'UHC',
	'GB18030',
	'JOHAB',
	'SHIFT_JIS_2004',
]

fn register_catalog_database_functions(mut db vsql.Connection) ! {
	for schema in ['', 'PG_CATALOG.'] {
		for typ in ['smallint', 'integer', 'bigint'] {
			db.register_function('${schema}pg_encoding_to_char(${typ}) varchar', pg_encoding_to_char)!
			db.register_function('${schema}array_length(varchar,${typ}) integer', pg_catalog_array_length)!
		}
		db.register_function('${schema}array_to_string(varchar,varchar) varchar', pg_catalog_array_to_string)!
	}
}

fn register_catalog_role_function(mut db vsql.Connection, lookup PgCatalogRoleName) ! {
	for schema in ['', 'PG_CATALOG.'] {
		for typ in ['oid', 'integer', 'smallint'] {
			db.register_function('${schema}pg_get_userbyid(${typ}) varchar',
				fn [lookup] (args []vsql.Value) !vsql.Value {
					if args[0].is_null {
						return vsql.new_null_value(.is_varchar)
					}
					oid := args[0].int_value()
					name, found := lookup(oid)!
					if found {
						return vsql.new_varchar_value(name)
					}
					return vsql.new_varchar_value('unknown (OID=${oid})')
				})!
		}
	}
}

fn pg_encoding_to_char(args []vsql.Value) !vsql.Value {
	if args[0].is_null {
		return vsql.new_null_value(.is_varchar)
	}
	encoding := args[0].int_value()
	return vsql.new_varchar_value(if encoding >= 0 && encoding < pg_encoding_names.len {
		pg_encoding_names[int(encoding)]
	} else {
		''
	})
}

// Render the PostgreSQL text form of a one-dimensional aclitem array. The
// grants are a compatibility projection, derived from Meta on each read.
fn pg_database_acl(database PgCatalogDatabase) string {
	grantor := '"polly.system"'
	mut items := []string{cap: database.connect_roles.len + 1}
	if database.public_connect {
		items << '=c/${grantor}'
	}
	for role in database.connect_roles {
		name := if role.bytes().all((it >= `a` && it <= `z`) || (it >= `0` && it <= `9`) || it == `_`) {
			role
		} else {
			'"' + role.replace('"', '""') + '"'
		}
		items << '${name}=c/${grantor}'
	}
	encoded := json2.encode(items)
	return '{' + encoded[1..encoded.len - 1] + '}'
}

// Catalog arrays are generated with every element quoted. For these ACL
// strings PostgreSQL's quoted element escaping matches JSON string escaping.
fn pg_catalog_array_items(array vsql.Value) ![]string {
	text := array.string_value()
	if text.len < 2 || text[0] != `{` || text[text.len - 1] != `}` {
		return error_with_code('expected a PostgreSQL catalog array', vsql.sqlstate_to_int('22P02'))
	}
	return json2.decode[[]string]('[' + text[1..text.len - 1] + ']') or {
		return error_with_code('invalid PostgreSQL catalog array', vsql.sqlstate_to_int('22P02'))
	}
}

fn pg_catalog_array_length(args []vsql.Value) !vsql.Value {
	if args[0].is_null || args[1].is_null || args[1].int_value() != 1 {
		return vsql.new_null_value(.is_integer)
	}
	items := pg_catalog_array_items(args[0])!
	return if items.len == 0 {
		vsql.new_null_value(.is_integer)
	} else {
		vsql.new_integer_value(items.len)
	}
}

fn pg_catalog_array_to_string(args []vsql.Value) !vsql.Value {
	if args[0].is_null || args[1].is_null {
		return vsql.new_null_value(.is_varchar)
	}
	return vsql.new_varchar_value(pg_catalog_array_items(args[0])!.join(args[1].string_value()))
}
