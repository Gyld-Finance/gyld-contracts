// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {DeployChainlinkNAVGuard} from "../script/DeployChainlinkNAVGuard.s.sol";
import {ChainlinkNAVGuard} from "../ChainlinkNAVGuard.sol";
import {KaleidoscopeNAVFeed} from "../KaleidoscopeNAVFeed.sol";
import {NAVFeedForwarder} from "../NAVFeedForwarder.sol";
import {MockChainlinkSource} from "./ChainlinkNAVGuard.t.sol";

/// vm.setEnv is process-global and forge runs test functions in parallel, so every
/// scenario runs sequentially inside one test, each rolled back by a snapshot.
contract DeployChainlinkNAVGuardTest is Test {
    uint256 constant PROD_L2 = 8453;
    uint256 constant ANVIL = 31337;

    address feedOwner = address(0xA1);
    address emergencyUpdater = address(0xA3);
    address proposer = address(0xAA);
    address guardian = address(0xD1);

    KaleidoscopeNAVFeed feed;
    NAVFeedForwarder forwarder;
    MockChainlinkSource source;
    TimelockController timelock;

    function _timelockWithDelay(uint256 delay) internal returns (TimelockController) {
        address[] memory ops = new address[](1);
        ops[0] = proposer;
        return new TimelockController(delay, ops, ops, address(0));
    }

    function _setup(uint256 chainId, uint256 delay) internal {
        vm.chainId(chainId);
        timelock = _timelockWithDelay(delay);
        feed = new KaleidoscopeNAVFeed(feedOwner, "BOND / USD NAV", emergencyUpdater, address(timelock));
        forwarder = new NAVFeedForwarder(address(feed), address(timelock));
        source = new MockChainlinkSource();
        vm.setEnv("CHAINLINK_SOURCE", vm.toString(address(source)));
        vm.setEnv("NAV_FORWARDER", vm.toString(address(forwarder)));
        vm.setEnv("GUARD_GOVERNOR", vm.toString(address(timelock)));
        vm.setEnv("GUARD_GUARDIAN", vm.toString(guardian));
        vm.setEnv("GUARD_DESCRIPTION", "BOND / USD NAV (SmartData)");
    }

    function test_deployScript_scenarios() public {
        uint256 id0 = vm.snapshotState();
        _scenario_test_deploy_devChainDeploysDarkGuard();
        vm.revertToState(id0);
        uint256 id1 = vm.snapshotState();
        _scenario_test_deploy_productionAcceptsFortyEightHourTimelock();
        vm.revertToState(id1);
        uint256 id2 = vm.snapshotState();
        _scenario_test_deploy_productionRejectsShortDelayTimelock();
        vm.revertToState(id2);
        uint256 id3 = vm.snapshotState();
        _scenario_test_deploy_productionRejectsGovernorThatDoesNotOwnForwarder();
        vm.revertToState(id3);
        uint256 id4 = vm.snapshotState();
        _scenario_test_deploy_productionRejectsGuardianEqualToGovernor();
        vm.revertToState(id4);
        uint256 id5 = vm.snapshotState();
        _scenario_test_deploy_missingSourceReverts();
        vm.revertToState(id5);
    }

    function _scenario_test_deploy_devChainDeploysDarkGuard() internal {
        _setup(ANVIL, 1 hours);
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        script.run();
        ChainlinkNAVGuard guard = script.guard();
        assertEq(address(guard.source()), address(source));
        assertEq(address(guard.forwarder()), address(forwarder));
        assertEq(guard.governor(), address(timelock));
        assertEq(guard.guardian(), guardian);
        assertEq(guard.maxSourceAge(), 27 hours);
        assertFalse(guard.activated());
        assertEq(forwarder.upstreamOracle(), address(feed));
    }

    function _scenario_test_deploy_productionAcceptsFortyEightHourTimelock() internal {
        _setup(PROD_L2, 48 hours);
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        script.run();
        assertEq(forwarder.upstreamOracle(), address(feed));
        assertFalse(script.guard().activated());
    }

    function _scenario_test_deploy_productionRejectsShortDelayTimelock() internal {
        _setup(PROD_L2, 48 hours - 1);
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        vm.expectRevert(bytes("DeployChainlinkNAVGuard: GUARD_GOVERNOR timelock delay is below the production floor"));
        script.run();
    }

    function _scenario_test_deploy_productionRejectsGovernorThatDoesNotOwnForwarder() internal {
        _setup(PROD_L2, 48 hours);
        TimelockController other = _timelockWithDelay(48 hours);
        vm.setEnv("GUARD_GOVERNOR", vm.toString(address(other)));
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        vm.expectRevert(bytes("DeployChainlinkNAVGuard: GUARD_GOVERNOR must be the forwarder owner"));
        script.run();
    }

    function _scenario_test_deploy_productionRejectsGuardianEqualToGovernor() internal {
        _setup(PROD_L2, 48 hours);
        vm.setEnv("GUARD_GUARDIAN", vm.toString(address(timelock)));
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        vm.expectRevert(
            bytes(
                "DeployGuards: GUARD_GOVERNOR and GUARD_GUARDIAN must be different addresses on production chainId 8453 (single address defeats the split)"
            )
        );
        script.run();
    }

    function _scenario_test_deploy_missingSourceReverts() internal {
        _setup(PROD_L2, 48 hours);
        vm.setEnv("CHAINLINK_SOURCE", vm.toString(address(0)));
        DeployChainlinkNAVGuard script = new DeployChainlinkNAVGuard();
        vm.expectRevert(bytes("DeployGuards: env var CHAINLINK_SOURCE must not be the zero address"));
        script.run();
    }
}
