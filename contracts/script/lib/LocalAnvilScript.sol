// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script} from "forge-std/Script.sol";
import {DeployGuards} from "./DeployGuards.sol";

/// @dev Ordinary `run()` keeps the chain-id guards. Local mode instead selects and
///      checks its own RPC fork before running any deploy logic.
abstract contract LocalAnvilScript is Script {
    DeployGuards.ChainContext internal chain;

    function run() external {
        _run();
    }

    /// @notice For disposable loopback Anvil only. Invoke without `--rpc-url`.
    function runLocalAnvil(string memory rpcUrl) external {
        chain = DeployGuards.selectLocalAnvil(rpcUrl);
        _run();
        delete chain;
    }

    function _run() internal virtual;
}
