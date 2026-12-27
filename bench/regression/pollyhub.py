"""Opt-in SQL Console acceptance. No credentials or row data in reports."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import math
import os
from pathlib import Path
import re
import ssl
import threading
import time
from urllib.parse import urlsplit

def pct(values, fraction=.95):
    return sorted(values)[math.ceil(fraction*len(values))-1]


LOCAL = 'http://127.0.0.1:19874'
PRODUCTION = 'https://hub.pollydb.com'
SQL = 'SELECT id, customer_id, product_id, quantity FROM public.orders ORDER BY id'
ROUTE = '/admin/api/sql?db=studio&branch=main'


def request(origin, path, payload, cookie='', context=None):
    target = urlsplit(origin)
    headers = {'Content-Type': 'application/json', 'Origin': origin, 'X-Studio': 'query'}
    if cookie:
        headers['Cookie'] = cookie
    if path == ROUTE:
        headers['X-Studio-Timing'] = '1'
    if target.scheme == 'https':
        conn = http.client.HTTPSConnection(target.hostname, timeout=15, context=context)
    else:
        conn = http.client.HTTPConnection(target.hostname, target.port, timeout=15)
    raw = json.dumps(payload)
    try:
        start = time.perf_counter_ns()
        conn.request('POST', path, raw, headers)
        res = conn.getresponse()
        body = res.read()
        elapsed = (time.perf_counter_ns()-start)/1e6
        timing = res.getheader('X-PollyDB-Timing') or res.getheader('Server-Timing', '')
        sql = re.search(r'\bpg_statement;dur=([\d.]+)', timing)
        return (res.status, elapsed, float(sql[1]) if sql else None,
                res.getheader('Set-Cookie', '').split(';')[0], body)
    finally:
        conn.close()


def rows(body):
    data = json.loads(body)['rows']
    if (not isinstance(data, list) or len(data) != 4 or
            any(not isinstance(row, (list, dict)) or len(row) != 4 for row in data)):
        raise ValueError('Expected the four-row orders fixture')
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin', choices=[LOCAL, PRODUCTION], default=LOCAL)
    parser.add_argument('--rounds', type=int, default=54)
    parser.add_argument('--out', type=Path, default=Path('pollyhub.json'))
    args = parser.parse_args()
    if not 1 <= args.rounds <= 200:
        parser.error('rounds must be between 1 and 200')
    origin = args.origin
    context = ssl.create_default_context()
    if not all(os.getenv(key) for key in ('POLLYHUB_USER','POLLYHUB_PASSWORD')):
        parser.error('Set POLLYHUB_USER and POLLYHUB_PASSWORD for the selected instance')
    login = {'user': os.environ['POLLYHUB_USER'], 'password': os.environ['POLLYHUB_PASSWORD']}
    status, _, _, cookie, _ = request(origin, '/admin/api/login?db=studio', login, context=context)
    if status != 200 or not cookie:
        raise SystemExit(f'Login failed (HTTP {status})')
    results = {}
    failed = False
    try:
        def query():
            return request(origin, ROUTE, {'sql': SQL}, cookie, context)
        status, _, _, _, body = query()
        if status != 200:
            raise SystemExit(f'Fixture unavailable (HTTP {status})')
        expected = rows(body)

        def one(barrier):
            barrier.wait(timeout=10)
            try:
                code, latency, sql, _, payload = query()
                if code == 200 and rows(payload) == expected:
                    return '200', latency, sql
                return ('wrong_result' if code == 200 else str(code)), None, None
            except (OSError, http.client.HTTPException):
                return 'transport_error', None, None
            except (KeyError, TypeError, ValueError):
                return 'invalid_result', None, None

        for width in (3, 6):
            samples = []
            start = None
            with ThreadPoolExecutor(width) as pool:
                for i in range(args.rounds+2):
                    barrier = threading.Barrier(width)
                    if i == 2:
                        start = time.perf_counter()
                    batch = list(pool.map(one, [barrier]*width))
                    if i < 2:
                        if any(r[0] != '200' for r in batch):
                            raise SystemExit('Warm-up failed')
                        continue
                    samples.extend(batch)
                    if i < args.rounds+1:
                        time.sleep(.11)
                duration = time.perf_counter()-start
            status = Counter(r[0] for r in samples)
            ok = [r[1] for r in samples if r[0] == '200']
            sql = [r[2] for r in samples if r[2] is not None]
            report = {'requests': len(samples), 'status': dict(status), 'http_502': status['502'],
                      'successful_rps_including_spacing': len(ok)/duration,
                      'sql_samples': len(sql), 'sql_p95_ms': pct(sql) if sql else None,
                      **{f'p{p}_ms': pct(ok,p/100) if ok else None for p in (50,95,99)}}
            results[width] = report
            print(width, report, flush=True)
            failed |= len(ok) != len(samples)
    finally:
        logout = request(origin, '/admin/api/logout', {}, cookie, context)[0]
        args.out.write_text(json.dumps({'origin': origin, 'logout': logout, 'results': results}, indent=2)+'\n')
        if logout not in (200, 204):
            raise SystemExit(f'Logout failed (HTTP {logout})')
    if os.getenv('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as stream:
            print('|Concurrency|Requests|Failed|502|504|Transport errors|P50 ms|P95 ms|P99 ms|SQL P95 ms|', file=stream)
            print('|' + '---:|'*10, file=stream)
            for width, result in results.items():
                counts = result['status']
                failures = result['requests'] - counts.get('200', 0)
                print('', width, result['requests'], failures, result['http_502'],
                      counts.get('504', 0), counts.get('transport_error', 0),
                      *[result[k] for k in ('p50_ms', 'p95_ms', 'p99_ms', 'sql_p95_ms')],
                      '', sep='|', file=stream)
    if failed:
        raise SystemExit('SQL acceptance failed')


if __name__ == '__main__':
    main()
