# Slither triage

Every Slither finding that touches a production contract, with a disposition.
`ci/check_slither.py` fails CI on any production finding **not** on this list, so
this document and `ci/slither-baseline.json` are kept in step by the build.

| | |
|---|---|
| Slither | 0.11.6 |
| solc | 0.8.28, `via_ir = true`, `optimizer_runs = 200` |
| Command | `slither .` (unfiltered — see *The `--filter-paths` trap* below) |
| Results, whole tree | **1,956** |
| Results touching `contracts/*.sol` | **49** (45 unique fingerprints) |
| Live defects found | **0** |

The other ~1,908 results are in `lib/` — OpenZeppelin v5.3.0 and forge-std. They
are not this repo's code and are not triaged here.

## How to read the disposition column

- **False positive** — the detector's precondition does not hold here. No action,
  now or later.
- **Accepted** — the detector is right about the mechanism, and the mechanism is
  deliberate. Carries a reason and, where one exists, a decision-record pointer.

Nothing on this list is marked "fix later". If something needed fixing it was
fixed, not filed.

---

## Medium impact

### `divide-before-multiply` — `GyldAtomicSwap._checkQuoteBand` — **Accepted**

```solidity
navValue = (tokenAmount * uint256(nav)) / 1e20;
band     = (navValue * $.maxQuoteDeviationBps) / BPS_DENOMINATOR;
```

Real, and bounded. `navValue` is deliberately truncated to USDC's 6 decimals
because that is the unit the comparison is made in; computing
`tokenAmount * nav * bps / 1e24` in one expression would keep at most one extra
unit of precision. The error is ≤ 1 unit of USDC (1e-6 USD) on a *tolerance
band*, not on a transferred amount. No value moves on this number — it only
widens or narrows the window a signed quote must fall inside.

### `incorrect-equality` ×6 — `KaleidoscopeNAVFeed` — **False positive**

`getRoundData`, `isFresh`, `latestAnswer`, `latestRoundData`, `stalenessSeconds`
and `emergencyUpdateAnswer`, all on `_updatedAt == 0` (`emergencyUpdateAnswer`
additionally on `lastEmergencyAt != 0`, the same never-written sentinel shape —
audit FIND-003).

The detector looks for strict equality against a value an attacker can land on.
`_updatedAt` is a `block.timestamp` written on every push, and `0` is its
*never-written sentinel* — the feed reverts `NoPriceSet` on it. Timestamp 0 is
not reachable on any live chain, so there is no equality to grind toward. A `<= 0`
or `< 1` rewrite would be strictly less clear and no safer.

`lastEmergencyAt != 0` is the same pattern one step over: zero means "no emergency
correction has ever run", and the guard exists so the **first** one is not refused
by a cooldown measured against an unset slot. Reaching it would require
`block.timestamp == 0`.

### `unused-return` — `GyldAtomicSwap._checkQuoteBand` — **Accepted, D-18**

```solidity
(, int256 nav,, uint256 updatedAt,) = AggregatorV3Interface(...).latestRoundData();
```

`roundId`, `startedAt` and `answeredInRound` are discarded on purpose. Chainlink
**deprecated** `answeredInRound`; OCR aggregators return it equal to `roundId`, as
does `KaleidoscopeNAVFeed` by construction, so the classic
`answeredInRound < roundId` guard cannot fire on any feed this contract would be
pointed at. Staleness rides on `updatedAt` against the 72 h-ceilinged
`maxNavAgeSecs` (D-16) plus a future-dating guard (F-6). Recorded as **D-18** in
`ARCHITECTURE.md` §17.1, with the revisit condition.

---

## Low impact

### `return-bomb` ×2 — `SanctionsOracleMirror` — **Accepted**

`isSanctioned` and `_setForwardingOracle` both `staticcall` a third-party oracle
and let Solidity decode the returndata:

```solidity
(bool ok, bytes memory data) = address(fwd).staticcall{gas: FORWARDING_GAS}(...);
if (!ok || data.length != 32) revert InvalidForwardingOracle(address(fwd));
```

