# /// script
# requires-python = ">=3.10"
# dependencies = ["playwright==1.58.0"]
# ///
"""Use a real worker and a stopped server to exercise offline recovery with a previous cache."""

import contextlib
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request

from playwright.sync_api import sync_playwright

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


with tempfile.TemporaryDirectory() as work, sync_playwright() as pw:
    browser = pw.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))
    ctx = browser.new_context(
        viewport=dict(width=390, height=844),
        has_touch=True,
        reduced_motion="reduce",
        timezone_id="Europe/Kyiv",
    )
    page = ctx.new_page()
    page.set_default_timeout(12000)
    with running("candidate"):
        page.goto(base + "/healthz")
        page.evaluate("""async () => {
          const cache=await caches.open("legkyi-zvit-v27-old");
          await cache.put('/static/app/assets/old-hash.js',new Response('old-byte'));
          await cache.put('/offline',new Response('outdated'));
        }""")
        page.goto(base + "/login")
        page.locator("#login-username").wait_for()
        page.wait_for_function("() => !!navigator.serviceWorker.controller")
        print(page.evaluate("async()=>await caches.keys()"))
    assert (
        page.evaluate(
            "async()=>await (await fetch('/static/app/assets/old-hash.js')).text()"
        )
        == "old-byte"
    )
    assert page.evaluate("async()=>await fetch('/api/v1/me').then(()=>false,()=>true)")
    res = page.goto(base + "/orders")
    assert (
        res.from_service_worker
        and "Перевірте мережу" in page.locator("body").inner_text()
    )
    with running("candidate"):
        page.goto(base + "/login")
        page.locator("#login-username").wait_for()
    print(
        "PASS browser activation, stale chunk, offline navigation, API isolation and reconnect"
    )
    browser.close()
