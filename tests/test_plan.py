"""Unit tests for roles/plan/filter_plugins/wpb_plan.py (run: .venv/bin/pytest tests/test_plan.py)."""
import json
import pathlib
import random
import sys

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "roles/plan/filter_plugins"))
from wpb_plan import AnsibleFilterError, capacity_plan, normalize_sites, pm_spares  # noqa: E402

CASES = json.loads((ROOT / "tests/capacity/cases.json").read_text())
SECRET = "a" * 16


def site(name="blog", **kw):
    base = {"name": name, "server_name": name + ".example.test", "db_password": SECRET + "db", "redis_password": SECRET + "rd"}
    base.update(kw)
    return base


@pytest.mark.parametrize("case", CASES, ids=[c["id"] for c in CASES])
def test_golden_cases(case):
    if "error" in case:
        with pytest.raises(AnsibleFilterError, match="^wpb: " + case["error"][:40]):
            capacity_plan(case["sites"], case["memory_mb"], case.get("knobs"))
    else:
        assert capacity_plan(case["sites"], case["memory_mb"], case.get("knobs")) == case["expect"]


def test_worked_example_by_hand():
    # Same numbers as docs/capacity.md: 4096 MB, weights 1/3/1/1.
    plan = capacity_plan(CASES[0]["sites"], 4096)
    assert plan["reserved_os_mb"] == 512            # max(512, 409)
    assert plan["mariadb"]["buffer_pool_mb"] == 1024  # 25% of 4096, already a 128 MB multiple
    assert plan["redis"] == {"maxmemory_mb": 204, "budget_mb": 255}
    assert plan["php"]["budget_mb"] == 4096 - (512 + 1024 + 256 + 255 + 128 + 32) == 1889
    shop = plan["php"]["pools"][1]
    assert shop["share_mb"] == 1889 * 3 // 6 == 944 and shop["max_children"] == 944 // 128 == 7
    assert (shop["start_servers"], shop["min_spare_servers"], shop["max_spare_servers"]) == (2, 1, 4)
    assert plan["mariadb"]["max_connections"] == 4 + 7 + 4 + 4 + 20


@pytest.mark.parametrize("n", range(1, 1025))
def test_pm_spares_satisfy_php_fpm_checks(n):
    s = pm_spares(n)
    assert 1 <= s["min_spare_servers"] <= s["start_servers"] <= s["max_spare_servers"] <= n


def test_random_plans_never_overcommit():
    rng = random.Random(20261216)
    ok = 0
    for _ in range(3000):
        sites = [
            {"name": "s%d" % i, "weight": rng.randint(1, 10), "worker_mb": rng.choice([48, 64, 96, 128, 192, 256]),
             "pm": rng.choice(["ondemand", "dynamic", "static"]), "min_children": rng.randint(1, 4),
             "max_children_cap": rng.choice([8, 16, 64, 200])}
            for i in range(rng.randint(1, 8))
        ]
        for s in sites:
            s["max_children_cap"] = max(s["max_children_cap"], s["min_children"])
        mem = rng.choice([1024, 2048, 3072, 4096, 6144, 8192, 16384, 32768, 65536]) + rng.randint(0, 511)
        try:
            plan = capacity_plan(sites, mem)
        except AnsibleFilterError:
            continue
        ok += 1
        assert plan["php"]["worst_case_mb"] <= plan["php"]["budget_mb"]
        assert plan["reserved_os_mb"] + plan["worst_case_total_mb"] + plan["headroom_mb"] == mem
        assert plan["headroom_mb"] >= 0
        assert plan["mariadb"]["buffer_pool_mb"] % 128 == 0
        for p, s in zip(plan["php"]["pools"], sites):
            assert s["min_children"] <= p["max_children"] <= s["max_children_cap"]
    assert ok > 1000  # the generator must exercise the success path, not only failures


def test_normalize_fills_defaults():
    (s,) = normalize_sites([site()])
    assert (s["user"], s["db_name"], s["db_user"], s["redis_prefix"]) == ("blog", "blog", "blog", "blog:")
    assert s["pm"] == "ondemand" and s["worker_mb"] == 64 and s["cache"] is True


@pytest.mark.parametrize("sites,msg", [
    ([], "non-empty list"),
    ([site("Blog")], "becomes a Linux user"),
    ([site("bl")], "becomes a Linux user"),
    ([site(), site()], "duplicate site name"),
    ([site(), site("shop", server_name="blog.example.test")], "used by two sites"),
    ([site(server_name="Blog.Example.test")], "lowercase DNS name"),
    ([site(db_password="CHANGE_ME_CHANGE_ME")], "db_password"),
    ([site(db_password="short")], "db_password"),
    ([site(redis_password="has space in it 1234")], "redis_password"),
    ([site(), site("shop", db_user="blog")], "shared by two sites"),
    ([site(pm="adaptive")], "pm must be one of"),
    ([site(weight=0)], "weight"),
    ([site(weight=True)], "weight"),
    ([site(worker_mb="64")], "worker_mb"),
    ([site(min_children=4, max_children_cap=2)], "max_children_cap"),
    ([site(php_memory_limit_mb=1024, worker_mb=64)], "more than 4x"),
    ([site(db_name="blog-db")], "db_name"),
])
def test_normalize_rejects(sites, msg):
    with pytest.raises(AnsibleFilterError, match=msg):
        normalize_sites(sites)
