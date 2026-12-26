"""配布するワークフローのステップの run を、書かれたとおりに取り出して動かすテスト。

呼び出し側は @main を参照するので、ここの run の誤りは全リポジトリに即時に波及する。
"""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent


def step(workflow, job, name):
    doc = yaml.safe_load((ROOT / ".github/workflows" / workflow).read_text(encoding="utf-8"))
    found = [s for s in doc["jobs"][job]["steps"] if s.get("name") == name]
    assert len(found) == 1, f"{workflow} の {job} に「{name}」がちょうど 1 つ無い"
    return found[0]


def run_step(script, cwd, env=None):
    """GitHub Actions の既定のシェル（bash -e）で動かし、(終了コード, 出力, GITHUB_OUTPUT, GITHUB_ENV) を返す。"""
    with tempfile.TemporaryDirectory() as tmp:
        files = {k: Path(tmp, k) for k in ("GITHUB_OUTPUT", "GITHUB_ENV")}
        for f in files.values():
            f.touch()
        proc = subprocess.run(["bash", "-e", "-c", script], cwd=cwd, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              env={**os.environ, **{k: str(v) for k, v in files.items()}, **(env or {})})
        read = lambda k: dict(l.split("=", 1) for l in files[k].read_text().splitlines() if "=" in l)
        return proc.returncode, proc.stdout, read("GITHUB_OUTPUT"), read("GITHUB_ENV")


class TempDirTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)


class PrTriageWait(TempDirTest):
    def precheck(self, threads, fetch_rc=0):
        scripts = self.dir / "ci-standard/scripts/pr-triage"
        scripts.mkdir(parents=True)
        (self.dir / "threads.json").write_text(json.dumps(threads))
        fetch = scripts / "fetch-threads.sh"
        fetch.write_text(f'#!/bin/sh\ncat "{self.dir}/threads.json"\nexit {fetch_rc}\n')
        fetch.chmod(0o755)
        (scripts / "triage.py").symlink_to(ROOT / "scripts/pr-triage/triage.py")
        rc, out, outputs, _ = run_step(step("pr-triage.yml", "triage", "待つ必要があるかを判定")["run"], self.dir,
                                       {"REPO": "o/r", "PR": "1", "MIN_THREADS": "4"})
        self.assertEqual(rc, 0, out)
        return outputs["wait"]

    @staticmethod
    def bot(n, **over):
        return [{"id": str(i), "authorType": "Bot", "author": "devin", "body": "x", "isResolved": False, **over} for i in range(n)]

    def test_below_threshold_does_not_wait(self):
        self.assertEqual(self.precheck(self.bot(3)), "false")

    def test_at_threshold_waits(self):
        self.assertEqual(self.precheck(self.bot(4)), "true")

    def test_resolved_threads_do_not_count(self):
        self.assertEqual(self.precheck(self.bot(3) + self.bot(5, isResolved=True)), "false")

    def test_waits_when_threads_cannot_be_fetched(self):
        self.assertEqual(self.precheck([], fetch_rc=1), "true")

    def test_wait_step_follows_precheck(self):
        self.assertEqual(step("pr-triage.yml", "triage", "Bot のレビューが出そろうのを待つ")["if"],
                         "steps.precheck.outputs.wait == 'true'")


if __name__ == "__main__":
    unittest.main()
