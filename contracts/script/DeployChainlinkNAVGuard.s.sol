// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {ChainlinkNAVGuard} from "../ChainlinkNAVGuard.sol";
import {NAVFeedForwarder} from "../NAVFeedForwarder.sol";
import {DeployGuards, ITimelockLike} from "./lib/DeployGuards.sol";

/// @title DeployChainlinkNAVGuard
/// @notice Deploys one ChainlinkNAVGuard for one (chain, token, forwarder, Chainlink feed)
///         row. It never repoints the forwarder and never activates the guard: both happen
///         later, in one reviewed timelock batch (`guard.activate(incumbent)` then
///         `forwarder.setUpstreamOracle(guard)`).
///
/// Environment variables
///   CHAINLINK_SOURCE         The reviewed Chainlink SmartData feed for this series.
///   NAV_FORWARDER            The NAVFeedForwarder Aave/Morpho read.
///   GUARD_GOVERNOR           Must equal NAV_FORWARDER.owner(). On production it must be a
///                            TimelockController with getMinDelay() at or above the floor.
///   GUARD_GUARDIAN           Ripcord key. Pauses acceptance only. Must differ from governor.
///   GUARD_MAX_SOURCE_AGE_SECS  Defaults to 27 hours.
///   GUARD_DESCRIPTION        Label returned by description().
contract DeployChainlinkNAVGuard is Script {
    ChainlinkNAVGuard public guard;

    function run() external {
        address source = DeployGuards.envAddressRequired("CHAINLINK_SOURCE");
        address forwarder = DeployGuards.envAddressRequired("NAV_FORWARDER");
        address governor = DeployGuards.envAddressRequired("GUARD_GOVERNOR");
        address guardian = DeployGuards.envAddressRequired("GUARD_GUARDIAN");
        uint256 maxSourceAge = vm.envOr("GUARD_MAX_SOURCE_AGE_SECS", uint256(27 hours));
        string memory description = vm.envString("GUARD_DESCRIPTION");

        require(forwarder.code.length != 0, "DeployChainlinkNAVGuard: NAV_FORWARDER has no code");
        require(source.code.length != 0, "DeployChainlinkNAVGuard: CHAINLINK_SOURCE has no code");
        require(
            NAVFeedForwarder(forwarder).owner() == governor,
            "DeployChainlinkNAVGuard: GUARD_GOVERNOR must be the forwarder owner"
        );
        DeployGuards.requireProdContract(governor, "GUARD_GOVERNOR");
        DeployGuards.requireDistinct(governor, guardian, "GUARD_GOVERNOR", "GUARD_GUARDIAN");
        if (!DeployGuards.isDevChain()) {
            require(
                ITimelockLike(governor).getMinDelay() >= DeployGuards.minTimelockDelay(),
                "DeployChainlinkNAVGuard: GUARD_GOVERNOR timelock delay is below the production floor"
            );
        }

        vm.startBroadcast();
        guard = new ChainlinkNAVGuard{
            salt: DeployGuards.vacantSalt(
                string.concat("DeployChainlinkNAVGuard:", description),
                abi.encodePacked(
                    type(ChainlinkNAVGuard).creationCode,
                    abi.encode(source, forwarder, governor, guardian, maxSourceAge, description)
                )
            )
        }(source, forwarder, governor, guardian, maxSourceAge, description);
        vm.stopBroadcast();

        console.log("CHAINLINK_NAV_GUARD_ADDRESS=%s", address(guard));
        console.log("  source:    %s", source);
        console.log("  forwarder: %s", forwarder);
        console.log("  governor:  %s", governor);
        console.log("  guardian:  %s", guardian);
        console.log("Not activated and not repointed. Schedule guard.activate(<current upstream>) then");
        console.log("forwarder.setUpstreamOracle(guard) as ONE timelock batch.");
    }
}
