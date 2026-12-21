module vsql

pub struct CatalogIndex {
pub:
	name    string
	columns []string
	method  string
}

pub struct CatalogConstraint {
pub:
	name               string
	kind               string
	columns            []string
	referenced_table   Identifier
	referenced_columns []string
	on_update          string
	on_delete          string
	check_expression   string
}

pub struct RelationDetails {
pub:
	indexes     []CatalogIndex
	constraints []CatalogConstraint
	defaults    map[string]string
}

pub struct CatalogRelation {
pub:
	table   Table
	details RelationDetails
}

interface RelationCatalogBackend {
	storage_engine() string
	relation_catalog() ![]CatalogRelation
	view_names() []Identifier
	sequence_definitions() []Sequence
}

// storage_engine reports the live backend, independent of database registration.
pub fn (conn CatalogConnection) storage_engine() string {
	if backend := conn.backend {
		if backend is RelationCatalogBackend {
			return backend.storage_engine()
		}
	}
	return ''
}

// A single SELECT can join several virtual catalogs backed by the same
// relations. Never carry this projection into another execution, even in a
// transaction: DDL and savepoint rollback can both change the schema.
pub fn (mut conn CatalogConnection) statement_relation_catalog() ![]CatalogRelation {
	if !conn.projecting_relations {
		return conn.relation_catalog()
	}
	if cached := conn.statement_relations {
		return cached
	}
	relations := conn.relation_catalog()!
	conn.statement_relations = relations
	return relations
}

// relation_catalog projects table metadata from the current backend snapshot.
pub fn (conn CatalogConnection) relation_catalog() ![]CatalogRelation {
	if backend := conn.backend {
		if backend is RelationCatalogBackend {
			return backend.relation_catalog()
		}
	}
	return conn.catalog_tables()!.map(CatalogRelation{ table: it })
}

pub fn (conn CatalogConnection) view_names() []Identifier {
	if backend := conn.backend {
		if backend is RelationCatalogBackend {
			return backend.view_names()
		}
	}
	return []
}

// listed_builtin_views excludes aliases and private sources used by SQL compatibility.
pub fn (conn CatalogConnection) listed_builtin_views() []Identifier {
	return conn.builtin_views.values().filter(it.listed).map(it.name)
}

pub fn (conn CatalogConnection) visible_view_names() []Identifier {
	mut names := conn.view_names()
	names << conn.listed_builtin_views()
	return names
}

// sequence_definitions reads the catalog without advancing or fetching counters.
pub fn (mut conn CatalogConnection) sequence_definitions() ![]Sequence {
	if backend := conn.backend {
		if backend is RelationCatalogBackend {
			return backend.sequence_definitions()
		}
	}
	return conn.storage.sequences()
}

pub fn (conn Connection) current_schema_name() string {
	return conn.current_schema
}
