# vsql

The SQL engine comes from the local vsql source tree and retains its MIT license.
PollyDB uses the storage interface in `backend.v` through the `pollysql` module.
The standalone in-memory SQL catalog also runs the SQL fixtures. File-backed
PollyDB catalogs are supplied through the storage interface. The PostgreSQL
simple-query adapter lives in `pollylink` and uses the public SQL connection API.

The checked-in `y.v` parser is generated from the grammar fragments in this
directory. From the repository root, regenerate it with:

```sh
v vsql/tools/generate-grammar.vsh
v run vsql/tools/vyacc.v -l -v '' -o vsql/y.v vsql/y.y
rm vsql/y.y
```
