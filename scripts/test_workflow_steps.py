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
        files["RUNNER_TEMP"] = Path(tmp)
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


class DocsOnly(TempDirTest):
    def git(self, *args):
        subprocess.run(["git", "-c", "merge.directoryRenames=false", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                       cwd=self.dir, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def write(self, *paths):
        for p in paths:
            (self.dir / p).parent.mkdir(parents=True, exist_ok=True)
            with (self.dir / p).open("a") as f:
                f.write(f"{p}\n" * 5)

    def docs_only(self, *changed, event="pull_request", merge=True, prepare=None):
        """base から PR を分け、base と合成したコミット（actions/checkout が PR で取るもの）で判定する。"""
        self.git("init", "-q", "-b", "main")
        self.write("src/app.ts", "docs/old.md")
        self.git("add", "-A"); self.git("commit", "-qm", "base")
        self.git("checkout", "-qb", "pr")
        self.write(*changed)
        if prepare:
            prepare()
        self.git("add", "-A"); self.git("commit", "-qm", "pr", "--allow-empty")
        if merge:
            self.git("checkout", "-q", "main")
            self.write("src/other.ts")  # PR の後に main が進んでも、PR の変更だけを見る
            self.git("add", "-A"); self.git("commit", "-qm", "main moved")
            self.git("merge", "-q", "--no-ff", "-m", "merge", "pr")
        rc, out, outputs, _ = run_step(step("node-ci.yml", "detect", "文書だけを変えた PR かを判定")["run"],
                                       self.dir, {"GITHUB_EVENT_NAME": event})
        self.assertEqual(rc, 0, out)
        return outputs["docs-only"]

    def test_docs_and_claude_settings(self):
        self.assertEqual(self.docs_only("README.md", "docs/設計/a b.md", "notes/x.md", ".claude/skills/s/run.sh"), "true")

    def test_code_mixed_in(self):
        self.assertEqual(self.docs_only("README.md", "src/app.ts"), "false")

    def test_markdown_used_as_content(self):
        self.assertEqual(self.docs_only("content/post.md"), "false")

    def test_non_markdown_under_docs(self):
        self.assertEqual(self.docs_only("docs/site.html"), "false")

    def test_workflow_change(self):
        self.assertEqual(self.docs_only(".github/workflows/ci.yml"), "false")

    def test_code_renamed_to_doc(self):
        self.assertEqual(self.docs_only(prepare=lambda: self.git("mv", "src/app.ts", "docs/app.md")), "false")

    def test_no_change(self):
        self.assertEqual(self.docs_only(), "false")

    def test_push(self):
        self.assertEqual(self.docs_only("README.md", event="push"), "false")

    def test_checkout_is_not_a_merge_commit(self):
        self.assertEqual(self.docs_only("README.md", merge=False), "false")


class NodeVersion(TempDirTest):
    def version(self, given="", engines=None, **files):
        if engines is not None:
            (self.dir / "package.json").write_text(json.dumps({"engines": {"node": engines}}))
        for name, body in files.items():
            (self.dir / f".{name}".replace("_", "-")).write_text(body)
        rc, out, outputs, _ = run_step(step("node-ci.yml", "detect", "Node.js の版を決める")["run"],
                                       self.dir, {"INPUT_VERSION": given})
        self.assertEqual(rc, 0, out)
        return outputs["node-version"]

    def test_default(self):
        self.assertEqual(self.version(), "22")
        (self.dir / "package.json").write_text("{}")
        self.assertEqual(self.version(), "22")

    def test_caller_input_wins(self):
        self.assertEqual(self.version("22", engines="24.x", nvmrc="24"), "22")

    def test_version_files(self):
        self.assertEqual(self.version(nvmrc="v24.1.0  # 本番と同じ\n", engines="20.x"), "v24.1.0")
        for v in ("lts/*", "lts/jod", "lts/-1", "node"):
            self.assertEqual(self.version(nvmrc=v + "\n"), v)

    def test_node_version_file(self):
        self.assertEqual(self.version(node_version="24\n"), "24")

    def test_unreadable_version_file_is_not_used(self):
        self.assertEqual(self.version(nvmrc="24\nfoo=bar\n"), "22")
        self.assertEqual(self.version(nvmrc="system\n", node_version="24\n"), "24")

    def test_engines_with_single_major(self):
        for v in ("24", "24.x", "^24.1.0", "~24.1", "24.*"):
            self.assertEqual(self.version(engines=v), v)

    def test_engines_range_is_not_followed(self):
        # どれも使う側のリポジトリに実際にある書き方
        for v in (">=20.12.0", ">=22.22.2", ">=24", "^22.22.0 || >=24.0.0", "^20.0.0 || ^22.0.0 || >=24.0.0", "*"):
            self.assertEqual(self.version(engines=v), "22")


class CiEnv(TempDirTest):
    STEPS = [("node-ci.yml", "build"), ("node-ci.yml", "e2e"), ("python-ci.yml", "build"),
             ("deploy-cloudflare.yml", "deploy"), ("deploy-vercel.yml", "deploy")]

    def load(self, body):
        (self.dir / ".github").mkdir(exist_ok=True)
        (self.dir / ".github/ci.env").write_text(body)
        for workflow, job in self.STEPS:
            with self.subTest(workflow=workflow, job=job):
                rc, out, _, env = run_step(step(workflow, job, "CI用環境変数を読み込み (.github/ci.env)")["run"], self.dir)
                self.assertEqual(rc, 0, out)
                yield env

    def test_comments_are_dropped(self):
        for env in self.load("# A=1\n  # B=2\nC=3#x"):
            self.assertEqual(env, {"C": "3#x"})

    def test_only_comments(self):
        for env in self.load("# まだ何も無い\n"):
            self.assertEqual(env, {})


class PythonTestDetection(TempDirTest):
    def has_tests(self, path=None):
        if path:
            (self.dir / path).parent.mkdir(parents=True, exist_ok=True)
            (self.dir / path).touch()
        rc, out, _, env = run_step(step("python-ci.yml", "build", "実行対象を判定")["run"], self.dir)
        self.assertEqual(rc, 0, out)
        return env["HAS_TESTS"]

    def test_root_file_only(self):
        self.assertEqual(self.has_tests("test_app.py"), "true")

    def test_subdirectory_only(self):
        self.assertEqual(self.has_tests("pkg/test_app.py"), "true")

    def test_tests_directory(self):
        self.assertEqual(self.has_tests("tests/conftest.py"), "true")

    def test_none(self):
        self.assertEqual(self.has_tests("app.py"), "false")


class Healthcheck(TempDirTest):
    """curl と sleep を差し替え、つながらないときも 3 回試すことを見る。

    返事が "!" で終わるときは、そのコードを出したうえで curl 自体が失敗する。
    """

    def run_check(self, workflow, *replies):
        bin_dir = self.dir / workflow
        bin_dir.mkdir()
        (bin_dir / "replies").write_text("".join(f"{r}\n" for r in replies))
        curl = f'#!/bin/sh\nr=$(head -1 "{bin_dir}/replies"); sed -i 1d "{bin_dir}/replies"\nprintf %s "${{r%!}}"\n[ "$r" = "${{r%!}}" ]\n'
        for name, body in (("curl", curl), ("sleep", "#!/bin/sh\n")):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        name = "デプロイ結果の疎通確認（DEPLOY_HEALTHCHECK_URL があれば）"
        rc, out, _, _ = run_step(step(workflow, "deploy", name)["run"], self.dir,
                                 {"PATH": f"{bin_dir}:{os.environ['PATH']}", "DEPLOY_HEALTHCHECK_URL": "https://example.invalid"})
        return rc, out

    def test_retries_after_connection_failure(self):
        for workflow in ("deploy-cloudflare.yml", "deploy-vercel.yml"):
            with self.subTest(workflow=workflow):
                self.assertEqual(self.run_check(workflow, "000!", "200")[0], 0)

    def test_redirect_to_unreachable_host_is_a_failure(self):
        for workflow in ("deploy-cloudflare.yml", "deploy-vercel.yml"):
            with self.subTest(workflow=workflow):
                self.assertEqual(self.run_check(workflow, "302!", "302!", "302!")[0], 1)

    def test_fails_after_three_attempts(self):
        rc, out = self.run_check("deploy-cloudflare.yml", "000!", "503", "000!", "200")
        self.assertEqual(rc, 1)
        self.assertIn("疎通確認に失敗 (000)", out)


class E2eSecrets(TempDirTest):
    def seen(self, **env):
        pm = self.dir / "pm"
        pm.write_text('#!/bin/sh\necho "pk=${NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY-unset} sk=${CLERK_SECRET_KEY-unset} args=$*"\n')
        pm.chmod(0o755)
        s = step("node-ci.yml", "e2e", "E2E tests")
        base = {k: "" for k in s["env"]}
        rc, out, _, _ = run_step(s["run"], self.dir, {**base, "PM": str(pm), **env})
        self.assertEqual(rc, 0, out)
        return out.strip()

    def test_mapped_secrets_reach_the_tests(self):
        self.assertEqual(self.seen(MAPPED_CLERK_PUBLISHABLE_KEY="p", MAPPED_CLERK_SECRET_KEY="s"),
                         "pk=p sk=s args=run test:e2e")

    def test_ci_env_value_survives_without_secrets(self):
        self.assertEqual(self.seen(CLERK_SECRET_KEY="dummy"), "pk=unset sk=dummy args=run test:e2e")


if __name__ == "__main__":
    unittest.main()
