"""Unit tests for tools/build_site.py (run: .venv/bin/pytest -q tests)."""
import copy
import json
import pathlib
import sys
from types import SimpleNamespace

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build_site  # noqa: E402

PLAN = {
    "memory_mb": 4096,
    "reserved_os_mb": 512,
    "mariadb": {"buffer_pool_mb": 1024, "overhead_mb": 256, "max_connections": 39},
    "redis": {"maxmemory_mb": 204, "budget_mb": 255},
    "php": {
        "opcache_mb": 128,
        "master_mb": 32,
        "budget_mb": 1889,
        "worst_case_mb": 256,
        "max_children_total": 4,
        "pools": [{
            "name": "blog", "weight": 1, "worker_mb": 64, "share_mb": 314,
            "pm": "ondemand", "max_children": 4, "limited_by": "memory",
            "worst_case_mb": 256,
        }],
    },
    "worst_case_total_mb": 1800,
    "headroom_mb": 225,
}

RESULTS = {
    "result": "pass",
    "passed": 1,
    "os": "Ubuntu 24.04.5 LTS",
    "runner_image": "ubuntu24 20261129.29.1",
    "generated_utc": "2026-12-16T12:05:00Z",
    "checks": [{"section": "Runner", "check": "a check", "detail": "detail", "result": "pass"}],
    "recaps": [{"label": "site.yml run 1", "ok": 10, "changed": 5, "failed": 0}],
    "cache_matrix": [{"site": "blog", "request": "GET /", "cache": "HIT", "skip": ""}],
    "versions": {"nginx": "1.24.0", "php": "8.3.6"},
}

MOLECULE_LOG = (
    "wpb-molecule : ok=10 changed=5 unreachable=0 failed=0\n"
    "default > idempotence: Executed: Successful\n"
    "default > verify: Executed: Successful\n"
    "wpb-molecule : ok=10 changed=0 unreachable=0 failed=0\n"
)

JUNIT = (
    '<testsuites><testsuite name="pytest" tests="1" failures="0" errors="0" skipped="0">'
    '<testcase name="test_ok" /></testsuite></testsuites>'
)


def make_artifacts(tmp_path, results=None, plan=None, junit=JUNIT, molecule_log=MOLECULE_LOG):
    art = tmp_path / "artifacts"
    vm, mol = art / "vm-test-evidence", art / "molecule-evidence"
    vm.mkdir(parents=True)
    mol.mkdir(parents=True)
    for name, _ in build_site.VM_FILES:
        (vm / name).write_text("ok\n")
    (vm / "results.json").write_text(json.dumps(results or RESULTS))
    (vm / "capacity-plan.json").write_text(json.dumps(plan or PLAN))
    (mol / "molecule.log").write_text(molecule_log)
    (mol / "junit.xml").write_text(junit)
    return SimpleNamespace(
        artifacts=str(art),
        out=str(tmp_path / "site"),
        run_url="https://github.com/example/repo/actions/runs/123",
        sha="0123456789abcdef0123456789abcdef01234567",
    )


def test_build_escapes_artifact_html(tmp_path):
    results = copy.deepcopy(RESULTS)
    results["recaps"][0]["changed"] = '<img src=x onerror=alert(1)>'
    results["recaps"][0]["ok"] = "<script>alert(2)</script>"
    results["passed"] = "<b>bold</b>"
    plan = copy.deepcopy(PLAN)
    plan["php"]["pools"][0]["weight"] = '<svg onload=alert(3)>'
    plan["php"]["pools"][0]["limited_by"] = "<!--"
    plan["php"]["pools"][0]["max_children"] = "</script><script>alert(4)</script>"

    args = make_artifacts(tmp_path, results=results, plan=plan)
    build_site.build(args)
    page = pathlib.Path(args.out, "index.html").read_text()
    assert "<img src=x onerror=" not in page
    assert "<script>alert(2)" not in page
    assert "<svg onload=" not in page
    assert "<b>bold</b>" not in page
    assert "<!--" not in page
    assert "&lt;img src=x onerror=alert(1)&gt;" in page
    assert "&lt;svg onload=alert(3)&gt;" in page
    assert "&lt;b&gt;bold&lt;/b&gt;" in page


@pytest.mark.parametrize("mutate", [
    lambda r, p: r.__setitem__("os", "/home/runner/work/repo/repo/secret"),
    lambda r, p: r["versions"].__setitem__("nginx", "192.168.10.5"),
    lambda r, p: r.__setitem__("generated_utc", "2026-12-16T12:05:00Z /Users/me/project"),
])
def test_build_refuses_artifact_leaks(tmp_path, mutate):
    results = copy.deepcopy(RESULTS)
    plan = copy.deepcopy(PLAN)
    mutate(results, plan)
    args = make_artifacts(tmp_path, results=results, plan=plan)
    with pytest.raises(SystemExit) as exc:
        build_site.build(args)
    assert "build_site:" in str(exc.value)
    page = pathlib.Path(args.out, "index.html")
    if page.exists():
        assert "<!--slot:run-->" in page.read_text()


def test_build_refuses_leaky_cli_values(tmp_path):
    args = make_artifacts(tmp_path)
    args.run_url = "https://github.com/example/repo/actions/runs/1?path=/home/runner/secret"
    with pytest.raises(SystemExit) as exc:
        build_site.build(args)
    assert "build_site:" in str(exc.value)
    assert "<!--slot:run-->" in pathlib.Path(args.out, "index.html").read_text()


@pytest.mark.parametrize("junit,msg", [
    ('<testsuites><testsuite tests="1" failures="0" errors="0" skipped="1"><testcase name="t" /></testsuite></testsuites>', "skipped"),
    ('<testsuites><testsuite tests="0" failures="0" errors="0" skipped="0"></testsuite></testsuites>', "no tests"),
    ("<testsuites><testsuite", "not valid XML"),
])
def test_molecule_junit_must_be_complete(tmp_path, junit, msg):
    args = make_artifacts(tmp_path, junit=junit)
    with pytest.raises(SystemExit) as exc:
        build_site.build(args)
    assert msg in str(exc.value)


def test_molecule_recap_failures_refused(tmp_path):
    variants = [
        MOLECULE_LOG.replace("unreachable=0 failed=0", "unreachable=1 failed=1", 1),
        MOLECULE_LOG.replace("failed=0", "failed=00", 1),
        MOLECULE_LOG.replace("failed=0", "failed=0 failed=1", 1),
    ]
    for i, log in enumerate(variants):
        args = make_artifacts(tmp_path / str(i), molecule_log=log)
        with pytest.raises(SystemExit, match="failed or unreachable"):
            build_site.build(args)


def test_malformed_json_refused(tmp_path):
    args = make_artifacts(tmp_path)
    (pathlib.Path(args.artifacts) / "vm-test-evidence" / "results.json").write_text("{not json")
    with pytest.raises(SystemExit) as exc:
        build_site.build(args)
    assert "not valid JSON" in str(exc.value)


def test_missing_artifact_field_refused(tmp_path):
    results = copy.deepcopy(RESULTS)
    del results["checks"]
    args = make_artifacts(tmp_path, results=results)
    with pytest.raises(SystemExit) as exc:
        build_site.build(args)
    assert "malformed artifact" in str(exc.value)
