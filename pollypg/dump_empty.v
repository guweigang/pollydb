module pollypg

// Only pg_dump's known inventory probes for PostgreSQL-only object kinds.
fn pg_dump_empty_catalog(query string) ?PgwireReply {
	for prefix, fields in {
		"select set_config(name, 'view, foreign-table', false) from pg_settings where name =":                                              'set_config'
		'select x.tableoid, x.oid, x.extname, n.nspname, x.extrelocatable, x.extversion,':                                                  'tableoid oid extname nspname extrelocatable extversion extconfig extcondition'
		'select classid, objid, refobjid from pg_depend where refclassid =':                                                                'classid objid refobjid'
		'select p.tableoid, p.oid, p.proname, p.prolang, p.pronargs,':                                                                      'tableoid oid proname prolang pronargs proargtypes prorettype proacl acldefault pronamespace proowner'
		'select tableoid, oid, typname, typnamespace, typacl, acldefault(':                                                                 'tableoid oid typname typnamespace typacl acldefault typowner typelem typrelid typrelkind typtype typisdefined typcategory typname_nsp'
		'select tableoid, oid, lanname, lanpltrusted, lanplcallfoid,':                                                                      'tableoid oid lanname lanpltrusted lanplcallfoid laninline lanvalidator lanacl acldefault lanowner'
		'select p.tableoid, p.oid, p.proname as aggname,':                                                                                  'tableoid oid aggname aggnamespace aggargs aggargtypes aggowner aggacl acldefault'
		'select tableoid, oid, oprname, oprnamespace, oprowner,':                                                                           'tableoid oid oprname oprnamespace oprowner oprkind oprleft oprright oprcode'
		'select tableoid, oid, amname, amtype, amhandler::':                                                                                'tableoid oid amname amtype amhandler'
		'select tableoid, oid, opcmethod, opcname, opcnamespace,':                                                                          'tableoid oid opcmethod opcname opcnamespace opcowner'
		'select tableoid, oid, opfmethod, opfname, opfnamespace,':                                                                          'tableoid oid opfmethod opfname opfnamespace opfowner'
		'select tableoid, oid, prsname, prsnamespace, prsstart::':                                                                          'tableoid oid prsname prsnamespace prsstart prstoken prsend prsheadline prslextype'
		'select tableoid, oid, tmplname, tmplnamespace, tmplinit::':                                                                        'tableoid oid tmplname tmplnamespace tmplinit tmpllexize'
		'select tableoid, oid, dictname, dictnamespace, dictowner,':                                                                        'tableoid oid dictname dictnamespace dictowner dicttemplate dictinitoption'
		'select tableoid, oid, cfgname, cfgnamespace, cfgowner,':                                                                           'tableoid oid cfgname cfgnamespace cfgowner cfgparser'
		'select tableoid, oid, fdwname, fdwowner, fdwhandler::':                                                                            'tableoid oid fdwname fdwowner fdwhandler fdwvalidator fdwacl acldefault fdwoptions'
		'select tableoid, oid, srvname, srvowner, srvfdw,':                                                                                 'tableoid oid srvname srvowner srvfdw srvtype srvversion srvacl acldefault srvoptions'
		'select oid, tableoid, defaclrole, defaclnamespace, defaclobjtype,':                                                                'oid tableoid defaclrole defaclnamespace defaclobjtype defaclacl acldefault'
		'select tableoid, oid, collname, collnamespace, collowner,':                                                                        'tableoid oid collname collnamespace collowner collencoding'
		'select tableoid, oid, conname, connamespace, conowner from pg_conversion':                                                         'tableoid oid conname connamespace conowner'
		'select tableoid, oid, castsource, casttarget, castfunc, castcontext,':                                                             'tableoid oid castsource casttarget castfunc castcontext castmethod'
		'select inhrelid, inhparent from pg_inherits':                                                                                      'inhrelid inhparent'
		'select tableoid, oid, trftype, trflang, trffromsql::':                                                                             'tableoid oid trftype trflang trffromsql trftosql'
		'select e.tableoid, e.oid, evtname, evtenabled, evtevent, evtowner,':                                                               'tableoid oid evtname evtenabled evtevent evtowner evttags evtfname'
		'select conrelid, confrelid from pg_constraint join pg_depend on (objid = confrelid)':                                              'conrelid confrelid'
		'select partrelid from pg_partitioned_table where (select c.oid from pg_opclass c':                                                 'partrelid'
		'select tableoid, oid, stxname, stxnamespace, stxowner, stxrelid,':                                                                 'tableoid oid stxname stxnamespace stxowner stxrelid stxstattarget'
		'select tableoid, oid, rulename, ev_class as ruletable,':                                                                           'tableoid oid rulename ruletable ev_type is_instead ev_enabled'
		'select pol.oid, pol.tableoid, pol.polrelid, pol.polname, pol.polcmd,':                                                             'oid tableoid polrelid polname polcmd polpermissive polroles polqual polwithcheck'
		'select p.tableoid, p.oid, p.pubname, p.pubowner, p.puballtables,':                                                                 'tableoid oid pubname pubowner puballtables pubinsert pubupdate pubdelete pubtruncate pubviaroot'
		'select tableoid, oid, prpubid, prrelid, pg_catalog.pg_get_expr(prqual,':                                                           'tableoid oid prpubid prrelid prrelqual prattrs'
		'select tableoid, oid, pnpubid, pnnspid from pg_catalog.pg_publication_namespace':                                                  'tableoid oid pnpubid pnnspid'
		'select s.tableoid, s.oid, s.subname, s.subowner, s.subconninfo,':                                                                  'tableoid oid subname subowner subconninfo subslotname subsynccommit subpublications subbinary substream subtwophasestate subdisableonerr subpasswordrequired subrunasowner suborigin suboriginremotelsn subenabled subfailover'
		"select provider, label from pg_catalog.pg_shseclabel where classoid = 'pg_catalog.pg_authid'::pg_catalog.regclass and objoid =":   'provider label'
		'select unnest(setconfig) from pg_db_role_setting where setdatabase = 0 and setrole = (select oid from pg_roles where rolname =':   'unnest'
		'select ur.rolname as role, um.rolname as member, ug.rolname as grantor, a.roleid as roleid,':                                      'role member grantor roleid memberid grantorid admin_option inherit_option set_option'
		'select parname, pg_catalog.pg_get_userbyid(10) as parowner, paracl,':                                                              'parname parowner paracl acldefault'
		'select oid, spcname, pg_catalog.pg_get_userbyid(spcowner) as spcowner,':                                                           'oid spcname spcowner pg_tablespace_location spcacl acldefault array_to_string shobj_description'
		'with recursive w as ( select d1.objid, d2.refobjid, c2.relkind as refrelkind from pg_depend':                                      'objid refobjid'
		'select oid, lomowner, lomacl, acldefault(':                                                                                        'oid lomowner lomacl acldefault'
		"select provider, label from pg_catalog.pg_shseclabel where classoid = 'pg_catalog.pg_database'::pg_catalog.regclass and objoid =": 'provider label'
		'select description, classoid, objoid, objsubid from pg_catalog.pg_description':                                                    'description classoid objoid objsubid'
		'select label, provider, classoid, objoid, objsubid from pg_catalog.pg_seclabels':                                                  'label provider classoid objoid objsubid'
	} {
		if query.starts_with(prefix) {
			return dump_result(fields, [])
		}
	}
	return none
}
