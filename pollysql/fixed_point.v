module pollysql

import storage
import vsql

fn fixed_storage_kind(typ vsql.SQLType) storage.SqlFixedKind {
	return match typ {
		.is_decimal { .decimal }
		.is_numeric { .numeric }
		else { .none }
	}
}
