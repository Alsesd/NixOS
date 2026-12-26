# NixOS test driver. All data and accounts live only inside the disposable guest.
machine.start()
machine.wait_for_unit("multi-user.target")
run = machine.succeed
data = "/var/lib/legkyi"
db = data + "/reports.db"
app = data + "/app"
state = "/var/lib/legkyi-backup"
health = "curl -fsS --max-time 4 http://127.0.0.1:8000/healthz | grep ok"
run("cd /etc/release && sha256sum -c SHA256SUMS")
machine.fail("su -s /bin/sh operator -c 'sudo -n id'")
machine.fail("su -s /bin/sh legkyi-stage -c 'test -r /var/lib/legkyi'")


installer = run("readlink -f /run/current-system/sw/bin/legkyi-install").strip()
print(installer, run("sudo -l -U operator"))


def deploy(name: str, release: str) -> None:
    sha = run(f"cat /etc/release/{name}.sha").strip()
    approval = f"/run/legkyi-approvals/{sha}"
    command = f"su -s /bin/sh operator -c 'sudo -n {installer} {release} {sha} < /etc/release/{name}'"
    status, output = machine.execute(command + " 2>&1")
    assert status != 0 and "Missing independent approval" in output, output
    run(f"echo invalid >{approval}")
    status, output = machine.execute(command + " 2>&1")
    assert status != 0 and "differs from the approved digest" in output, output
    run(f"sha256sum </etc/release/{name} | cut -d' ' -f1 >{approval}")
    run(command)
    run(f"test ! -e {approval} && test $(readlink {app}/current) = {release}")
    run(health)


with subtest("bootstrap the previous main executable without a compatibility marker"):
    run(f"mkdir {app}/0-legacy && install -m755 /etc/release/legacy {app}/0-legacy/legkyi && ln -s 0-legacy {app}/current")
    run("systemctl start legkyi")
    machine.wait_until_succeeds(health)
    run("systemctl stop legkyi")
    run(f"sqlite3 {db} 'CREATE TABLE rc_probe(n INTEGER); INSERT INTO rc_probe VALUES(11)'")
    machine.fail(f"sqlite3 {db} 'SELECT * FROM data_compat'")

with subtest("upgrade legacy DB and reject an unmarked writer"):
    deploy("fallback", "1-fallback")
    run(f"sqlite3 -readonly {db} 'SELECT min_read,min_write FROM data_compat' | grep -Fx '1|1'")
    machine.fail("legkyi-rollback 0-legacy")
    run(f"test $(readlink {app}/current) = 1-fallback")
    run(f"sqlite3 {db} 'INSERT INTO rc_probe VALUES(31)'")

with subtest("exercise compatible fallback after new writes"):
    for i in range(6):
        run(f"mkdir {app}/1-rejected-{i}")
    deploy("candidate", "2-candidate")
    run(f"test -f {app}/1-fallback/contract-v1")
    run("legkyi-rollback")
    run(f"test $(readlink {app}/current) = 1-fallback")
    run(health)
    run(f"sqlite3 -readonly {db} 'SELECT sum(n) FROM rc_probe' | grep -Fx 42")
    run("legkyi-rollback 2-candidate")
    run(f"test $(readlink {app}/current) = 2-candidate")
    run(f"sqlite3 {db} 'UPDATE data_compat SET min_write=2'")
    machine.fail("legkyi-rollback 1-fallback")
    run(f"sqlite3 {db} 'UPDATE data_compat SET min_write=1'")

with subtest("restore real synthetic kit and reject damaged input"):
    run("legkyi-backup-stage")
    run(f"cp -r {state}/kit /tmp/corrupt && echo damaged >/tmp/corrupt/data/reports.db")
    machine.fail("legkyi-restore /tmp/corrupt")
    run(health)
    run(f"sqlite3 {db} 'INSERT INTO rc_probe VALUES(57)'")
    run(f"legkyi-restore {state}/kit")
    run(health)
    run(f"sqlite3 -readonly {db} 'SELECT sum(n) FROM rc_probe' | grep -Fx 42")
    run(f"sqlite3 -readonly {state}/restore.*/old/reports.db 'SELECT sum(n) FROM rc_probe' | grep -Fx 99")
    run("systemctl stop legkyi")
    run(f"touch {state}/restore-pending")
    machine.fail("systemctl start legkyi")
    machine.fail("legkyi-rollback 1-fallback")
    run(f"rm {state}/restore-pending && systemctl reset-failed legkyi && systemctl start legkyi")
    machine.wait_until_succeeds(health)

with subtest("privilege boundaries, binary transfer and delivery failure"):
    machine.fail("TELEGRAM_REQUIRE_ACK=1 telegram-notify -k fixture synthetic")
    machine.fail("su -s /bin/sh operator -c 'sudo -n systemctl stop legkyi'")
    run(health)
    run("mkdir -p /tmp/sample/scripts && cp /etc/release/fallback /tmp/sample/payload")
    run(
        "printf '%s\\n' 'set -eu' 'test $(id -u) != 0' 'test ! -r /var/lib/legkyi/reports.db' "
        "'test ! -e /run/wrappers/bin/sudo' 'test ! -e /home/operator/.private' "
        "'mkdir dist' 'cp payload dist/legkyi' >/tmp/sample/scripts/build.sh"
    )
    run("touch /home/operator/.private")
    run(
        "su -s /bin/sh operator -c 'cd /home/operator && cp -r /tmp/sample upstream && cd upstream && "
        "git init -b main && git add . && git -c user.name=test -c user.email=test@example.invalid commit -m fixture && "
        "git tag Soup.V1 && cd .. && git clone upstream EasyMourningReport'"
    )
    sha = run("su -s /bin/sh operator -c 'git -C /home/operator/upstream rev-parse HEAD'").strip()
    deploy_tag = "su -s /bin/sh operator -c 'legkyi-deploy --tag Soup.V1'"
    status, output = machine.execute(deploy_tag + " 2>&1")
    assert status != 0 and "Missing independent approval" in output, output
    cached = f"/home/operator/.cache/legkyi-candidates/{sha}-Soup.V1"
    run(f"cmp /etc/release/fallback {cached}")
    run(f"sha256sum </etc/release/fallback | cut -d' ' -f1 >/run/legkyi-approvals/{sha}")
    run(deploy_tag)
    run(f"test ! -e {cached} && cmp /etc/release/fallback {app}/current/legkyi")
    run(health)
    run("flock /run/legkyi-deploy.lock -c 'if legkyi-rollback 2-candidate; then exit 1; fi'")
    run(f"cmp /etc/release/fallback {app}/current/legkyi")

with subtest("failed restart restores the compatible writer without reversing data"):
    previous = run(f"readlink {app}/current").strip()
    run(f"sqlite3 {db} 'INSERT INTO rc_probe VALUES(101)'")
    run(
        f"touch {app}/2-candidate/reject-start && mkdir -p /run/systemd/system/legkyi.service.d && "
        f"printf '%s\\n' '[Service]' 'ExecStartPre=/run/current-system/sw/bin/test ! -e {app}/current/reject-start' "
        ">/run/systemd/system/legkyi.service.d/fixture.conf && systemctl daemon-reload"
    )
    status, output = machine.execute("legkyi-rollback 2-candidate 2>&1", timeout=160)
    assert status != 0 and f"Rolled back to {previous}" in output, output
    run(f"test $(readlink {app}/current) = {previous}")
    run(health)
    run(f"sqlite3 -readonly {db} 'SELECT sum(n) FROM rc_probe' | grep -Fx 143")
