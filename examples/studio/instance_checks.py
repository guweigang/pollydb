import time,urllib.error

def instance_checks(web,sql,hybrid):
    def run(action,item=None,**kwargs):
        if item:kwargs.update(database=item['name'],oid=item['oid'],confirm=item['name'])
        key=web('instance',dict(action=action,**kwargs))['id']
        for i in range(120):
            result=web('instance?id='+key)
            if not result.get('pending'):return result
            time.sleep(.1)
        raise AssertionError('job timeout')
    def by_name(name):
        return next(t for t in run('overview')['items'] if t['name']==name)
    run('create-local',destination='local_files')
    assert web('storage?db=local_files')['mode']=='local'
    src=by_name('empty_db')
    run('detach',src)
    assert by_name('empty_db')['state']=='detached'
    assert 'empty_db' not in web('matrix')['names']
    run('attach',src)
    assert by_name('empty_db')['oid']==src['oid']
    assert src['managed'] and src['metrics']['commits']>=2
    if hybrid:
        primary=by_name('studio')['policy']
        policy=dict(cache_bytes=16777216,interval=3600,quarantine=86400,automatic=False)
        run('policy',src,policy=policy)
        assert by_name('empty_db')['policy']==policy
        assert by_name('studio')['policy']==primary
    backup=run('backup',src)['name']
    run('clone',src,destination='cloned_db')
    run('import',src,destination='restored_db',backup=backup)
    for name in ['cloned_db','restored_db']:
        assert int(sql("SELECT OCTET_LENGTH(payload) FROM assets WHERE id=1",name))>0
        assert web('files?db='+name,dict(op='list'))['files'][0]['key']=='sample.bin'
    clone=by_name('cloned_db')
    run('rename',clone,destination='renamed_db')
    renamed=by_name('renamed_db')
    assert clone['oid']==renamed['oid']
    assert web('catalog?db=renamed_db')['database']=='renamed_db'
    run('archive',renamed)
    assert by_name('renamed_db')['state']=='archived'
    try:web('catalog?db=renamed_db')
    except urllib.error.HTTPError as e:assert e.code==403
    else:raise AssertionError('archived database still accessible')
    run('delete',renamed)
    assert by_name('renamed_db')['state']=='deleted'
    run('restore',renamed)
    assert sql('SELECT id FROM assets','renamed_db')=='1'
    assert 'renamed_db' in web('matrix')['names']
    print('Lifecycle, backup, clone, BLOB restore and policy isolation passed',flush=True)
