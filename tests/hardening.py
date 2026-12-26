"""Run with python3 tests/hardening.py. Uses only temporary files, dry actions and loopback."""
import json
import os
import re
import subprocess
import tempfile
import textwrap
import threading
from http.client import HTTPConnection
from pathlib import Path

services = Path(__file__).resolve().parents[1] / 'modules/features/services'
monitor = (services / 'legkyi-monitor.nix').read_text()
parse = monitor[monitor.index('      backup_every='):monitor.index('      newest_backup_age_min()')]
panel = (services / 'legkyi-panel.nix').read_text().split(";} ''\n", 1)[1].split("\n    '';", 1)[0]
panel = textwrap.dedent(re.sub(r'\$\{[^}]+\}', 'fixture', panel))
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for raw, expected in [('08', 8), ('1440', 1440), ('1441', 60), ('', 60), ('123456789', 60),
                          ('-2', 60), ('0', 60), ('1+1', 60), ('0x10', 60), ('1 2', 60)]:
        (root / '.env').write_text('BACKUP_EVERY_MIN=' + raw + '\n')
        got = subprocess.check_output(['bash', '-euc', parse + 'echo "$backup_every"'], env=dict(os.environ, data=tmp))
        assert int(got) == expected, raw
    os.environ.update(PANEL_STATE=tmp, PANEL_DRY='1', PANEL_OPERATORS=tmp+'/operators',
                      PANEL_ALLOWED=tmp+'/readers', PANEL_APP_CURRENT=tmp+'/current', PANEL_APP_DIR=tmp,
                      PANEL_RELEASE_INFO=tmp+'/release')
    (root / 'readers').write_text('reader\noperator\n')
    (root / 'operators').write_text('operator\n')
    scope = {'__name__': 'fixture'}
    exec(compile(panel, 'panel.py', 'exec'), scope)
    for build in ['1-good', '2-failed', '3-live']:
        (root / build).mkdir()
        if build != '2-failed':
            (root / build / 'contract-v1').touch()
    assert scope['previous_build']('3-live') == '1-good'
    now = scope['now']()
    for summary, expected in [(f'{now} 1', 'unknown'), (f'{now} 0 incomplete 0', 'unknown'),
                              (f'{now-601} 7 complete 7', 'stale'), (f'{now} 6 complete 7', 'problems'),
                              (f'{now} 7 complete 7', 'ok')]:
        (root / 'summary').write_text(summary)
        assert scope['health']([])['state'] == expected, summary
    with scope['ThreadingHTTPServer'](('127.0.0.1', 0), scope['H']) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()

        def action(who='operator', method='POST', **extra):
            conn = HTTPConnection('127.0.0.1', server.server_port, timeout=3)
            conn.request(method, '/api/action', json.dumps({'name': 'restart_app', **extra}),
                         {'Content-Type': 'application/json', 'Tailscale-User-Login': who, 'X-Verb': 'POST'})
            response = conn.getresponse()
            obj = json.loads(response.read())
            conn.close()
            return response.status, obj

        assert action('reader')[0] == 403
        assert action(method='GET')[0] == 405
        code, obj = action(confirm=True)
        assert code == 409
        assert action(nonce=obj['nonce'], arg='different')[0] == 409
        token = action()[1]['nonce']
        assert action(nonce=token)[0] == 200
        assert action(nonce=token)[0] == 409
        token = action()[1]['nonce']
        (root / 'current').symlink_to('another')
        assert action(nonce=token)[0] == 409
        assert action(name='slide_clear')[0] == 403
        server.shutdown()
print('numeric settings, monitor states, HTTP authorization and challenge checks passed')

# Exercise the actual rename and EXIT trap sequence with a synthetic filesystem.
backup = (services / 'legkyi-backup.nix').read_text()
transaction = backup[backup.index('        active=false'):backup.index('        for _ in $(seq 1 30);')]
transaction = transaction.replace("${data}", '"$data"').replace("''${", "${")
for point in ['before', 'during', 'activate', 'commit', 'start', 'success']:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for directory in ['data/tunnel', 'aside/new/tunnel', 'aside/old/tunnel', 'work']:
            (root / directory).mkdir(parents=True)
        for f in ['reports.db', 'reports.db-wal', 'secret.key', 'tunnel/token']:
            (root / 'data' / f).write_text('original')
        for f in ['reports.db', 'secret.key', '.env']:
            (root / 'aside/new' / f).write_text('replacement')
        script = '''
        data=$PWD/data aside=$PWD/aside pending=$PWD/pending work=$PWD/work
        files=(reports.db reports.db-wal secret.key .env tunnel/token)
        systemctl() {
          echo "$1" >>events
          case "$1:$point" in stop:before|start:start) return 1;; esac
          return 0
        }
        mv() {
          case "$point:$3" in
            during:*/old/secret.key|activate:*/data/secret.key)
              point=failed
              return 1;;
          esac
          command mv "$@"
        }
        sync() { [ "$point" != commit ]; }
        ''' + transaction
        result = subprocess.run(['bash', '-euc', script], cwd=root, env=dict(os.environ, point=point))
        assert (result.returncode == 0) == (point == 'success'), point
        live = root / 'data'
        assert not (root / 'pending').exists()
        assert (root / 'events').read_text().endswith('start\n'), point
        if point in ['success', 'start']:
            assert (live / 'reports.db').read_text() == 'replacement'
            assert (root / 'aside/old/reports.db-wal').read_text() == 'original'
            assert not (live / 'tunnel/token').exists()
        else:
            for f in ['reports.db', 'reports.db-wal', 'secret.key', 'tunnel/token']:
                assert (live / f).read_text() == 'original', point
            assert not (live / '.env').exists()
print('restore compensation, WAL, absent-file and post-activation retention checks passed')

logic = monitor[monitor.index('        queue=()'):monitor.index('        # 1. service')]
logic = logic.replace("''${", "${").replace('${notify}', 'notify')
with tempfile.TemporaryDirectory() as tmp:
    state = Path(tmp)
    for n, outcome in enumerate(['fail', 'fail', 'ok'], 1):
        script = '''
        notify() { [ "$outcome" = ok ]; }
        dry=false verbose=false threshold=2 remind=21600
        ''' + logic + '''
        report app FAIL synthetic
        '''
        subprocess.run(['bash', '-euc', script], env=dict(os.environ, state=tmp, now=str(n), outcome=outcome), check=True)
        assert ('alerted=' + str(n if n == 3 else 0)) in (state / 'app').read_text()
        assert 'incomplete' in (state / 'summary').read_text()
        if n >= 2:
            assert (state / 'delivery-app').read_text().strip() == ('sent' if n == 3 else 'failed')
print('partial monitor publication and failed-then-acknowledged retry checks passed')
