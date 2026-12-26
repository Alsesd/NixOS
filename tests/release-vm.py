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
    deploy("candidate", "2-candidate")
    run("legkyi-rollback 1-fallback")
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
