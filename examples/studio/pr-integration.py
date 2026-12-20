"""Exercise the PR CLI, daemon, Workbench runtime and Studio with disposable data."""
import hmac, http.server, threading
import hashlib, http.cookiejar, json, os, pathlib, secrets, shutil, socket
import subprocess as sp, tempfile, time, urllib.request, urllib.error
from contextlib import ExitStack

root=pathlib.Path.cwd()
cli=os.path.abspath(os.getenv('TEST_POLLY','build/polly'))
daemon=os.path.abspath(os.getenv('TEST_POLLYD','build/pollyd'))
runtime=os.getenv('VHTTPD_BIN','/Applications/vhttpd-workbench.app/Contents/Resources/runtime/vhttpd')
admin,guest=(secrets.token_hex(20) for _ in range(2))

def port():
    with socket.socket() as s:
        s.bind(('127.0.0.1',0))
        return s.getsockname()[1]

def start(binary,config,port_number):
    proc=sp.Popen([binary,'--config',str(config)],cwd=d,env=env,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
    stack.callback(proc.wait,10)
    stack.callback(proc.terminate)
    for _ in range(120):
        if proc.poll() is not None: raise RuntimeError('Startup failed '+binary)
        try:
            with socket.create_connection(('127.0.0.1',port_number),1): return proc
        except OSError: time.sleep(.1)
    raise RuntimeError('Timeout '+binary)

def sql(q,db='studio',user='studio_admin',password=None):
    result=sp.run(['psql','-XwqAt','-v','ON_ERROR_STOP=1','-h','127.0.0.1','-p',str(pg),'-d',db,'-U',user],
                  input=q+';\n',text=True,capture_output=True,timeout=10,env={**env,'PGPASSWORD':password or admin})
    if result.returncode:raise RuntimeError(result.stderr.replace(guest,'***').replace(admin,'***'))
    return result.stdout.strip()

def pr(token,*args,fail=False):
    result=sp.run([cli,'pr',*args,'--json'],text=True,capture_output=True,timeout=20,env={**env,'POLLYHUB_TOKEN':token})
    if fail:
        assert result.returncode, args
        return
    if result.returncode:raise RuntimeError(result.stderr[:300])
    return json.loads(result.stdout)

def web(path,data=None):
    request=urllib.request.Request(weburl+'/admin/api/'+path,json.dumps(data).encode() if data else None,
            {'x-studio':'query','content-type':'application/json'})
    with browser.open(request,timeout=15) as r:return json.load(r)

with ExitStack() as stack:
    d=pathlib.Path(stack.enter_context(tempfile.TemporaryDirectory(prefix='pr-',dir='/tmp'))).resolve()
    pg,api,studio,ctl=port(),port(),port(),port()
    hook_secret=secrets.token_hex(32)
    deliveries=[]
    class Receiver(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_POST(self):
            raw=self.rfile.read(int(self.headers['Content-Length']))
            sig=hmac.new(hook_secret.encode(),raw,hashlib.sha256).hexdigest()
            assert hmac.compare_digest(self.headers['X-Hub-Signature-256'],'sha256='+sig)
            event=json.loads(raw)
            assert event['delivery']==self.headers['X-GitHub-Delivery']
            assert event['payload']['event']==self.headers['X-GitHub-Event']
            deliveries.append(event)
            self.send_response(503 if len(deliveries)==1 else 204)
            self.end_headers()
    receiver=stack.enter_context(http.server.HTTPServer(('127.0.0.1',0),Receiver))
    threading.Thread(target=receiver.serve_forever,daemon=True).start()
    stack.callback(receiver.shutdown)
    weburl=f'http://127.0.0.1:{studio}'
    env={**os.environ,'PR_TEST_SECRET':hook_secret,'POLLYTREE_META_DIR':str(d/'meta'),'STUDIO_STATE_DIR':str(d/'state'),
        'POLLY_REPO':f'http://127.0.0.1:{api}/repos/pollytree/studio','PGSSLMODE':'disable',
        'STUDIO_AUTH_DATABASE':'studio','STUDIO_AUTH_PGPORT':str(pg),
        'STUDIO_LOCAL_SYSADMIN':'studio_admin','STUDIO_DB_USER':'studio_admin','POLLYD_ADMIN_BRANCH':'main'}
    passfile=d/'pgpass'
    passfile.write_text(f'127.0.0.1:{pg}:postgres:studio_admin:{admin}\n')
    passfile.chmod(0o600)
    env["STUDIO_PG_CLIENT"]=str(root/"build/studio-pg")
    env.update(STUDIO_PUBLICATION_DIR=str(d/'meta/publications'),STUDIO_MANAGEMENT_PASSFILE=str(passfile))
    (d/'state').mkdir(mode=0o700)
    sp.run([cli,'init',str(d/'data')],env=env,check=True,stdout=sp.DEVNULL)
    sp.run([daemon,'auth-bootstrap','studio_admin'],input=admin+'\n',text=True,env=env,check=True,stdout=sp.DEVNULL)
    s3=port()
    env['STUDIO_S3_STUDIO_KEY']=secrets.token_hex(24)
    (d/'db.toml').write_text(f'''pg_port = {pg}
http_addr = "127.0.0.1:{api}"
[s3_api]
addr = "127.0.0.1:{s3}"
region = "us-east-1"
access_key_id = "studio-studio"
secret_env = "STUDIO_S3_STUDIO_KEY"
user = "studio_admin"
databases = "*"
[studio]
database = "studio"
state_dir = "{d}/state"
port = {studio}
webhook_url = "http://127.0.0.1:{receiver.server_port}/events"
webhook_secret_env = "PR_TEST_SECRET"
''')
    if os.getenv("TEST_MINIO"):
        mp=port()
        url=f"http://127.0.0.1:{mp}"
        access,secret=secrets.token_hex(8),secrets.token_hex(24)
        env.update(AWS_ACCESS_KEY_ID=access,AWS_SECRET_ACCESS_KEY=secret)
        server=sp.Popen([os.path.abspath(os.environ["TEST_MINIO"]),"server",str(d/'objects'),"--address",f"127.0.0.1:{mp}"],
            env={**env,"MINIO_ROOT_USER":access,"MINIO_ROOT_PASSWORD":secret,"MINIO_BROWSER":"off"},stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        stack.callback(server.wait,10)
        stack.callback(server.terminate)
        for _ in range(80):
            try:
                with urllib.request.urlopen(url+"/minio/health/ready",timeout=2):break
            except OSError:time.sleep(.1)
        sp.run(["curl","--noproxy","*","-fsS","--aws-sigv4","aws:amz:us-east-1:s3","--config","-","-X","PUT",url+"/test-blobs"],
            input=f'user = "{access}:{secret}"\n',text=True,check=True)
        with (d/'db.toml').open('a') as config:
            config.write(f"""
[blob_store]
backend = "s3"
bucket = "test-blobs"
managed_prefix = "managed"
region = "us-east-1"
endpoint = "{url}"
cache_dir = "{d}/cache"
[blob_store.gc]
enabled = true
exclusive_prefix = true
""")
    backend=['s3://test-blobs/primary'] if os.getenv("TEST_MINIO") else []
    sp.run([daemon,'attach','studio',str(d/'data'),*backend],env=env,check=True)
    dbproc=start(daemon,d/'db.toml',pg)
    sql('CREATE TABLE products (id INTEGER PRIMARY KEY, price INTEGER)')
    sql('INSERT INTO products VALUES (1, 100)')
    sql("CREATE USER reviewer WITH PASSWORD $1\n\\bind "+guest+" \\g\n","postgres")
    sql('GRANT READER ON DATABASE "studio" TO reviewer','postgres')
    if os.getenv("TEST_META_ATTACH"):
        sql('CREATE TABLE migration_check (id INTEGER PRIMARY KEY, payload BLOB)')
        sql("INSERT INTO migration_check VALUES (1, X'00FFA501')")
        before=sql("SELECT oid FROM pg_catalog.pg_database WHERE datname='studio'","postgres")
        assert before
        dbproc.terminate()
        dbproc.wait(timeout=10)
        cfg=d/'db.toml'
        if (d/'cache').is_dir():(d/'cache').rename(d/'cold-cache')
        dbproc=start(daemon,cfg,pg)
        assert sql('SELECT POLLY_BLOB_HEX(payload,CAST(1 AS INTEGER),CAST(3 AS INTEGER)) FROM migration_check')=='ffa501'
        assert before==sql("SELECT oid FROM pg_catalog.pg_database WHERE datname='studio'","postgres")
        assert sql("SELECT price FROM products",'studio','reviewer',guest)=='100'
        sql('DETACH DATABASE studio','postgres')
        assert not sql("SELECT oid FROM pg_catalog.pg_database WHERE datname='studio'","postgres")
        sql('ATTACH DATABASE studio','postgres')
        assert before==sql("SELECT oid FROM pg_catalog.pg_database WHERE datname='studio'","postgres")
        dbproc.terminate()
        dbproc.wait(timeout=10)
        dbproc=start(daemon,cfg,pg)
        assert sql("SELECT price FROM products",'studio','reviewer',guest)=='100'
        sql('DROP TABLE migration_check')
        folder=d/'meta/attachments/imported'
        folder.parent.mkdir()
        sp.run([cli,'init',str(folder)],env=env,check=True,stdout=sp.DEVNULL)
        sql('ATTACH DATABASE imported','postgres')
        sql('CREATE TABLE new_table (id INTEGER PRIMARY KEY)','imported')
        sql('INSERT INTO new_table VALUES (42)','imported')
        sql('DETACH DATABASE imported','postgres')
        dbproc.terminate()
        dbproc.wait(timeout=10)
        dbproc=start(daemon,cfg,pg)
        assert 'imported' not in sql('SELECT datname FROM pg_catalog.pg_database','postgres')
        sql('ATTACH DATABASE imported','postgres')
        assert sql('SELECT id FROM new_table','imported')=='42'
        sql('DETACH DATABASE imported','postgres')
        print('Adoption, attach, detach, identity, grants and restart passed',flush=True)
    oid=sql("SELECT oid FROM pg_catalog.pg_roles WHERE rolname='reviewer'")
    fork='studio_fork_'+hashlib.sha256(oid.encode()).hexdigest()
    sql('CREATE BRANCH '+fork+' FROM main')
    sql('SWITCH BRANCH '+fork+';\nUPDATE products SET price=120 WHERE id=1')
    sql('UPDATE products SET price=130 WHERE id=1')
    expiry=time.strftime('%Y-%m-%dT%H:%M:%SZ',time.gmtime(time.time()+600))
    token=sql(f"CREATE TOKEN tests UNTIL '{expiry}'",'postgres')
    reader=sql(f"CREATE TOKEN tests UNTIL '{expiry}'",'studio','reviewer',guest)
    shutil.copytree(root/'pollydb-studio',d/'app')
    objects=d/'app/objects.mjs'
    objects.write_text(objects.read_text().replace('127.0.0.1:19274',f'127.0.0.1:{s3}'))
    component=d/'app/component.toml'
    component.write_text(component.read_text().replace('port = 19874',f'port = {studio}').replace('127.0.0.1:19274',f'127.0.0.1:{s3}'))
    (d/'vhttpd.toml').write_text(f'''version = 2
include = ["app/component.toml"]
[server]
pid_file = "runtime.pid"
[listeners.admin]
protocol = "http"
transport = "tcp"
host = "127.0.0.1"
port = {ctl}
[control]
listener = "listener:admin"
token = "{secrets.token_hex(32)}"
[resources.db.pollydb]
kind = "pgsql"
host = "127.0.0.1"
port = {pg}
username = "studio_admin"
password = "{admin}"
database = "postgres"
pool_size = 2
options = {{socket = "{d}/db.sock", pool_name = "studio"}}
''')
    start(runtime,d/'vhttpd.toml',studio)
    browser=urllib.request.build_opener(urllib.request.ProxyHandler({}),urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    assert web('login',{'user':'studio_admin','password':admin})['ok']
    # A shared login never gives the Hub route Studio's management powers.
    def endpoint_status(client,path,post=False):
        req=urllib.request.Request(weburl+path,b'{}' if post else None,{'X-Studio':'query','Content-Type':'application/json'})
        try:
            with client.open(req,timeout=10) as r:return r.status
        except urllib.error.HTTPError as e:return e.code
    for route in ['users','storage','community','preview']:
        assert endpoint_status(browser,'/api/'+route)==403
    for route in ['schema','approve','merge','commit']:
        assert endpoint_status(browser,'/api/'+route,True)==403
    assert endpoint_status(browser,'/admin/api/dashboard')==403
    assert endpoint_status(browser,'/admin/api/reviews',True)==403
    for url,brand,absent in [('/?view=data','PollyHub','id="manageUsers"'),
                             ('/admin','PollyDB Studio','id="exploreLink"'),
                             ('/admin/community','PollyDB Studio','function registration('),
                             ('/','PollyHub','function settings(')]:
        with browser.open(weburl+url,timeout=12) as r:html=r.read().decode()
        assert '<title>'+brand+'</title>' in html and absent not in html,url
    print('Shared session, app pages and route boundaries passed')
    try:
        sql('ALTER USER studio_admin NOLOGIN','studio','reviewer',guest)
        raise AssertionError('guest could manage accounts')
    except RuntimeError as e:
        assert 'management connection' in str(e)
    try:
        sql('CREATE DATABASE forbidden_db ENGINE pollytree','postgres','reviewer',guest)
        raise AssertionError('reader could create a database directly')
    except RuntimeError as e:
        assert 'administrator' in str(e),str(e)
    from explore_checks import check_explore
    def check_apps():
        if os.getenv('STUDIO_APPS_BROWSER_TEST'):
            sp.run(['node',os.environ['STUDIO_APPS_BROWSER_TEST'],weburl],input=admin,text=True,check=True,timeout=90)
    check_explore(web,weburl,env['POLLY_REPO'],env['STUDIO_STATE_DIR'],sql,check_apps,lambda:pr(reader,'create','--title','Blocked',fail=True))
    primary_repo=env['POLLY_REPO']
    env['POLLY_REPO']=primary_repo.rsplit('/',1)[0]+'/fork_project'
    assert pr(token,'list')==[]
    pr(reader,'list',fail=True)
    sql('GRANT READER ON DATABASE fork_project TO reviewer','postgres')
    sql('CREATE BRANCH '+fork+' FROM main','fork_project')
    sql('SWITCH BRANCH '+fork+';\nINSERT INTO owned_table VALUES (123)','fork_project')
    secondary=pr(reader,'create','--title','Secondary change')
    assert web('reviews?db=fork_project')['requests'][0]['id']==secondary['id']
    assert not web('reviews')['requests']
    assert pr(token,'diff',secondary['id'])['tables']
    pr(token,'merge',secondary['id'],fail=True)
    pr(token,'approve',secondary['id'],'--version',str(secondary['version']))
    assert pr(token,'merge',secondary['id'])['merged']
    assert sql('SELECT id FROM owned_table','fork_project')=='123'
    env['POLLY_REPO']=primary_repo
    assert pr(reader,'list')==[]
    pr(reader,'create','--title','bad','--head','main',fail=True)
    item=pr(reader,'create','--title','Price change','--body','new price')
    contributor=urllib.request.build_opener(urllib.request.ProxyHandler({}),urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    endpoint=weburl+'/api/'
    with contributor.open(urllib.request.Request(endpoint+'login',json.dumps({'user':'reviewer','password':guest}).encode(),
            {'x-studio':'query','content-type':'application/json'}),timeout=10) as response:
        assert json.load(response)['ok']
    for route in ['catalog','users','community','database-requests','storage']:
        assert endpoint_status(contributor,'/admin/api/'+route)==403
    with contributor.open(endpoint+'dashboard',timeout=10) as response:
        workspace=json.load(response)
        assert workspace['comparison']=={'ahead':1,'behind':1}
        assert [r['id'] for r in workspace['requests']]==[item['id']]
        assert 'studio_fork_' not in json.dumps(workspace)
    if os.getenv('DASHBOARD_BROWSER_TEST'):
        sp.run(['node',os.environ['DASHBOARD_BROWSER_TEST'],weburl],input=guest,text=True,check=True,timeout=35)
    short=item['id'][:12]
    assert web('reviews')['requests'][0]['id']==item['id']
    pr(reader,'create','--title','duplicate',fail=True)
    assert pr(token,'list')[0]['id']==item['id']
    assert pr(token,'diff',short)['tables'][0]['source']['total']==1
    assert pr(reader,'diff',short,'--table','public.products')['changes'][0]['after']['price']=='120'
    pr(token,'merge',short,fail=True)
    plan=web('review?id='+item['id'])['plan']
    assert len(plan['conflicts'])==1
    assert len(pr(token,'view',short)['conflict_rows'])==1
    row=pr(reader,'diff',short,'--table','public.products')['changes'][0]
    pr(token,'comment',short,'--table','public.products','--key',row['key'],'--field','price','--body','Why?')
    thread=pr(reader,'comments',short)[0]['id']
    assert web('review?id='+item['id'])['request']['threads'][0]['id']==thread
    pr(reader,'reply',short,'--thread',thread,'--body','New price')
    pr(token,'resolve',short,'--thread',thread)
    pr(reader,'reopen-thread',short,'--thread',thread)
    assert not pr(token,'comments',short)[0]['resolved']
    pr(token,'resolve',short,'--thread',thread)
    pr(token,'request-changes',short,'--body','Clarify amount')
    pr(reader,'resubmit',short)
    pr(token,'reject',short,'--body','Not ready')
    pr(token,'reopen',short,fail=True)
    pr(reader,'reopen',short)
    pr(reader,'close',short)
    fresh=pr(reader,'reopen',short)
    choices=d/'choices.json'
    choices.write_text(json.dumps({plan['conflicts'][0]['ROW_KEY_HEX']:'SOURCE'}))
    pr(reader,'approve',short,'--choices',str(choices),fail=True)
    pr(token,'approve',short,'--version','1','--choices',str(choices),fail=True)
    pr(token,'approve',short,'--choices',str(choices),'--version',str(fresh['version']))
    assert pr(token,'reviews',short)[-1]['action']=='approved'
    assert web('review?id='+item['id'])['request']['status']=='approved'
    pr(reader,'merge',short,fail=True)
    stale=json.dumps({'sha':item['head']['sha'],'base_sha':plan['TARGET_COMMIT'],'version':item['version']}).encode()
    request=urllib.request.Request(env['POLLY_REPO']+'/pulls/'+short+'/merge',stale,
        {'Authorization':'Bearer '+token,'Content-Type':'application/json'},method='PUT')
    try:
        browser.open(request)
        raise AssertionError('stale merge unexpectedly allowed')
    except urllib.error.HTTPError as error:
        assert error.code==409
    assert sql('SELECT price FROM products WHERE id=1')=='130'
    assert pr(token,'merge',short)['merged']
    assert sql('SELECT price FROM products WHERE id=1')=='120'
    assert web('reviews')['requests'][0]['status']=='merged'
    assert not list((d/'state/pr-tickets').iterdir())
    assert pr(token,'list')==[]
    assert pr(token,'list','--state','closed')[0]['merged']
    pr(token,'merge',short,fail=True)
    sql('REVOKE TOKEN tests','studio','reviewer',guest)
    pr(reader,'list',fail=True)
    for _ in range(100):
        if any(e['payload']['action']=='merged' for e in deliveries): break
        time.sleep(.1)
    print('Signed webhook attempts',len(deliveries))
    assert deliveries[0]==deliveries[1]
    assert len(set(e['delivery'] for e in deliveries))==len(deliveries)-1
    assert 'New price' not in json.dumps(deliveries)
    assert all(e['database']=='studio' for e in deliveries)
    assert {'create','push','pull_request_review','pull_request_review_comment','pull_request'} <= {e['payload']['event'] for e in deliveries}
    assert {'merged','approved','pending','comment','resolve','withdrawn'} <= {e['payload']['action'] for e in deliveries}
    print('PR list/create/diff/merge, Studio approval, conflict resolution, access and repeat merge passed')
