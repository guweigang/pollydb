"""Exercise database-scoped control requests and the native transfer proxy."""
from pathlib import Path
import hashlib, urllib.request, urllib.error, time

def check_storage(web,base,sql,hybrid,state):
    public=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def refused(fn):
        try: fn()
        except urllib.error.HTTPError as err:
            assert err.code==403,err.code
            return
        raise AssertionError('cross-database capability accepted')
    def upload(blob):
        data=b'isolated bytes for '+(b'blob' if blob else b'file')
        path='files?db=empty_db'
        task=dict(key='sample.bin',total=len(data),branch='main',head=web('catalog?db=empty_db')['head'],blob=blob)
        task.update(web(path,dict(task,op='begin')))
        args=dict(task,op='signPart',number=1,sha256=hashlib.sha256(data).hexdigest())
        refused(lambda:web('files?db=studio',args))
        signed=web(path,args)
        assert 'polly-db=empty_db' in signed['url']
        def put(url):
            with public.open(urllib.request.Request(base+url,data,signed['headers'],method='PUT'),timeout=12) as r:
                return r.headers['etag']
        refused(lambda:put(signed['url'].replace('empty_db','studio')))
        etag=put(signed['url'])
        assert web(path,dict(task,op='parts'))['parts'][0]['etag']==etag
        done=web(path,dict(task,op='complete',parts=[etag]))
        if blob:
            info=web('catalog?db=empty_db')
            web('commit?db=empty_db',dict(action='insert',table=info['tables'][0]['sqlName'],key={},branch='main',
                head=info['head'],message='test staged blob',values={'id':'1','payload':{'ticket':done['ticket']}}))
            link=web('blob?db=empty_db&schema=public&table=assets',dict(op='download',key={'id':'1'},column='payload'))
        else:
            link=web(path,dict(key=task['key'],op='download'))
        with public.open(urllib.request.Request(base+link['head'],method='HEAD',headers={'Range':'bytes=2-8'}),timeout=12) as r:
            assert int(r.headers['content-length'])==len(data)
        refused(lambda:public.open(base+link['get'].replace('empty_db','studio')))
        with public.open(urllib.request.Request(base+link['get'],headers={'Range':'bytes=2-8'}),timeout=12) as r:
            assert r.status==206 and r.read()==data[2:9]
    sql('CREATE TABLE assets (id INTEGER PRIMARY KEY, payload BLOB)','empty_db')
    upload(False)
    upload(True)
    assert not web('files?db=studio',dict(op='list'))['files']
    assert web('files?db=empty_db',dict(op='list'))['files'][0]['key']=='sample.bin'
    status=web('storage?db=empty_db')
    assert status['mode']==('hybrid' if hybrid else 'local'),status
    if hybrid:
        # Seed a pre-hybrid local block in this disposable fixture only.
        managed=Path(state).parent/'meta'/'managed'
        root,=managed.glob('*/empty_db/.pollydb')
        blocks=root/'object-blobs'
        blocks.mkdir(exist_ok=True)
        sample=b'legacy content'
        (blocks/hashlib.sha256(sample).hexdigest()).write_bytes(sample)
        assert web('storage?db=empty_db')['local_files']==1
        primary=web('storage?db=studio')
        for _ in range(50):
            if not web('storage?db=empty_db')['gc_running']:break
            time.sleep(.1)
        for action in ['clear-cache','gc','start']:
            assert web('storage?db=empty_db',dict(action=action,confirm=action))['ok']
        for _ in range(60):
            status=web('storage?db=empty_db')
            if status['verified_at'] and not status['gc_running']:break
            time.sleep(.2)
        assert status['verified_files']==1 and status['verified_at'] and web('storage?db=studio')['verified_at']==primary['verified_at']==0,(status,primary)
        assert web('storage?db=studio')['gc_finished']==primary['gc_finished']
    print('Cross-database upload, resume, BLOB commit, signed HEAD/Range and storage isolation passed',flush=True)
