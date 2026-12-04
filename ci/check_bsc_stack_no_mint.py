#!/usr/bin/env python3
"""Fail if the BSC testnet stack script mints swap inventory, or verify() reads it.

Why this exists (GLD-1623)
--------------------------
script-bsc/BscKmsStack.s.sol `runC()` once whitelisted the atomic swap and then had the
SUBSCRIBER key call `IssuanceManager.subscribe(token, swap, 1_000e18)` for every series.
That mints bond tokens straight onto the swap, outside the platform ledger. The platform's
supply reconciliation then sees on-chain supply it never issued and halts every series
(GLD-1054 recorded the halt on DEV BSC). The fix (98c7ddf) left run C whitelist-only and
funded inventory through `POST /admin/swap/fund-inventory?chain=<chain>`, which records
the issuance. The un-merge of the Fordefi stack (74d639e, #32) restored the mint and the
`balanceOf(swap) == 1000e18` term in verify() by reverting to the pre-fix file.

What is checked
---------------
Compiler declaration ids, not source text, so a rename, a helper, or a wrapper cannot
hide the call and a comment cannot fake it. `forge build --ast` is run hermetically (own
out and cache dirs); every function/modifier definition is indexed by its node id; a call
graph is built from each `referencedDeclaration`; and then:

  1. nothing reachable from `runC()` is `IssuanceManager.subscribe` or a bond token
     `mint` (the two ways to put supply on the swap);
  2. `runC()` itself still calls `IssuanceManager.addToWhitelist` (the swap must stay a
     whitelisted recipient so the platform's funding route can deliver to it);
  3. nothing reachable from `verify()` reads a `balanceOf` (verify() checks wiring, not
     inventory: an unfunded, correctly wired swap must pass).

A control keeps the check from passing vacuously: `IssuanceManager.subscribe` must itself
reach a bond token `mint` in the same graph, proving the walk resolves through the
interface hop.

Usage: python3 ci/check_bsc_stack_no_mint.py
Exit codes: 0 = clean, 1 = violation, 2 = tooling failure.
"""

import json
import os
import subprocess
import sys
import tempfile
from collections import deque
from pathlib import Path

SCRIPT = "script-bsc/BscKmsStack.s.sol"
SCRIPT_CONTRACT = "BscKmsStack"
MINT_SINKS = {
    ("IssuanceManager", "subscribe"),
    ("IGyldBondToken", "mint"),
    ("GyldBondToken", "mint"),
}
WHITELIST = ("IssuanceManager", "addToWhitelist")


def tooling_failure(msg: str) -> "None":
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


def build_asts(workdir: Path) -> list:
    out = workdir / "out"
    proc = subprocess.run(
        ["forge", "build", SCRIPT, "--ast", "--out", str(out), "--cache-path", str(workdir / "cache")],
        capture_output=True,
        text=True,
        env={**os.environ, "FOUNDRY_PROFILE": "default"},
    )
    if proc.returncode != 0:
        tooling_failure(f"forge build {SCRIPT} --ast failed:\n{proc.stderr}{proc.stdout}")
    seen, asts = set(), []
    for artifact in sorted(out.rglob("*.json")):
        try:
            ast = json.loads(artifact.read_text()).get("ast")
        except (json.JSONDecodeError, AttributeError):
            continue
        if ast and ast["absolutePath"] not in seen:
            seen.add(ast["absolutePath"])
            asts.append(ast)
    return asts


class Graph:
    def __init__(self, asts: list):
        self.defs = {}
        self.owner = {}
        self.calls = {}
        for ast in asts:
            for node in ast["nodes"]:
                if node.get("nodeType") == "ContractDefinition":
                    for member in node["nodes"]:
                        if member.get("nodeType") in ("FunctionDefinition", "ModifierDefinition"):
                            self.defs[member["id"]] = member
                            self.owner[member["id"]] = node["name"]
        for fid, fn in self.defs.items():
            self.calls[fid] = {
                ref
                for ref in referenced_ids(fn)
                if ref in self.defs and ref != fid
            }

    def ids(self, contract: str, name: str) -> set:
        return {
            fid
            for fid, fn in self.defs.items()
            if self.owner[fid] == contract and fn.get("name") == name
        }

    def reachable(self, start: int) -> set:
        seen, queue = {start}, deque([start])
        while queue:
            for nxt in self.calls[queue.popleft()]:
                if nxt not in seen:
                    seen.add(nxt)
                    queue.append(nxt)
        return seen

    def label(self, fid: int) -> str:
        return f"{self.owner[fid]}.{self.defs[fid].get('name')}"


def referenced_ids(node):
    stack = [node]
    while stack:
        cur = stack.pop()
        if isinstance(cur, dict):
            ref = cur.get("referencedDeclaration")
            if isinstance(ref, int):
                yield ref
            stack.extend(cur.values())
        elif isinstance(cur, list):
            stack.extend(cur)


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        graph = Graph(build_asts(Path(tmp)))

    mint_sinks = set().union(*(graph.ids(c, n) for c, n in MINT_SINKS))
    whitelist = graph.ids(*WHITELIST)
    balance_of = {fid for fid, fn in graph.defs.items() if fn.get("name") == "balanceOf"}
    run_c = graph.ids(SCRIPT_CONTRACT, "runC")
    verify = graph.ids(SCRIPT_CONTRACT, "verify")
    subscribe = graph.ids("IssuanceManager", "subscribe")

    if len(run_c) != 1 or len(verify) != 1 or not whitelist or not subscribe or not balance_of:
        tooling_failure(
            "could not resolve runC/verify/addToWhitelist/subscribe/balanceOf "
            f"(runC={len(run_c)}, verify={len(verify)}, whitelist={len(whitelist)}, "
            f"subscribe={len(subscribe)}, balanceOf={len(balance_of)})"
        )
    (subscribe_id,) = subscribe
    if not (graph.reachable(subscribe_id) & (mint_sinks - subscribe)):
        tooling_failure("control failed: IssuanceManager.subscribe does not reach a bond token mint in the AST")

    (run_c_id,) = run_c
    (verify_id,) = verify
    from_run_c = graph.reachable(run_c_id)
    from_verify = graph.reachable(verify_id)

    failures = []
    minted = sorted(graph.label(f) for f in from_run_c & mint_sinks)
    if minted:
        failures.append(
            "FAIL: runC contains a swap-inventory mint; expected deployment to leave issuance "
            f"to the platform ledger\n  reaches: {', '.join(minted)}"
        )
    if not graph.calls[run_c_id] & whitelist:
        failures.append("FAIL: runC no longer whitelists the swap on IssuanceManager")
    reads = sorted({graph.label(f) for f in from_verify & balance_of})
    if reads:
        failures.append(
            "FAIL: verify() reads an inventory balance; expected it to check wiring only"
            f"\n  reaches: {', '.join(reads)}"
        )

    if failures:
        print("\n".join(failures))
        return 1
    print("PASS: runC whitelists without minting and verify checks wiring without reading inventory")
    return 0


if __name__ == "__main__":
    sys.exit(main())
