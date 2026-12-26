# /// script
# requires-python = ">=3.10"
# dependencies = ["playwright==1.58.0", "openpyxl==3.1.5"]
# ///
"""Only for a DEV executable with synthetic data. The role grant stays in the temporary database."""

import os, subprocess, tempfile, time, sqlite3, datetime, zoneinfo, urllib.request, io, socket
from pathlib import Path
from playwright.sync_api import sync_playwright
from openpyxl import load_workbook

with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    port = str(sock.getsockname()[1])
base = "http://127.0.0.1:" + port
day = str(
    datetime.datetime.now(zoneinfo.ZoneInfo("Europe/Kyiv")).date()
    + datetime.timedelta(days=3)
)
exe = Path(os.environ["LEGKYI_E2E_BINARY"]).resolve()
with tempfile.TemporaryDirectory() as tmp:
    env = dict(
        HOME=tmp,
        LEGKYI_DATA_DIR=tmp,
        LEGKYI_BACKUPS_DIR=tmp + "/backups",
        LEGKYI_TEST_DATA="1",
        HOST="127.0.0.1",
        PORT=port,
        COOKIE_SECURE="0",
        TUNNEL_ENABLED="0",
        AUTO_UPDATE="0",
        PUBLIC_URL="",
        TELEGRAM_BOT_TOKEN="",
        TUNNEL_TOKEN="",
    )
    server = subprocess.Popen(
        [exe], cwd=tmp, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    try:
        for _ in range(70):
            try:
                urllib.request.urlopen(base + "/healthz", timeout=1).close()
                break
            except OSError:
                time.sleep(0.25)
        else:
            raise RuntimeError("server unavailable")
        with sqlite3.connect(tmp + "/reports.db") as db:
            assert db.execute("select count(*) from dev_test_data").fetchone()[0] > 0
            db.execute(
                "INSERT OR IGNORE INTO user_roles(user_id,role_id) SELECT b.id,r.role_id FROM users b JOIN user_roles r JOIN users a ON a.id=r.user_id WHERE a.login='test1' AND b.login='test-sklad'"
            )
        with sync_playwright() as play:
            b = play.chromium.launch(executable_path=os.environ.get("CHROMIUM_PATH"))

            def api(c, method, path, body=None):
                resp = c.request.fetch(
                    base + "/api/v1/" + path,
                    method=method,
                    data=body,
                    headers={"Origin": base, "X-Requested-With": "fetch"},
                )
                assert resp.ok, (resp.status, path, resp.text()[:240])
                return resp.json()

            def login(user):
                c = b.new_context(
                    viewport={"width": 390, "height": 844},
                    timezone_id="Europe/Kyiv",
                    reduced_motion="reduce",
                )
                api(c, "POST", "auth/test-login", {"login": user})
                return c

            a = login("test1")
            colleague = login("test-sklad")
            products = api(a, "GET", "orders/catalog")["goods"]
            cemetery = next(
                v["id"]
                for v in api(a, "GET", "orders/availability?date=" + day)["places"]
                if v["kind"] == "cemetery"
            )
            body = dict(
                service_date=day,
                deceased="Синтетичний Приклад",
                details=dict(
                    customer="Тест Клієнт",
                    certificate="1-СР №000000",
                    cemetery_id=cemetery,
                    burial_time="15:00",
                    service_address="МОРГ СМЕ",
                ),
                items=[dict(product_id=products[0]["id"], quantity=1)],
            )
            draft = api(a, "POST", "orders/drafts", body)
            oid = str(draft["id"])
            page = colleague.new_page()
            page.set_default_timeout(9000)
            try:
                page.goto(base + "/admin/orders/" + oid)
                page.wait_for_timeout(1500)
                for label in ["Не зараз", "Пізніше"]:
                    btn = page.get_by_role("button", name=label, exact=True)
                    if btn.count():
                        btn.first.click()
                page.get_by_role("textbox", name="№ договору").fill("RC-777")
                body["details"]["contract_no"] = "RC-777"
                page.get_by_role("button", name="Готово", exact=True).first.wait_for()
                with page.expect_response(
                    lambda resp: resp.url.endswith("/complete")
                ) as saved:
                    page.get_by_role("button", name="Готово", exact=True).first.click()
                placed = saved.value.json()
                assert placed["details"]["signer"] == "Т.Склад", placed["details"]
                body.update(
                    revision=placed["revision"],
                    reason="Уточнення",
                    items=[
                        dict(
                            id=i["id"],
                            product_id=i["product_id"],
                            quantity=i["quantity"],
                        )
                        for i in placed["items"]
                    ],
                )
                body["details"].update(row="9", signer="Підміна")
                corrected = api(a, "POST", "orders/" + oid + "/correction", body)
                assert corrected["details"]["signer"] == "Т.Склад"
                page.goto(base + "/print/order/" + oid)
                page.get_by_text("Т.Склад", exact=False).first.wait_for()
                x = colleague.request.get(
                    base + "/api/v1/orders/" + oid + "/contract.xlsx"
                )
                assert (
                    load_workbook(io.BytesIO(x.body()))["Договір"]["E82"].value
                    == "Т.Склад"
                )
                print("PASS 390px colleague placement, correction, print, E82")
            except Exception:
                print(page.url, page.locator("body").inner_text()[:1250])
                raise
            finally:
                b.close()
    finally:
        server.terminate()
        server.wait(timeout=15)
