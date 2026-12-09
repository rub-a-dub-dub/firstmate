"""The reported label defect, rendered through each renderer version.

Input is the exact snapshot from the review findings: a secondmate home whose id
is `billing`, one of its children whose backlog title contains the word
"billing", and a main-home row whose title contains another row's id (`digest`).
"""
import importlib.util, json, sys
from pathlib import Path

SNAPSHOT = {
    "schema": "fm-bearings.v1",
    "secondmates": [{"id": "billing", "state": "active_child_work"}],
    "decisions_open": [{"id": "billing/choose-plan", "key": "choose-plan", "owner": "billing",
                        "title": "Billing: choose the rollout plan"}],
    "in_flight": [{"id": "billing/rework-import", "name": "Fix the billing reconciliation",
                   "state": "working", "doing": "editing"}],
    "landed": [{"id": "old-export", "what": "Shipped the billing export",
                "artifact": "-", "owner": "(main)"}],
    "gates": [], "recorded_prs": [], "contributions": {"proven_clear": True},
}

def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

def rows(markdown):
    return [line for line in markdown.splitlines() if line.startswith("- ")]

for label, path in (("BEFORE  (69d6901f, review round 12 report)", "renderers/before_r12.py"),
                    ("ROUND 12 fix (3b9a8dcc)", "renderers/after_r12.py"),
                    ("AFTER   (91f6acf0, target commit)", "renderers/current.py")):
    module = load(Path(path).stem, path)
    print(f"=== {label} ===")
    for row in rows(module.render(json.loads(json.dumps(SNAPSHOT)))):
        print("   ", row)
    print()
