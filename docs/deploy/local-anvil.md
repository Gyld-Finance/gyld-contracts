# Deploy to a disposable local Anvil

`DeployDevNet`, `DeployMockUSDC`, `DeployMockStablecoin` and
`DeployAtomicSettlement` accept `runLocalAnvil(string)`. This mode keeps Anvil's
startup chain ID, including 97 and 11155111. DevNet defaults to zero timelock delay
when `TIMELOCK_DELAY_SECONDS` is unset, so it can complete the factory handover
and deploy the demo bond series in one run.

Use the repository-pinned **Foundry v1.5.1**. Pass the literal Anvil WebSocket
URL to the selector, **not** `--rpc-url`. Anvil serves WebSocket RPC on the same
port as HTTP. Use `ws://127.0.0.1:<port>` or `ws://[::1]:<port>` for a disposable
Anvil you started. Unset preconfigured forks, real-network signer settings, and
proxy variables (`HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `WS_PROXY` and their
lowercase forms); local mode rejects configured proxies even with `NO_PROXY`.

The script rejects HTTP URLs, already active forks and redirecting RPC aliases.
Foundry v1.5.1 uses a direct TCP WebSocket connection for both fork reads and
transaction sends; a redirect during the WebSocket handshake is an error.
The script selects that WebSocket endpoint and checks `web3_clientVersion` for
`anvil/`. This confines the RPC connections to the listener you supply; it does
not attest to what that listener itself does. Do not point it at a tunnel or relay.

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
Foundry v1.5.1, Python 3 and `jq`). It runs four broadcasts on each of two fresh
loopback Anvils, checks the deployed delay and all three `tokenByIsin` results
without switching chain IDs, and checks ordinary guards without remote RPCs.
The transport negatives attempt broadcast with a redirecting handshake and with
proxy settings, and check that the diversion listener gets no requests and the
Anvil sender nonce does not change.
