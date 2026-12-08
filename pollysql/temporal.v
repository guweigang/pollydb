module pollysql

import storage
import vsql

fn temporal_storage_kind(typ vsql.SQLType) storage.SqlTemporalKind {
	return match typ {
		.is_date { .date }
		.is_time_without_time_zone { .time }
		.is_time_with_time_zone { .time_with_time_zone }
		.is_timestamp_without_time_zone { .timestamp }
		.is_timestamp_with_time_zone { .timestamp_with_time_zone }
		else { .none }
	}
}
