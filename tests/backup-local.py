"""Run extracted backup hooks against a disposable local restic repository. No host credentials."""

from pathlib import Path
import subprocess, os, sqlite3, tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as d:
    t = Path(d)
    for name in ["state", "data/app/test", "conf", "bin"]:
        (t / name).mkdir(parents=True)
    (t / "data/app/current").symlink_to("test")
    (t / "data/app/test/legkyi").write_text("synthetic executable")
    (t / "data/app/test/legkyi").chmod(0o700)
    (t / "data/secret.key").write_text("synthetic")
    (t / "doc").write_text("fixture")
    db = sqlite3.connect(t / "data/reports.db")
    db.execute("create table fixture (n integer)")
    db.execute("insert into fixture values(42)")
    db.commit()
    (t / "bin/sqlite3").write_text("""#!/usr/bin/env python3
import sqlite3,sys,shlex
db=sqlite3.connect(sys.argv[1])
sql=sys.argv[2]
if sql.startswith('.backup'):db.backup(sqlite3.connect(shlex.split(sql)[1]))
else:print(db.execute(sql).fetchone()[0])
""")
    (t / "bin/sqlite3").chmod(0o700)
    env = dict(
        HOME=d,
        RESTIC_PASSWORD="disposable-synthetic-fixture",
        RESTIC_REPOSITORY=d + "/repo",
        RESTIC_CACHE_DIR=d + "/cache",
        PATH=d + "/bin:" + os.environ["PATH"],
    )
    mod = (root / "modules/features/services/legkyi-backup.nix").read_text()

    def run(script, want=0):
        for k, v in dict(
            state=t / "state",
            data=t / "data",
            kit=t / "state/kit",
            conf=t / "conf",
            restoreDoc=t / "doc",
            **{"config.networking.hostName": "fixture", "pkgs.coreutils": "/usr"}
        ).items():
            script = script.replace("${" + k + "}", str(v))
        script = script.replace("''${", "${").replace(
            "/run/legkyi-snapshot.lock", d + "/lock"
        )
        p = subprocess.run(["bash", "-euc", script], cwd=t, env=env)
        assert p.returncode == want, (script, p.returncode)

    def code(name):
        return (
            mod.split("    " + name + " = pkgs.write", 1)[1]
            .split("''\n", 1)[1]
            .split("\n      '';" if name != "uploaded" else "\n    '';", 1)[0]
        )

    run("restic init")
    for idx, change in enumerate([None, "data/.tunnel-default-applied", "conf/r2.env"]):
        if change:
            (t / change).write_text("fixture" + str(idx))
        run(code("due"))
        run(code("stage"))
        run(code("due"))
        run("restic backup --host fixture --tag legkyi state/kit")
        run(code("uploaded"))
        run(code("due"), 1)
    run(next(line for line in mod.splitlines() if "restic forget --host" in line))
    run("restic check --read-data && restic restore latest --target recovered")
    check = sqlite3.connect(t / "recovered/state/kit/data/reports.db")
    assert check.execute("select n from fixture").fetchone() == (42,)
    assert (t / "recovered/state/kit/backup-config/r2.env").read_text() == "fixture2"
    print(
        "PASS synthetic stage, due, pending upload, skip, settings changes, weekly retention command, integrity and restore"
    )
