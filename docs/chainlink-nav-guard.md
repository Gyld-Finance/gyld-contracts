# ChainlinkNAVGuard

Stateful guard between a Chainlink SmartData NAV feed and a `NAVFeedForwarder`.
Ships dark: nothing in this repo deploys it, activates it or repoints a forwarder.

```
Gyld own feed -> partner API -> Chainlink nodes -> source -> guard.sync() -> guard -> forwarder -> Aave / Morpho / GyldAtomicSwap
```

`NAVFeedForwarder` delegates every read, so it drops the `KaleidoscopeNAVFeed` write
safeguards. The guard re-imposes them on what it exposes.

## Acceptance rules

Every `sync()`, and the first candidate inside `activate()`:

| Rule | Value |
|---|---|
| Source decimals | 8 |
| Round | `roundId != 0`, `answeredInRound >= roundId` |
| Timestamp | `updatedAt != 0`, not in the future, `now - updatedAt <= maxSourceAge` (27h recommended, 1h to 72h allowed) |
| Range | inclusive $0.30 to $2.00 |
| Step | inclusive ±10% against the last **accepted** answer (`activate`: against the incumbent) |
| Order (`sync`) | round and `updatedAt` strictly newer than the accepted round |
| Spacing (`sync`) | at least 1h since the last acceptance |

A rejected `sync()` reverts and changes nothing. A gap larger than the 10% step is an
incident for a separately approved remediation: there is no ramp, anchor reset or bypass.

## Reads

`latestAnswer`, `latestRoundData` and `getRoundData(current)` return the last accepted round
with the source's original `updatedAt`, however old, and never revert once activated. The
guard never restamps time. `getRoundData` for any other round reverts. Consumers that do not
age-check (Morpho, Aave `latestAnswer`) keep the last accepted price through an outage; a
risk-approved lender-side containment policy is a listing precondition.

## Roles

| Role | Can | Cannot |
|---|---|---|
| anyone | `sync()` | choose a value |
| `guardian` | `pause()`: stop acceptance of new rounds | resume, write a price, change bounds, touch token transfers |
| `governor` (the forwarder owner, a timelock) | `activate(expectedIncumbent)`, `resume()` | write a price or relax a bound |

Pausing does not stop Chainlink's own signer; when the input is suspect the incident
procedure pairs it with vendor-side quarantine. After `resume()` the next `sync()` runs the
full rules.

## Cutover

Deploy with `contracts/script/DeployChainlinkNAVGuard.s.sol`, then schedule ONE timelock
batch, in this order:

1. `guard.activate(<current forwarder upstream>)`: reads the forwarder's current upstream
   at execution, requires it to equal the argument and to hold a valid answer, and bounds
   the fresh source round against it.
2. `forwarder.setUpstreamOracle(guard)`.

`guard.decimals()` reverts until activation, so the forwarder's own probe refuses to repoint
at an unactivated guard. If either step reverts the batch reverts and the incumbent stays.
A queued batch whose incumbent moved, or whose source round went stale or out of band, fails
at execution and must be cancelled and rescheduled.

## Not covered here

Token pause and sanctions behaviour during liquidation, finalized on-chain governance
attestation, the Chainlink feed set and the production repoint are separate release gates.
