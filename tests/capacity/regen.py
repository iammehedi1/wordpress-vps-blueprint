"""Regenerate the "expect" fields of tests/capacity/cases.json from the Python filter.

Run only after a deliberate formula change, then review the diff by hand:
    .venv/bin/python tests/capacity/regen.py && git diff tests/capacity/cases.json
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "roles/plan/filter_plugins"))
from wpb_plan import capacity_plan  # noqa: E402

path = ROOT / "tests/capacity/cases.json"
cases = json.loads(path.read_text())
for case in cases:
    case.pop("expect", None)
    case.pop("error", None)
    try:
        case["expect"] = capacity_plan(case["sites"], case["memory_mb"], case.get("knobs"))
    except Exception as exc:  # the error text is part of the contract
        case["error"] = str(exc).removeprefix("wpb: ")
path.write_text(json.dumps(cases, indent=2) + "\n")
print("updated", len(cases), "cases")
