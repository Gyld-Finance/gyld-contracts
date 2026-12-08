#!/usr/bin/env bash
# Linux integration check. All broadcasts use unlocked accounts on disposable loopback Anvil.
set -euo pipefail
cd "$(dirname "$0")/.."

# Keep Foundry from picking up chain/deployer overrides or sharing broadcast artifacts.
[[ ! -e .env ]] || { echo 'Run in a clean checkout without a .env file' >&2; exit 1; }
exec_clean() { env -i HOME="$HOME" PATH="$PATH" "$@"; }

check_chain() (
    set -euo pipefail
    local chain=$1 work pid='' fixture_pid='' child='' rpc sender dir factory timelock manager usdc gusd swap isin label token hash address
    work=$(mktemp -d)
    trap '
        for child in "$fixture_pid" "$pid"; do
            if [[ -n $child ]]; then
                kill "$child" 2>/dev/null || true
                wait "$child" 2>/dev/null || true
            fi
        done
        rm -rf "$work"
    ' EXIT
    env -i HOME="$HOME" PATH="$PATH" anvil --host 127.0.0.1 --port 0 --chain-id "$chain" --config-out "$work/anvil.json" \
        >"$work/anvil.log" 2>&1 &
    pid=$!
    for _ in {1..100}; do
        grep -qs '^Listening on 127\.0\.0\.1:' "$work/anvil.log" && break
        sleep 0.1
    done
    rpc="ws://$(awk '/^Listening on 127\.0\.0\.1:/ { print $3; exit }' "$work/anvil.log")"
    [[ $rpc =~ ^ws://127\.0\.0\.1:[0-9]+$ ]]
    [[ $(exec_clean cast chain-id --rpc-url "$rpc") == "$chain" ]]
    sender=$(jq -er '.available_accounts[0]' "$work/anvil.json")
    hash=$(exec_clean cast block 0 --json --rpc-url "$rpc" | jq -er '.hash')
    dir=contracts/script

    run_forge() {
        exec_clean FOUNDRY_BROADCAST="$work/broadcast" FOUNDRY_CONFIG="${test_config:-foundry.toml}" \
            ${test_proxy:+"$test_proxy"} forge script "$@" --skip test
    }
    local_deploy() {
        local script=$1; shift
        exec_clean FOUNDRY_BROADCAST="$work/broadcast" "$@" forge script "$dir/$script.s.sol" \
            --sig 'runLocalAnvil(string)' "$rpc" --sender "$sender" --unlocked --broadcast --skip test >"$work/$script.log" 2>&1 \
            || { tail -80 "$work/$script.log" >&2; return 1; }
    }
    deployment_address() {
        awk -F= -v label="$2" '$1 == "  " label && !seen++ { print $2 }' "$work/$1.log"
    }
    expect_revert() {
        local reason=$1; shift
        if run_forge "$@" >"$work/negative.log" 2>&1 || ! grep -Fq "$reason" "$work/negative.log"; then
            tail -80 "$work/negative.log" >&2
            return 1
        fi
    }

    if [[ $chain == 97 ]]; then
        # Linux routes 0.0.0.0 back to our loopback listener. The URL itself is not
        # an allowed loopback literal, even though this RPC really says "anvil/…".
        local nonloopback="${rpc/127.0.0.1/0.0.0.0}"
        [[ $(exec_clean cast client --rpc-url "$nonloopback") == anvil/* ]]
        expect_revert 'expected a loopback WebSocket RPC URL' "$dir/DeployMockUSDC.s.sol" \
            --sig 'runLocalAnvil(string)' "$nonloopback"
        expect_revert 'expected a loopback WebSocket RPC URL' "$dir/DeployMockUSDC.s.sol" \
            --sig 'runLocalAnvil(string)' "${rpc/ws:/http:}"
        expect_revert 'omit --rpc-url' "$dir/DeployMockUSDC.s.sol" \
            --rpc-url "$rpc" --sig 'runLocalAnvil(string)' "$rpc"
        awk -v url="$rpc" -v target="$nonloopback" '
            { print } $0 == "[rpc_endpoints]" { printf "\"%s\" = \"%s\"\n", url, target }
        ' foundry.toml >"$work/alias.toml"
        test_config="$work/alias.toml" expect_revert 'local RPC URL aliases are not allowed' \
            "$dir/DeployMockUSDC.s.sol" --sig 'runLocalAnvil(string)' "$rpc"
        expect_revert 'is dev-only and is NOT production-safe on chainId 97' \
            "$dir/DeployMockUSDC.s.sol" --rpc-url "$rpc"
        expect_revert 'GOVERNANCE_MULTISIG is required on chainId 97' \
            "$dir/DeployDevNet.s.sol" --rpc-url "$rpc"

        local redirect_port destination_port proxy_key nonce_before
        nonce_before=$(exec_clean cast nonce "$sender" --rpc-url "$rpc")
        env -i HOME="$HOME" PATH="$PATH" python3 ci/local_anvil_transport_fixture.py >"$work/transport.log" 2>&1 &
        fixture_pid=$!
        for _ in {1..100}; do
            grep -qs '^ports ' "$work/transport.log" && break
            sleep 0.1
        done
        read -r _ redirect_port destination_port <"$work/transport.log"
        [[ $redirect_port =~ ^[0-9]+$ && $destination_port =~ ^[0-9]+$ ]]
        local -a broadcast_mock=("$dir/DeployMockUSDC.s.sol" --sender "$sender" --unlocked --broadcast
                                 --sig 'runLocalAnvil(string)')
        expect_revert '307 Temporary Redirect' "${broadcast_mock[@]}" "ws://127.0.0.1:$redirect_port"
        grep -Fq 'redirect sent (upgrade=websocket)' "$work/transport.log"
        for proxy_key in HTTP_PROXY http_proxy HTTPS_PROXY https_proxy ALL_PROXY all_proxy WS_PROXY ws_proxy; do
            test_proxy="$proxy_key=http://127.0.0.1:$destination_port" \
                expect_revert 'unset proxies for local Anvil' "${broadcast_mock[@]}" "$rpc"
        done
        if grep -Fq 'destination contacted' "$work/transport.log"; then
            echo 'FAIL: redirect destination or proxy was contacted' >&2
            exit 1
        fi
        [[ $(exec_clean cast nonce "$sender" --rpc-url "$rpc") == "$nonce_before" ]]
        echo 'PASS: redirected handshake and configured proxies rejected; no diverted requests or broadcasts'
    else
        # Simulate ordinary Sepolia behavior offline, with no local opt-in and no broadcast.
        run_forge "$dir/DeployDevNet.s.sol" --rpc-url "$rpc" --sender "$sender" >"$work/sepolia-default.log" 2>&1 \
            || { tail -80 "$work/sepolia-default.log" >&2; exit 1; }
        grep -Fq 'Delay: 172800 seconds' "$work/sepolia-default.log"
    fi

    local_deploy DeployDevNet
    local_deploy DeployMockUSDC
    local_deploy DeployMockStablecoin
    manager=$(deployment_address DeployDevNet ISSUANCE_MANAGER)
    factory=$(deployment_address DeployDevNet FACTORY_ADDRESS)
    timelock=$(deployment_address DeployDevNet TIMELOCK_ADDRESS)
    usdc=$(deployment_address DeployMockUSDC USDC_CONTRACT_ADDRESS)
    gusd=$(deployment_address DeployMockStablecoin USDC_ADDRESS)
    local_deploy DeployAtomicSettlement USDC_ADDRESS="$usdc" EVM_ISSUANCE_MANAGER="$manager" TIMELOCK_ADDRESS="$timelock"
    swap=$(deployment_address DeployAtomicSettlement EVM_ATOMIC_SWAP)

    for address in "$usdc" "$gusd" "$swap"; do
        [[ $(exec_clean cast code "$address" --rpc-url "$rpc") != 0x ]]
    done
    [[ $(exec_clean cast call "$timelock" 'getMinDelay()(uint256)' --rpc-url "$rpc") == 0 ]]
    for label in CAT C KO; do
        case $label in
            CAT) isin=US14913UBF66 ;;
            C) isin=US172967LD18 ;;
            KO) isin=US191216DP21 ;;
        esac
        token=$(exec_clean cast call "$factory" 'tokenByIsin(string)(address)' "$isin" --rpc-url "$rpc")
        [[ $token == "$(deployment_address DeployDevNet "TOKEN_$label")" ]]
        [[ $(exec_clean cast code "$token" --rpc-url "$rpc") != 0x ]]
    done
    [[ $(exec_clean cast chain-id --rpc-url "$rpc") == "$chain" ]]
    [[ $(exec_clean cast block 0 --json --rpc-url "$rpc" | jq -er '.hash') == "$hash" ]]
    echo "PASS: chain $chain — deploys broadcast in place, delay 0, all three tokenByIsin lookups match"
)

check_chain 97
check_chain 11155111
