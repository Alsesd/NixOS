"""Exercise three pinned binaries against a temporary SQLite database and local HTTP only."""

import contextlib
import http.cookiejar
import json
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request

artifacts = Path(sys.argv[1]).resolve()
with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
base = f"http://127.0.0.1:{port}"


@contextlib.contextmanager
def running(name):
    env = dict(
        LEGKYI_DATA_DIR=work,
        LEGKYI_BACKUPS_DIR=work + "/backups",
        HOST="127.0.0.1",
        PORT=str(port),
        DEMO="1",
        ADMIN_PASSWORD="Fixture-Admin1",
        COOKIE_SECURE="0",
        AUTO_UPDATE="0",
        TUNNEL_ENABLED="0",
        REMINDER_AT="off",
        HOME=work,
    )
    server = subprocess.Popen(
        [artifacts / name], cwd=work, env=env, stdout=subprocess.DEVNULL
    )
    try:
        for _ in range(120):
            if server.poll() is not None:
                raise RuntimeError(f"{name} startup failed")
            try:
                urllib.request.urlopen(base + "/healthz", timeout=2).close()
                break
            except OSError:
                time.sleep(0.25)
        else:
            raise RuntimeError("health timeout")
        yield
    finally:
        server.terminate()
        server.wait(timeout=30)


def payment(kind):
    client = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
    )
    for path, body in [
        ("auth/login", {"login": "store1", "password": "Store1-demo"}),
        ("orders/901/payment", {"payment": kind, "receipt_no": "021"}),
    ]:
        request = urllib.request.Request(
            base + "/api/v1/" + path,
            json.dumps(body).encode(),
            {
                "Origin": base,
                "Content-Type": "application/json",
                "X-Requested-With": "fetch",
            },
        )
        with client.open(request, timeout=10) as response:
            assert response.status == 200


with tempfile.TemporaryDirectory() as work:
    with running("legacy"):
        pass
    db = sqlite3.connect(work + "/reports.db")
    assert not db.execute(
        "SELECT 1 FROM sqlite_master WHERE name='data_compat'"
    ).fetchone()
    db.executescript("""
        INSERT INTO roles(id,name,scope) VALUES(901,'Synthetic desk','organisation');
        INSERT INTO role_permissions VALUES(901,'orders.create');
        INSERT INTO user_roles SELECT id,901 FROM users WHERE login='store1';
        INSERT INTO orders(id,organisation_id,status,service_date,created_at,updated_at,details)
          SELECT 901,organisation_id,'placed','2026-11-15',1,1,'{"contract_no":"901","signer":"A.B","extension":{"id":9007199254740993}}'
          FROM users WHERE login='store1';
        INSERT INTO products(id,name,price_cents,active,archived,free_price) VALUES(901,'Synthetic',100,1,0,1);
        INSERT INTO order_items(order_id,position,kind,product_id,name,unit_price_cents,quantity) VALUES(901,0,'goods',901,'Synthetic',1250,2);
        INSERT INTO reports(id,store_id,period,status) SELECT 901,organisation_id,'2020-01','submitted' FROM users WHERE login='store1';
        INSERT INTO report_days(report_id,day,status) VALUES(901,'2020-01-01','submitted');
        INSERT INTO report_day_items(report_id,day,product_id,unit_price_cents,quantity) VALUES(901,'2020-01-01',901,100,500);
        INSERT INTO report_items(report_id,product_id,quantity,unit_price_cents) VALUES(901,901,500,100);
    """)
    for build, method in [
        ("candidate", "cash"),
        ("fallback", "cashless"),
        ("candidate", "cash"),
    ]:
        with running(build):
            payment(method)
        assert db.execute("SELECT min_read,min_write FROM data_compat").fetchone() == (
            1,
            1,
        )
        fields = json.loads(
            db.execute("SELECT details FROM orders WHERE id=901").fetchone()[0]
        )
        assert (
            fields["contract_no"],
            fields["signer"],
            fields["payment"],
            fields["extension"]["id"],
        ) == ("901", "A.B", method, 9007199254740993)
        assert db.execute(
            "SELECT price_mode,unit_price_cents,quantity FROM order_items WHERE order_id=901"
        ).fetchone() == (-1, 1250, 2)
        for table in ["report_items", "report_day_items"]:
            assert db.execute(
                f"SELECT price_mode,unit_price_cents*quantity FROM {table} WHERE report_id=901"
            ).fetchone() == (-1, 50000)
        assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
        print(
            build,
            method,
            "preserved signer, unknown fields, line price and unresolved history",
        )
    db.close()
