"""Exit without deinit at each publication boundary, then reopen in a fresh process."""
from pathlib import Path
import os
import sqlite3
import subprocess
import tempfile
import uuid

for stage in ("contentWritten", "indexCommitted", "indexRemoved"):
    with tempfile.TemporaryDirectory() as workspace:
        name = str(uuid.uuid4())
        env = dict(os.environ, HARBOR_PROBE_TMP=str(Path(workspace).resolve()))

        def run(command):
            return subprocess.run([".build/debug/harbor-probe", command, stage, name],
                                  env=env, text=True, capture_output=True, timeout=30)

        seed = run("seed")
        assert seed.returncode == 0, seed.stderr
        root = Path(seed.stdout.strip())
        assert root.resolve().parent == Path(workspace).resolve(), root
        terminated = run("interrupt")
        assert terminated.returncode == 86, (terminated.returncode, terminated.stderr)
        count = 1 if stage == "indexRemoved" else 2
        assert len(list((root / "content").glob("*.blob"))) == count
        reopened = run("recover")
        assert reopened.returncode == 0, reopened.stderr
        with sqlite3.connect(root / "index.sqlite") as db:
            assert db.execute("PRAGMA integrity_check").fetchone() == ("ok",)
            names = {row[0] for row in db.execute("SELECT file FROM entries")}
            assert names == {p.name for p in (root / "content").glob("*.blob")}
        db.close()
        print(reopened.stdout.strip())
