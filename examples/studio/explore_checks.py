"""Publication and onboarding checks against the disposable PR integration fixture."""
import json, secrets, urllib.request, urllib.error, http.cookiejar, os, subprocess


def check_explore(web, base, repo, state, sql, check_apps, denied_pr):
    public = urllib.request.build_opener(urllib.request.ProxyHandler({}))

    def call(path, data=None, expected=200):
        url = base + path if path.startswith('/') else path
        req = urllib.request.Request(url, json.dumps(data).encode() if data else None,
                                     {'X-Studio':'query', 'Content-Type':'application/json'})
        try:
            with public.open(req, timeout=12) as r:
                assert r.status == expected, (path, r.status, expected)
                return json.load(r)
        except urllib.error.HTTPError as e:
            assert e.code == expected, (path, e.code, expected, e.read()[:140])

    call('/api/dashboard',expected=401)
    call('/api/catalog',expected=401)
    call('/guest/api/catalog',expected=404)
    for old,new in [('/guest','/?view=data'),('/guest?fork=mine','/?fork=mine&view=data'),('/dashboard','/')]:
        with public.open(base+old,timeout=10) as page:
            assert page.url==base+new and page.status==200, page.url

    def signup(op, expected=200, **fields):
        return call('/api/signup', dict(fields, op=op), expected)

    def settings(**changes):
        current = web('community')
        return web('community', dict(current['profile'], op='settings', **changes))

    assert call('/api/explore')['items'] == []
    call(repo, expected=404)
    call('/admin/api/community', expected=401)
    call('/api/sql', {'sql':'SELECT 1'}, 401)
    current = web('community')
    t = next(t for t in current['tables'] if t['name']=='public.products')
    prefix = '/api/explore?repo=pollytree%2Fstudio'
    call(prefix, expected=404)
    settings(visibility='public', tables=[], allTables=False, history=True, reviews=True)
    assert call(prefix)['tables']==[]
    settings(tables=[t['id']])
    assert [x['name'] for x in call(prefix)['tables']]==['public.products']
    settings(tables=[],allTables=True)
    assert call(repo)['visibility']=='public'
    call(repo+'/commits', expected=401)
    assert len(call('/api/explore')['items'])==1
    assert [x['name'] for x in call(prefix)['tables']]==['public.products']
    data = prefix+'&section=data&table='
    assert call(data+t['id'])['rows']==[['1','130']]
    call(data+'other', expected=404)
    assert len(call(prefix+'&section=history')['items'])>0
    assert call(prefix+'&section=reviews')['items']==[]
    check_apps()
    if os.getenv("EXPLORE_BROWSER_TEST"):
        subprocess.run(['node',os.environ['EXPLORE_BROWSER_TEST'],base],check=True,timeout=25)
    password=secrets.token_hex(18)
    signup('apply',422,user='first_guest')
    signup('apply',422,user='first_guest',password='short')
    account={'user':'first_guest','password':password}
    r=signup('apply',**account,reason='Test application')
    assert 'token' not in r and r['status']=='pending'
    from pathlib import Path
    record,=Path(state).glob('enroll-*/'+r['id']+'.json')
    assert password not in record.read_text() and 'proof' in json.loads(record.read_text())
    signup('apply',409,**account)
    signup('approve',403,id=r['id'])
    listing=json.dumps(web('community'))
    assert password not in listing and 'proof' not in listing
    call('/api/login',account,403)
    call('/api/login',dict(account,password=secrets.token_hex(18)),401)
    web('community',{'op':'approve','id':r['id']})
    call('/api/login',dict(account,password=secrets.token_hex(18)),401)
    assert call('/api/login',account)['ok']
    assert 'proof' not in json.loads(record.read_text())
    assert call('/api/login',account)['ok']
    call('/admin/api/login',account,403)
    rejected=signup('apply',user='not_approved',password=password)
    web('community',{'op':'reject','id':rejected['id']})
    call('/api/login',{'user':'not_approved','password':password},401)
    settings(registration='open')
    if os.getenv("OPEN_BROWSER_TEST"):
        subprocess.run(['node',os.environ['OPEN_BROWSER_TEST'],base],check=True,timeout=30)
    auto=signup('apply',user='open_guest',password=password)
    assert 'token' not in auto and auto['status']=='active'
    assert call('/api/login',{'user':'open_guest','password':password})['ok']
    settings(registration='invite', visibility='private')
    call(prefix, expected=404)
    call(data+t['id'],expected=404)
    call(repo, expected=404)
    signup('apply',403,user='not_invited')
    invite=web('community',{'op':'invite','user':'invited_guest'})
    assert signup('activate',token=invite['token'],password=password)['status']=='active'
    settings(registration='review',allowFork=False,allowPR=False)
    guest=urllib.request.build_opener(urllib.request.ProxyHandler({}),urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    def auth(path,data):
        req=urllib.request.Request(base+'/api/'+path,json.dumps(data).encode(),
                                   {'Content-Type':'application/json','X-Studio':'query'})
        with guest.open(req,timeout=10) as r:return json.load(r)
    assert auth('login',{'user':'first_guest','password':password})['ok']
    try:
        auth('branch',{'branch':'main','head':'test'})
        raise AssertionError('fork policy not applied')
    except urllib.error.HTTPError as e:
        assert e.code==403
    def read_guest(path):
        with guest.open(base+'/api/'+path,timeout=10) as r:return json.load(r)
    def denied(path,data):
        try:auth(path,data)
        except urllib.error.HTTPError as e:
            assert e.code==403
            return
        raise AssertionError('unexpected permission')
    denied('commit',{'branch':'main'})
    denied('files',{'branch':'main','op':'begin'})
    denied('commit?branch=someone_else',{'branch':'someone_else'})
    request=auth('database-requests',{'op':'apply','name':'fork_project','reason':'Independent dataset'})
    assert request['status']=='pending'
    approve={'op':'approve','id':request['id']}
    denied('database-requests',approve)
    assert web('database-requests')['items'][0]['user']=='first_guest'
    created=web('database-requests',approve)
    assert created['status']=='created',created
    assert sql("SELECT current_database()",'fork_project','first_guest',password)=='fork_project'
    sql('CREATE TABLE owned_table (id INTEGER PRIMARY KEY)','fork_project','first_guest',password)
    try:
        sql("SELECT current_database()",'fork_project','open_guest',password)
        raise AssertionError('another user could read a newly created database')
    except RuntimeError:
        pass
    assert 'fork_project' in sql('\\l\n','postgres')
    assert 'owned_table' in sql('\\c fork_project\n\\dt\n')
    secondary=web('catalog?db=fork_project')
    assert secondary['database']=='fork_project' and [t['name'] for t in secondary['tables']]==['owned_table']
    assert read_guest('catalog?db=fork_project')['database']=='fork_project'
    assert {d['name'] for d in read_guest('dashboard')['databases']}=={'studio','fork_project'}
    assert web('databases',{'name':'empty_db'})['name']=='empty_db'
    assert not web('catalog?db=empty_db')['tables']
    from multi_storage import check_storage
    check_storage(web,base,sql,bool(os.getenv('TEST_MINIO')),state)
    from instance_checks import instance_checks
    instance_checks(web,sql,bool(os.getenv('TEST_MINIO')))
    denied('branch?db=empty_db',{'branch':'main'})
    denied('branch?db=missing',{'branch':'main'})
    assert 'fork_project' not in str(call('/api/explore'))
    cfg=web('community?db=fork_project')
    web('community?db=fork_project',dict(cfg['profile'],op='settings',visibility='public',allTables=True))
    assert [p['database'] for p in call('/api/explore')['items']]==['fork_project']
    settings(visibility='public')
    assert {p['database'] for p in call('/api/explore')['items']}=={'studio','fork_project'}
    assert [t['name'] for t in call('/api/explore?repo=pollytree%2Ffork_project')['tables']]==['public.owned_table']
    assert web('users?db=fork_project')['database']=='fork_project'
    assert not web('reviews?db=fork_project')['requests']
    assert 'owned_table' not in str(web('catalog')['tables'])
    cfg=web('community?db=fork_project')
    web('community?db=fork_project',dict(cfg['profile'],op='settings',registration='open'))
    assert call('/api/signup?db=fork_project',dict(op='apply',user='secondary_reader',password=password))['status']=='active'
    assert sql('SELECT current_database()','fork_project','secondary_reader',password)=='fork_project'
    assert call('/api/login?db=fork_project',dict(user='secondary_reader',password=password))['ok']
    assert call('/api/login?db=fork_project',dict(user='open_guest',password=password))['ok']
    cfg=web('community?db=fork_project')
    web('community?db=fork_project',dict(cfg['profile'],op='settings',visibility='private',registration='review'))
    call('/api/explore?repo=pollytree%2Ffork_project',expected=404)
    settings(visibility='private')
    assert 'fork_project' not in sql('\\l\n','studio','open_guest',password)
    assert 'fork_project' in sql('\\l\n','studio','first_guest',password)
    print('Multi-database catalog, grants, publication and selection passed')
    assert read_guest('database-requests')['items'][0]['status']=='created'
    rejected=auth('database-requests',{'op':'apply','name':'rejected_db'})
    assert web('database-requests',{'op':'reject','id':rejected['id']})['status']=='rejected'
    assert auth('login',{'user':'first_guest','password':password})['ok']
    initial=read_guest('dashboard')
    assert initial['fork'] is None and not initial['allowFork'] and not initial['requests']
    denied_pr()
    settings(allowFork=True,allowPR=True)
    start={'branch':'main','head':initial['main']}
    own=auth('branch',start)['branch']
    assert auth('branch',start)['branch']==own
    workspace=read_guest('dashboard')
    assert workspace['fork']['head']==initial['main'] and workspace['comparison']=={'ahead':0,'behind':0}
    assert workspace['commits'] and own not in json.dumps(workspace)
    label='first_guest / '+workspace['database']
    assert read_guest('catalog')['forkLabels']=={own:label}
    assert web('catalog')['forkLabels'][own]==label
    for action,values in [('insert',{'id':'42','price':'100'}),('update',{'price':'200'}),('delete',{})]:
        info=read_guest('catalog?branch='+own)
        assert info['writable']
        assert auth('commit?branch='+own,{'head':info['head'],'branch':own,'action':action,'values':values,
          'table':info['tables'][0]['sqlName'],'key':{'id':'42'},'message':action})['ok']
    assert read_guest('catalog')['head']==initial['main']
    import hashlib
    path='files?branch='+own
    content=b'personal fork upload'
    task={'key':'fork-check.txt','total':len(content),'branch':own,'head':read_guest('catalog?branch='+own)['head']}
    task.update(auth(path,dict(task,op='begin')))
    signed=auth(path,dict(task,op='signPart',number=1,sha256=hashlib.sha256(content).hexdigest()))
    assert signed['url'].startswith('/studio/_parts?')
    with public.open(urllib.request.Request(base+signed['url'],content,signed['headers'],method='PUT'),timeout=12) as part:
        etag=part.headers['etag']
    assert auth(path,dict(task,op='complete',parts=[etag]))['commit']
    assert auth(path,{'op':'list','branch':own})['files'][0]['key']==task['key']
    assert not auth('files',{'op':'list','branch':'main'})['files']
    assert read_guest('catalog')['head']==initial['main']
    print('Explore, private/public visibility, registration policies and grant checks passed')