The detector's concern is that `returndatacopy` runs in *our* frame before the
length check, so a hostile callee could in principle exhaust our gas by returning
megabytes.

It is bounded here, though not obviously, which is why it is written down. The
callee must first hold that data in *its own* memory, and memory expansion is
quadratic. `FORWARDING_GAS` is **40 000**, which caps the callee's own buffer at
roughly tens of kilobytes, and the copy back costs us 3 gas per word on top. The
worst case is a few thousand wasted gas on a call the mirror is about to revert
anyway — not a denial of service.

Do not remove the gas cap on the assumption the length check protects you: the
length check runs *after* the copy. The cap is the mitigation.

### `shadowing-local` ×5 — `GyldBondToken` — **False positive**

`setDocument`, `_setDocument`, `removeDocument`, `getDocument`, `_removeDocName`
each take a `bytes32 name` that shadows `ERC20.name()`.

`name` is the parameter name in the **ERC-1643 signature** — renaming it would
make the implementation diverge from the standard it declares. The types make
confusion impossible: one is a `bytes32` document key, the other a
`function () view returns (string)`. No call site can resolve to the wrong one.

### `reentrancy-benign` — `TokenFactory.deployToken` — **False positive**

The external calls are `grantRole` on a token the factory **CREATE2-deployed
three lines earlier**, in the same transaction. The callee is `GyldBondToken`
bytecode the factory itself just wrote — not attacker-controlled. There is no
untrusted re-entry point, and `deployToken` is `onlyOwner` (the timelock in
production) and `nonReentrant` besides.

### `timestamp` ×13 — **False positive**

`GyldAtomicSwap` (quote expiry, NAV age), `GyldAtomicSwap.registerSeries`
(future-date probe, audit FIND-002), `KaleidoscopeNAVFeed` (update interval,
freshness, and the emergency cooldown / signature deadline — audit FIND-003),
`NAVFeedForwarder` (future-date probe), `IssuanceManager` (daily mint
cap window, audit FIND-001), `IssuanceManager.subscribe` (per-series maturity
gate, audit FIND-009), `TokenFactory.deployToken` (past-maturity check, audit
FIND-009).

Every comparison is on an **hour-to-day** scale: `MIN_UPDATE_INTERVAL` is 1 hour,
`EMERGENCY_COOLDOWN` is 1 hour, `maxNavAgeSecs` is ceilinged at 72 hours, quote
TTL at 10 minutes, and the issuance `CAP_WINDOW` is 24 hours. Proposer timestamp
latitude is seconds. There is no threshold here a validator could straddle to gain
anything.

`emergencyUpdateAnswer` deserves the explicit note, because it is the one function
that *skips* `MIN_UPDATE_INTERVAL` and so has no rate guard of its own besides the
1 h cooldown. A proposer with seconds of latitude who moved `block.timestamp`
across that boundary would buy one emergency correction marginally early — and
that correction still needs **both** keys and still lands inside the answer range, so
the latitude grants no capability the pair did not already have. The `deadline`
comparison is the owner's own chosen expiry, measured in minutes to hours.

The two future-date probes are the least latitude-sensitive of the set, because
neither is a threshold anyone can straddle for gain: `updatedAt > block.timestamp`
asks whether a feed is claiming a time that has not happened, and a proposer's few
seconds of latitude can only move a feed that is *exactly* on the boundary — which
is `updatedAt == block.timestamp`, a feed pushed in this very block, admitted by
both probes by design. Reaching the rejecting side requires an upstream genuinely
dating itself ahead, which is the condition being detected. `registerSeries` is
`DEFAULT_ADMIN_ROLE` (the timelock) besides, so there is no unpermissioned caller
to buy anything with the latitude, and the guard's purpose is diagnostic: F-6 in
`_checkQuoteBand` refuses a future-dated feed at every read regardless.

