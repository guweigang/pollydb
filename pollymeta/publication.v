module pollymeta

import crypto.sha256
import json2
import os

// Read only safe display fields. Publication never implies a SQL grant.
pub struct Publication {
pub:
	database    string
	oid         string
	owner       string
	description string
	license     string
	visibility  string
}

pub fn (registry Registry) public_profile(db Database, name string) ?Publication {
	if db.is_system || db.pg_oid <= 0 || db.engine != 'pollytree' || name == '' { return none }
	key := sha256.hexhash(db.pg_oid.str() + ':' + name)
	path := os.join_path(registry.root, 'publications', key + '.json')
	raw := os.read_file(path) or { return none }
	p := json2.decode[Publication](raw) or { return none }
	if p.visibility != 'public' || p.database != name || p.oid != db.pg_oid.str() || p.owner == '' {
		return none
	}
	return p
}
