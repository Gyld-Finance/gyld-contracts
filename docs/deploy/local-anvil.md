# Deploy to a disposable local Anvil

`DeployDevNet`, `DeployMockUSDC`, `DeployMockStablecoin` and
`DeployAtomicSettlement` accept `runLocalAnvil(string)`. This mode keeps Anvil's
startup chain ID, including 97 and 11155111. DevNet defaults to zero timelock delay
when `TIMELOCK_DELAY_SECONDS` is unset, so it can complete the factory handover
and deploy the demo bond series in one run.

Pass the literal Anvil RPC URL to the selector, **not** `--rpc-url`. Unset any
preconfigured fork, signer or environment settings for real networks first. The
URL must be `http://127.0.0.1:<port>` or `http://[::1]:<port>`; use the direct
listener of a disposable Anvil that you started, not a proxy or tunnel. The
script rejects an already active fork, selects this URL as the broadcast target,
and checks that its `web3_clientVersion` starts with `anvil/`. A client version
string is not proof of locality on its own.

For example, with `RPC` set to that loopback URL and `SENDER` set to an account
unlocked by that Anvil instance:

```sh
export FOUNDRY_BROADCAST="$(mktemp -d)" # keep local artifacts separate from real-network runs
forge script contracts/script/DeployDevNet.s.sol \
  --sig 'runLocalAnvil(string)' "$RPC" --sender "$SENDER" --unlocked --broadcast
```

Use the same selector and RPC argument for the other three scripts.
`DeployAtomicSettlement` still needs `EVM_ISSUANCE_MANAGER` and `USDC_ADDRESS`
from the earlier deployments; use the new `TIMELOCK_ADDRESS` to test the swap
admin handover. Don't use `--resume` for this flow: Forge resume skips script
execution and its guards. Start a fresh disposable node to retry a failed run.

Ordinary `run()` is unchanged: chain 97 still uses the production guards, and
ordinary Sepolia keeps its existing development allowlist behavior and 48-hour
DevNet default. No real-network allowlist entries have been added.

Run `./ci/test_local_anvil_deploy.sh` from a clean checkout on Linux (requires
Foundry and `jq`). It runs four broadcasts on each of two fresh loopback Anvils,
checks the deployed delay and all three `tokenByIsin` results without switching
chain IDs, and tests the ordinary and rejected paths without remote RPCs.