The two maturity comparisons are the loosest of all: `maturityTimestamp` is a bond
maturity, months to years out. `TokenFactory.deployToken` compares it once at
deployment to reject a date already in the past; `IssuanceManager.subscribe`
compares it on every mint and refuses a series whose maturity has passed (audit
FIND-009, D-30). It is the same argument in both places — a proposer with seconds
of latitude cannot move a date months to years away across that boundary in either
direction. The `>=` in `subscribe` is deliberately the complement of the `>` in
`deployToken`, so the boundary second is closed rather than falling through a gap
between two contracts, but that is an off-by-one concern, not a timestamp-latitude
one: straddling it would buy one extra subscription at the instant of maturity, and
`subscribe` is `onlyRole(SUBSCRIBER_ROLE)` (`deployToken` is `onlyOwner`, the
timelock) so there is no unpermissioned caller to buy it. The mint-path maturity
gate is a real control rather than a payload sanity gate, but nothing about it is
reachable by moving the clock a few seconds.

The issuance window deserves the explicit version, because it is the one where
straddling a boundary *does* buy something: a mint at the end of one window and
another at the start of the next yields two daily budgets, so the real bound is
2× the cap per rolling 24 h. That is a property of a fixed resetting window, not
of timestamp latitude — it holds at any clock precision, and moving the boundary
by a few seconds neither creates nor widens it. The same design ships in Ondo's
`InstantMintTimeBasedRateLimiter`. It is documented on `CAP_WINDOW` and in the
FIND-001 remediation; the answer if a hard 1× bound is ever required is to halve
the cap, not to chase sub-second accuracy.

---

## Informational

### `missing-inheritance` ×10 — **Accepted (test doubles only)**

`MockSanctionsList`, `SelectiveRevertingOracle`, `MalformedReturnOracle`,
`GasGriefingOracle`, `MockFutureDatedOracle`, `ReentrantToken`, and the four
added with the FIND-003 / FIND-019 work: `ConstantMetadataWrapper`,
`UnprobedPathWrapper`, `CallerBackReferenceOracle`, `SelectiveRouter`.

**Zero production contracts appear in this detector**, which is the point: audit
§4.8 moved every cross-contract interface into `contracts/interfaces/` and made
the implementers declare it (D-20). Before that change Slither could not detect
this class at all — there was no shared interface to compare against — so these
six results are a *consequence* of the fix, not a gap in it.

They are all deliberately non-conforming: the doubles exist to return malformed
data, revert selectively, or grief on gas. Making them `is ISanctionsList` would
force them to be well-behaved and destroy what they test.

The four later ones are the same class. `ConstantMetadataWrapper` and
`UnprobedPathWrapper` pin `decimals` / `version` — and, in the second, a canned
`latestRoundData` — that a conforming upstream would derive, which is the whole
point of wrapping. `CallerBackReferenceOracle` and `SelectiveRouter` answer by
calling back into `msg.sender`, so they only behave like an oracle when reached
through the contract under probe; `SelectiveRouter` additionally answers honestly
for a chosen address and routes the rest, the shape that defeats a one-question
probe. Declaring the interface on any of them would compile, but would assert a
conformance the test exists to violate.

These four arrived with FIND-003 / FIND-019 and were never baselined, so the
Slither job has been red on this branch since 2026-09-11, independently of any
later commit. Triaged and baselined here; no production contract is involved.

### `low-level-calls` ×10 — **Accepted**

`staticcall` probes in `GyldAtomicSwap.initialize` / `registerSeries`,
`GyldBondToken._probeSanctions`, `IssuanceManager.registerToken`,
`NAVFeedForwarder` ×3, `SanctionsOracleMirror` ×2, `TokenFactory.constructor`.

The count fell by one at audit FIND-008: `GyldBondToken.initialize` and
`setSanctionsList` each used to hold their own copy of the sanctions-oracle probe and
were reported separately. Both now delegate to one `_requireValidSanctionsOracle`, so
`initialize` and `setSanctionsList` cannot drift apart on admission terms. Two results
collapse into one, and the shared helper is the reason the fix is a single site rather
than four. When FIND-008 was reopened the `staticcall` moved one level down, into
`_probeSanctions(oracle, account)`, so the same site can ask about `address(0)` at
admission and about a proposer-supplied SDN address on rotation. Still one result: the
detector reports the function that holds the call, and only one does.

