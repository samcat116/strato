#!/usr/bin/env python3
"""Check that sandbox-guest.yaml publishes nothing unless guest validation passed.

STR-379: every job that writes to the GitHub release must wait for `test-init`
(fmt, Rust tests, Clippy, release-layout smoke test) and for every `build` leg.
This reads the workflow and simulates GitHub Actions' `needs` semantics: a job
whose `if` has no status function runs only when every job it needs succeeded.
For each way a gate can fail to succeed (failure, cancelled, skipped) it asserts
that no publishing job would run, and that all of them would run when both
gates pass, so a gate that blocks every release is caught too.

A job counts as publishing when it may write release contents: it has
`contents: write`, or a step runs `gh release` (other than view/list/download)
or uses a release action. A job whose `if` calls always(), failure() or
cancelled() is assumed to run regardless of its needs.

Usage:
  check-sandbox-guest-publication-gate.py [WORKFLOW]
  check-sandbox-guest-publication-gate.py --self-test [WORKFLOW]

--self-test also mutates the workflow in memory into known-bad shapes (the
pre-STR-379 graph among them) and fails unless every one is rejected.
"""

from __future__ import annotations

import copy
import re
import sys
from pathlib import Path

import yaml

DEFAULT_WORKFLOW = Path(__file__).resolve().parents[1] / "workflows" / "sandbox-guest.yaml"
GATES = ("test-init", "build")
NOT_SUCCESS = ("failure", "cancelled", "skipped")
STATUS_BYPASS = re.compile(r"\b(always|failure|cancelled)\s*\(")
RELEASE_WRITE = re.compile(r"\bgh\s+release\s+(?!view\b|list\b|download\b)\w")
RELEASE_ACTIONS = ("softprops/action-gh-release", "ncipollo/release-action", "actions/create-release",
                   "actions/upload-release-asset")


def needs_of(job: dict) -> list[str]:
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else list(needs)


def writes_contents(permissions) -> bool:
    if permissions == "write-all":
        return True
    return isinstance(permissions, dict) and permissions.get("contents") == "write"


def publishing_jobs(workflow: dict) -> set[str]:
    jobs = workflow["jobs"]
    publishers = set()
    for name, job in jobs.items():
        if writes_contents(job.get("permissions")):
            publishers.add(name)
        for step in job.get("steps") or []:
            if RELEASE_WRITE.search(str(step.get("run", ""))):
                publishers.add(name)
            if str(step.get("uses", "")).split("@")[0] in RELEASE_ACTIONS:
                publishers.add(name)
    return publishers


def simulate(workflow: dict, forced: dict[str, str]) -> dict[str, str]:
    """Return each job's result given forced results for some jobs.

    Jobs not forced succeed when they run. Event filters in `if` (tag refs,
    event names) are treated as true: the question is what the needs graph
    allows on a tag push, where every publisher is meant to run.
    """
    jobs = workflow["jobs"]
    results: dict[str, str] = {}

    def result(name: str, stack: tuple[str, ...] = ()) -> str:
        if name in results:
            return results[name]
        if name in stack:
            raise ValueError(f"needs cycle through {name}")
        if name not in jobs:
            raise ValueError(f"unknown job in needs: {name}")
        if name in forced:
            outcome = forced[name]
        else:
            upstream = [result(need, stack + (name,)) for need in needs_of(jobs[name])]
            bypass = STATUS_BYPASS.search(str(jobs[name].get("if", "")))
            outcome = "success" if bypass or all(r == "success" for r in upstream) else "skipped"
        results[name] = outcome
        return outcome

    for name in jobs:
        result(name)
    return results


def violations(workflow: dict) -> list[str]:
    problems = []
    jobs = workflow.get("jobs") or {}
    for gate in GATES:
        if gate not in jobs:
            problems.append(f"gate job {gate!r} is missing")
    if problems:
        return problems
    if writes_contents(workflow.get("permissions")):
        problems.append("workflow-level permissions grant contents: write to every job, gates included")

    publishers = publishing_jobs(workflow)
    for gate in GATES:
        if gate in publishers:
            problems.append(f"gate job {gate!r} can write the release itself")
    if not publishers - set(GATES):
        problems.append("no publishing job found; the checker no longer sees what it guards")

    for gate in GATES:
        for outcome in NOT_SUCCESS:
            results = simulate(workflow, {gate: outcome})
            for job in sorted(publishers):
                if job not in GATES and results[job] != "skipped":
                    problems.append(f"{job} would run with {gate}={outcome}")

    results = simulate(workflow, {})
    for job in sorted(publishers - set(GATES)):
        if results[job] != "success":
            problems.append(f"{job} would not run with every gate passing")
    return problems


def self_test(workflow: dict) -> list[str]:
    """Mutate the workflow into known-bad shapes; each must be rejected."""

    def legacy_graph(wf):
        # The pre-STR-379 shape: build uploads, the manifests need only build.
        wf["jobs"]["build"]["permissions"] = {"contents": "write"}
        wf["jobs"]["build"]["steps"].append({"run": 'gh release upload "$TAG" a.tar.gz --clobber'})
        wf["jobs"].pop("publish-release-assets", None)
        for name in publishing_jobs(wf) - set(GATES):
            wf["jobs"][name]["needs"] = "build"

    def drop_test_init_need(wf):
        for job in wf["jobs"].values():
            job["needs"] = [n for n in needs_of(job) if n != "test-init"]

    def bypass(condition):
        def mutate(wf):
            for name in publishing_jobs(wf) - set(GATES):
                wf["jobs"][name]["if"] = condition
        return mutate

    def ungated_release_action(wf):
        wf["jobs"]["sneaky"] = {"runs-on": "ubuntu-latest", "steps": [{"uses": "softprops/action-gh-release@v2"}]}

    def workflow_write(wf):
        wf["permissions"] = {"contents": "write"}

    mutations = {
        "the pre-STR-379 graph": legacy_graph,
        "publishers that drop test-init": drop_test_init_need,
        "always() on publishers": bypass("always() && startsWith(github.ref, 'refs/tags/')"),
        "!cancelled() on publishers": bypass("!cancelled()"),
        "an ungated release action": ungated_release_action,
        "workflow-wide contents: write": workflow_write,
    }
    failures = []
    for label, mutate in mutations.items():
        wf = copy.deepcopy(workflow)
        mutate(wf)
        if not violations(wf):
            failures.append(f"self-test: {label} was accepted")
    return failures


def main(argv: list[str]) -> int:
    args = [a for a in argv if a != "--self-test"]
    path = Path(args[0]) if args else DEFAULT_WORKFLOW
    workflow = yaml.safe_load(path.read_text())

    problems = violations(workflow)
    if "--self-test" in argv:
        problems += self_test(workflow)
    for problem in problems:
        print(f"::error file={path}::{problem}", file=sys.stderr)
    if problems:
        return 1
    publishers = sorted(publishing_jobs(workflow) - set(GATES))
    print(f"{path.name}: {', '.join(publishers)} wait for {' and '.join(GATES)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