`registerToken` carries **two** probes since audit FIND-009 — `MINTER_ROLE()` and
`maturityTimestamp()`, the second added because `subscribe` now depends on it — but
the count above does not move: this detector reports once per *function*, listing
every low-level call inside it, so both probes land in the one result already
recorded here.

`registerSeries` likewise carries **three** probes since audit FIND-002 — forwarder
`decimals()`, token `decimals()` and forwarder `latestRoundData()`, the third added
because the first two cannot see whether the feed can answer at all — and for the same
reason the count does not move.

`GyldBondToken._requireAccess` is **not** on the list above, and audit FIND-025 read
that absence as the protected call being recorded while the exposed one was not. The
count does not move here either, for a structural reason rather than the per-function
one above: `_requireAccess` calls the installed oracle with a *high-level* call, which
is not in this detector's population at all, so no triage entry was ever skipped. It
does forward all remaining gas, deliberately — the cap belongs on the third-party hop
inside `SanctionsOracleMirror`, not on the token's call to its own oracle. Recorded as
**D-38** in `ARCHITECTURE.md` §17.1, with the measurements and the two declined halves.

This is the repo's probe-before-store idiom: before storing an address that will
be called on the hot path, staticcall it and require a well-formed answer, so a
misconfiguration fails at configuration time rather than on a user's transfer. A
high-level call cannot express "try this and tell me if it worked" without
`try/catch`, which cannot bound gas.

### `assembly` ×4 — **Accepted**

Three `_getStorage()` bodies (ERC-7201 namespaced storage; the assembly *is* the
pattern) and the `create2` in `TokenFactory.deployToken`. Layout is pinned
independently by `ci/check_storage_layout.py`.

### `pragma`, `cyclomatic-complexity`, `naming-convention` — **Accepted**

- `pragma`: the tree pins `=0.8.28` exactly; the detector flags the presence of a
  version declaration across files, not a conflict.
- `cyclomatic-complexity`: `GyldAtomicSwap.executeSwap` is the settlement path —
  signature, expiry, epoch, allowlist, replay, band and inventory checks in one
  function *by design*, because splitting it would move checks away from the state
  they guard.
- `naming-convention`: `_rid` in `KaleidoscopeNAVFeed`.

### `ChainlinkNAVGuard` — `timestamp` ×3, `unused-return` ×2, `pragma` — **Accepted**

- `timestamp` (`activate`, `sync`, `_readCandidate`): the guard's job is to compare
  `block.timestamp` with the source round's `updatedAt` (age limit, no future-dated round)
  and with its own last acceptance (one-hour minimum between advances). Block-time
  granularity is irrelevant against hour-scale bounds, and a validator can only shift
  `block.timestamp` by seconds.
- `unused-return` (`_readCandidate`, `_readIncumbent`): the `startedAt` and
  `answeredInRound` slots of the incumbent's tuple are not needed, and the source's
  `startedAt` is not consumed. The guard never relays them: it republishes
  `updatedAt` for both and `roundId` for `answeredInRound`. The source's own
  `answeredInRound` IS checked (`answeredInRound >= roundId`).
- `pragma`: same as above, `=0.8.28`.

---

## The `--filter-paths` trap

**Do not run `slither . --filter-paths "lib/"`.**

Slither matches that pattern against the **absolute** path. In any checkout whose
own path contains a `lib/` segment — such as the vendored
`kaleidoscope/lib/gyld-contracts` — the pattern matches every file in the project
and Slither reports a confident:

```
0 result(s) found
```

That is a false negative, and it looks exactly like a clean run.

`ci/check_slither.py` runs Slither **unfiltered** and filters afterwards on the
repo-relative path, which is correct regardless of where the repo is checked out.

## Reproducing

```bash
python3 -m venv .venv && ./.venv/bin/pip install slither-analyzer
PATH="$PWD/.venv/bin:$PATH" python3 ci/check_slither.py
```

To re-baseline after triaging a genuinely new finding — **triage it in this
document first**:

```bash
PATH="$PWD/.venv/bin:$PATH" python3 ci/check_slither.py --write
```

Removing code that had a baselined finding is not a failure; the checker prints a
NOTE and you can prune with `--write` when convenient.
