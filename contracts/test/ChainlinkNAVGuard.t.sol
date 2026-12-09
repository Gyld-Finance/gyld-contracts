// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ChainlinkNAVGuard} from "../ChainlinkNAVGuard.sol";
import {KaleidoscopeNAVFeed} from "../KaleidoscopeNAVFeed.sol";
import {NAVFeedForwarder} from "../NAVFeedForwarder.sol";
import {IUpstreamOracle} from "../interfaces/AggregatorV3Interface.sol";

contract MockChainlinkSource is IUpstreamOracle {
    uint80 public round;
    int256 public price;
    uint256 public ts;
    uint80 public answeredIn;
    uint8 public dec = 8;
    bool public broken;

    function post(int256 price_, uint256 ts_) external {
        round += 1;
        price = price_;
        ts = ts_;
        answeredIn = round;
    }

    function setRaw(uint80 round_, int256 price_, uint256 ts_, uint80 answeredIn_) external {
        round = round_;
        price = price_;
        ts = ts_;
        answeredIn = answeredIn_;
    }

    function setDecimals(uint8 d) external {
        dec = d;
    }

    function setBroken(bool b) external {
        broken = b;
    }

    function decimals() external view returns (uint8) {
        require(!broken, "source down");
        return dec;
    }

    function description() external pure returns (string memory) {
        return "SmartData NAV";
    }

    function version() external pure returns (uint256) {
        return 1;
    }

    function getRoundData(uint80) external view returns (uint80, int256, uint256, uint256, uint80) {
        return (round, price, ts, ts, answeredIn);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!broken, "source down");
        return (round, price, ts, ts, answeredIn);
    }

    function latestAnswer() external view returns (int256) {
        return price;
    }
}

contract ChainlinkNAVGuardTest is Test {
    uint256 constant T0 = 1_750_000_000;
    uint256 constant MAX_AGE = 27 hours;
    uint256 constant DELAY = 48 hours;

    KaleidoscopeNAVFeed incumbent;
    NAVFeedForwarder forwarder;
    MockChainlinkSource source;
    ChainlinkNAVGuard guard;
    TimelockController timelock;

    address feedOwner = address(0xA1);
    address emergencyUpdater = address(0xA3);
    address proposer = address(0xAA);
    address guardian = address(0xD1);
    address stranger = address(0xB1);

    function setUp() public {
        vm.warp(T0);
        address[] memory ops = new address[](1);
        ops[0] = proposer;
        timelock = new TimelockController(DELAY, ops, ops, address(0));

        incumbent = new KaleidoscopeNAVFeed(feedOwner, "BOND / USD NAV", emergencyUpdater, address(timelock));
        forwarder = new NAVFeedForwarder(address(incumbent), address(timelock));
        source = new MockChainlinkSource();
        guard = new ChainlinkNAVGuard(
            address(source), address(forwarder), address(timelock), guardian, MAX_AGE, "BOND / USD NAV (SmartData)"
        );

        vm.prank(feedOwner);
        incumbent.updateAnswer(100_000_000);
        source.post(101_000_000, vm.getBlockTimestamp());
    }

    function _activateDirect() internal {
        vm.prank(address(timelock));
        guard.activate(address(incumbent));
    }

    function _batch() internal view returns (address[] memory t, uint256[] memory v, bytes[] memory d) {
        t = new address[](2);
        v = new uint256[](2);
        d = new bytes[](2);
        t[0] = address(guard);
        d[0] = abi.encodeCall(ChainlinkNAVGuard.activate, (address(incumbent)));
        t[1] = address(forwarder);
        d[1] = abi.encodeCall(NAVFeedForwarder.setUpstreamOracle, (address(guard)));
    }

    function _scheduleBatch() internal returns (bytes32 salt) {
        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        salt = keccak256("guard-cutover");
        vm.prank(proposer);
        timelock.scheduleBatch(t, v, d, bytes32(0), salt, DELAY);
    }

    function _executeBatch(bytes32 salt) internal {
        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        vm.prank(proposer);
        timelock.executeBatch(t, v, d, bytes32(0), salt);
    }

    function _cutover() internal {
        bytes32 salt = _scheduleBatch();
        skip(DELAY);
        source.post(102_000_000, vm.getBlockTimestamp());
        _executeBatch(salt);
    }

    function _fwdRound() internal view returns (uint80 id, int256 answer, uint256 updatedAt) {
        (id, answer,, updatedAt,) = forwarder.latestRoundData();
        assertEq(forwarder.latestAnswer(), answer);
    }

    function _post(int256 price) internal {
        source.post(price, vm.getBlockTimestamp());
    }

    // ── constructor ───────────────────────────────────────────────────────────

    function test_constructor_pinsConfig() public view {
        assertEq(address(guard.source()), address(source));
        assertEq(address(guard.forwarder()), address(forwarder));
        assertEq(guard.governor(), address(timelock));
        assertEq(guard.guardian(), guardian);
        assertEq(guard.maxSourceAge(), MAX_AGE);
        assertFalse(guard.activated());
        assertFalse(guard.paused());
    }

    function test_constructor_zeroAddressReverts() public {
        vm.expectRevert(ChainlinkNAVGuard.ZeroAddress.selector);
        new ChainlinkNAVGuard(address(0), address(forwarder), address(timelock), guardian, MAX_AGE, "x");
        vm.expectRevert(ChainlinkNAVGuard.ZeroAddress.selector);
        new ChainlinkNAVGuard(address(source), address(0), address(timelock), guardian, MAX_AGE, "x");
        vm.expectRevert(ChainlinkNAVGuard.ZeroAddress.selector);
        new ChainlinkNAVGuard(address(source), address(forwarder), address(0), guardian, MAX_AGE, "x");
        vm.expectRevert(ChainlinkNAVGuard.ZeroAddress.selector);
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), address(0), MAX_AGE, "x");
    }

    function test_constructor_circularSourceReverts() public {
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.InvalidSource.selector, address(forwarder)));
        new ChainlinkNAVGuard(address(forwarder), address(forwarder), address(timelock), guardian, MAX_AGE, "x");
    }

    function test_constructor_governorEqualGuardianReverts() public {
        vm.expectRevert(ChainlinkNAVGuard.RolesNotDistinct.selector);
        new ChainlinkNAVGuard(address(source), address(forwarder), guardian, guardian, MAX_AGE, "x");
    }

    function test_constructor_sourceAgeLimitBounds() public {
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.InvalidSourceAgeLimit.selector, 1 hours - 1));
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, 1 hours - 1, "x");
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.InvalidSourceAgeLimit.selector, 72 hours + 1));
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, 72 hours + 1, "x");
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, 1 hours, "x");
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, 72 hours, "x");
    }

    function test_constructor_sourceWrongDecimalsReverts() public {
        source.setDecimals(18);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceWrongDecimals.selector, uint8(18)));
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, MAX_AGE, "x");
    }

    function test_constructor_sourceUnreadableReverts() public {
        source.setBroken(true);
        vm.expectRevert(ChainlinkNAVGuard.SourceUnreadable.selector);
        new ChainlinkNAVGuard(address(source), address(forwarder), address(timelock), guardian, MAX_AGE, "x");
    }

    // ── before activation ─────────────────────────────────────────────────────

    function test_unactivated_readsRevert() public {
        vm.expectRevert(ChainlinkNAVGuard.NotActivated.selector);
        guard.latestAnswer();
        vm.expectRevert(ChainlinkNAVGuard.NotActivated.selector);
        guard.latestRoundData();
        vm.expectRevert(ChainlinkNAVGuard.NotActivated.selector);
        guard.decimals();
    }

    function test_unactivated_forwarderRefusesToRepoint() public {
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(NAVFeedForwarder.InvalidOracle.selector, address(guard)));
        forwarder.setUpstreamOracle(address(guard));
        assertEq(forwarder.upstreamOracle(), address(incumbent));
    }

    function test_unactivated_syncReverts() public {
        vm.expectRevert(ChainlinkNAVGuard.NotActivated.selector);
        guard.sync();
    }

    // ── activation ────────────────────────────────────────────────────────────

    function test_activate_nonGovernorReverts() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGovernor.selector, stranger));
        guard.activate(address(incumbent));
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGovernor.selector, guardian));
        guard.activate(address(incumbent));
    }

    function test_activate_seedsFromFreshSourceRound() public {
        _activateDirect();
        assertTrue(guard.activated());
        (uint80 id, int256 answer,, uint256 updatedAt,) = guard.latestRoundData();
        assertEq(id, source.round());
        assertEq(answer, 101_000_000);
        assertEq(updatedAt, T0);
        assertEq(guard.decimals(), 8);
    }

    function test_activate_twiceReverts() public {
        _activateDirect();
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.AlreadyActivated.selector);
        guard.activate(address(incumbent));
    }

    function test_activate_wrongExpectedIncumbentReverts() public {
        vm.prank(address(timelock));
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.UnexpectedIncumbent.selector, address(source), address(incumbent))
        );
        guard.activate(address(source));
        assertFalse(guard.activated());
    }

    function test_activate_afterPointerMovedReverts() public {
        KaleidoscopeNAVFeed other = new KaleidoscopeNAVFeed(feedOwner, "other", emergencyUpdater, address(timelock));
        vm.prank(feedOwner);
        other.updateAnswer(100_000_000);
        vm.prank(address(timelock));
        forwarder.setUpstreamOracle(address(other));
        vm.prank(address(timelock));
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.UnexpectedIncumbent.selector, address(incumbent), address(other))
        );
        guard.activate(address(incumbent));
    }

    function test_activate_whilePausedReverts() public {
        vm.prank(guardian);
        guard.pause();
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.IsPaused.selector);
        guard.activate(address(incumbent));
    }

    function test_activate_incumbentWithNoPriceReverts() public {
        KaleidoscopeNAVFeed empty = new KaleidoscopeNAVFeed(feedOwner, "empty", emergencyUpdater, address(timelock));
        vm.prank(address(timelock));
        forwarder.setUpstreamOracle(address(empty));
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.InvalidIncumbent.selector);
        guard.activate(address(empty));
    }

    function _guardOverMockIncumbent(uint80 round, uint80 answeredIn) internal returns (ChainlinkNAVGuard g) {
        MockChainlinkSource mock = new MockChainlinkSource();
        mock.setRaw(round, 100_000_000, vm.getBlockTimestamp(), answeredIn);
        NAVFeedForwarder fwd = new NAVFeedForwarder(address(mock), address(timelock));
        g = new ChainlinkNAVGuard(
            address(source), address(fwd), address(timelock), guardian, MAX_AGE, "BOND / USD NAV (SmartData)"
        );
        vm.prank(address(timelock));
        g.activate(address(mock));
    }

    function test_activate_incumbentWithAnsweredInRoundBehindRoundReverts() public {
        MockChainlinkSource mock = new MockChainlinkSource();
        mock.setRaw(5, 100_000_000, vm.getBlockTimestamp(), 4);
        NAVFeedForwarder fwd = new NAVFeedForwarder(address(mock), address(timelock));
        ChainlinkNAVGuard g = new ChainlinkNAVGuard(
            address(source), address(fwd), address(timelock), guardian, MAX_AGE, "BOND / USD NAV (SmartData)"
        );
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.InvalidIncumbent.selector);
        g.activate(address(mock));
        assertFalse(g.activated());
    }

    function test_activate_incumbentWithRoundZeroReverts() public {
        MockChainlinkSource mock = new MockChainlinkSource();
        mock.setRaw(0, 100_000_000, vm.getBlockTimestamp(), 0);
        NAVFeedForwarder fwd = new NAVFeedForwarder(address(mock), address(timelock));
        ChainlinkNAVGuard g = new ChainlinkNAVGuard(
            address(source), address(fwd), address(timelock), guardian, MAX_AGE, "BOND / USD NAV (SmartData)"
        );
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.InvalidIncumbent.selector);
        g.activate(address(mock));
    }

    function test_activate_incumbentWithCompleteRoundSucceeds() public {
        ChainlinkNAVGuard g = _guardOverMockIncumbent(5, 5);
        assertTrue(g.activated());
    }

    function test_activate_firstCandidateAtPlus10PercentSucceeds() public {
        source.post(110_000_000, vm.getBlockTimestamp());
        _activateDirect();
        assertEq(guard.latestAnswer(), 110_000_000);
    }

    function test_activate_firstCandidateJustOverPlus10PercentReverts() public {
        source.post(110_000_001, vm.getBlockTimestamp());
        vm.prank(address(timelock));
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.PriceDeviationTooLarge.selector, int256(110_000_001), int256(100_000_000))
        );
        guard.activate(address(incumbent));
        assertFalse(guard.activated());
    }

    function test_activate_firstCandidateAtMinus10PercentSucceeds() public {
        source.post(90_000_000, vm.getBlockTimestamp());
        _activateDirect();
        assertEq(guard.latestAnswer(), 90_000_000);
    }

    function test_activate_firstCandidateJustUnderMinus10PercentReverts() public {
        source.post(89_999_999, vm.getBlockTimestamp());
        vm.prank(address(timelock));
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.PriceDeviationTooLarge.selector, int256(89_999_999), int256(100_000_000))
        );
        guard.activate(address(incumbent));
    }

    function test_activate_staleFirstCandidateReverts() public {
        skip(MAX_AGE + 1);
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceTooOld.selector, T0, MAX_AGE));
        guard.activate(address(incumbent));
    }

    // ── absolute range, inclusive ─────────────────────────────────────────────

    function _incumbentAt(int256 price) internal {
        KaleidoscopeNAVFeed feed = new KaleidoscopeNAVFeed(feedOwner, "ranged", emergencyUpdater, address(timelock));
        vm.prank(feedOwner);
        feed.updateAnswer(price);
        vm.prank(address(timelock));
        forwarder.setUpstreamOracle(address(feed));
        incumbent = feed;
    }

    function test_range_floorInclusive() public {
        _incumbentAt(30_500_000);
        source.post(30_000_000, vm.getBlockTimestamp());
        _activateDirect();
        assertEq(guard.latestAnswer(), 30_000_000);
    }

    function test_range_belowFloorReverts() public {
        _incumbentAt(30_500_000);
        source.post(29_999_999, vm.getBlockTimestamp());
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.AnswerOutOfRange.selector, int256(29_999_999)));
        guard.activate(address(incumbent));
    }

    function test_range_ceilingInclusive() public {
        _incumbentAt(195_000_000);
        source.post(200_000_000, vm.getBlockTimestamp());
        _activateDirect();
        assertEq(guard.latestAnswer(), 200_000_000);
    }

    function test_range_aboveCeilingReverts() public {
        _incumbentAt(195_000_000);
        source.post(200_000_001, vm.getBlockTimestamp());
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.AnswerOutOfRange.selector, int256(200_000_001)));
        guard.activate(address(incumbent));
    }

    function test_range_negativeAndZeroRevert() public {
        _activateDirect();
        skip(1 hours);
        source.post(0, vm.getBlockTimestamp());
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.AnswerOutOfRange.selector, int256(0)));
        guard.sync();
        source.post(-1, vm.getBlockTimestamp());
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.AnswerOutOfRange.selector, int256(-1)));
        guard.sync();
    }

    // ── sync ──────────────────────────────────────────────────────────────────

    function test_sync_acceptsNewerRoundAndPreservesSourceTimestamp() public {
        _activateDirect();
        skip(2 hours);
        uint256 postedAt = vm.getBlockTimestamp() - 30 minutes;
        source.post(103_000_000, postedAt);
        vm.prank(stranger);
        guard.sync();
        (uint80 id, int256 answer,, uint256 updatedAt,) = guard.latestRoundData();
        assertEq(id, source.round());
        assertEq(answer, 103_000_000);
        assertEq(updatedAt, postedAt);
        assertEq(guard.acceptedAt(), vm.getBlockTimestamp());
    }

    function test_sync_emitsEvent() public {
        _activateDirect();
        skip(1 hours);
        _post(102_000_000);
        vm.expectEmit(false, false, false, true);
        emit ChainlinkNAVGuard.Synced(source.round(), 102_000_000, vm.getBlockTimestamp(), 101_000_000);
        guard.sync();
    }

    function test_sync_sameRoundReverts() public {
        _activateDirect();
        skip(1 hours);
        uint80 r = source.round();
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.RoundNotNewer.selector, r, r));
        guard.sync();
    }

    function test_sync_olderRoundIdReverts() public {
        source.post(101_000_000, vm.getBlockTimestamp());
        _activateDirect();
        skip(1 hours);
        uint80 accepted = source.round();
        source.setRaw(accepted - 1, 102_000_000, vm.getBlockTimestamp(), accepted - 1);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.RoundNotNewer.selector, accepted - 1, accepted));
        guard.sync();
    }

    function test_sync_newerRoundWithNonAdvancingTimestampReverts() public {
        _activateDirect();
        skip(1 hours);
        source.post(102_000_000, T0);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.TimestampNotNewer.selector, T0, T0));
        guard.sync();
    }

    function test_sync_incompleteRoundReverts() public {
        _activateDirect();
        skip(1 hours);
        uint80 next = source.round() + 1;
        source.setRaw(next, 102_000_000, vm.getBlockTimestamp(), next - 1);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceRoundIncomplete.selector, next, next - 1));
        guard.sync();
    }

    function test_sync_zeroRoundIdReverts() public {
        _activateDirect();
        skip(1 hours);
        source.setRaw(0, 102_000_000, vm.getBlockTimestamp(), 0);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceRoundIncomplete.selector, uint80(0), uint80(0)));
        guard.sync();
    }

    function test_sync_futureTimestampReverts() public {
        _activateDirect();
        skip(1 hours);
        source.post(102_000_000, vm.getBlockTimestamp() + 1);
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.SourceTimestampInvalid.selector, vm.getBlockTimestamp() + 1, vm.getBlockTimestamp())
        );
        guard.sync();
    }

    function test_sync_zeroTimestampReverts() public {
        _activateDirect();
        skip(1 hours);
        source.post(102_000_000, 0);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceTimestampInvalid.selector, 0, vm.getBlockTimestamp()));
        guard.sync();
    }

    function test_sync_sourceAgeBoundary() public {
        _activateDirect();
        skip(MAX_AGE + 1 hours);
        source.post(102_000_000, vm.getBlockTimestamp() - MAX_AGE);
        guard.sync();
        assertEq(guard.latestAnswer(), 102_000_000);

        skip(1 hours);
        uint256 stale = vm.getBlockTimestamp() - MAX_AGE - 1;
        source.post(103_000_000, stale);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceTooOld.selector, stale, MAX_AGE));
        guard.sync();
    }

    function test_sync_wrongDecimalsReverts() public {
        _activateDirect();
        skip(1 hours);
        _post(102_000_000);
        source.setDecimals(18);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.SourceWrongDecimals.selector, uint8(18)));
        guard.sync();
    }

    function test_sync_sourceUnavailableReverts() public {
        _activateDirect();
        skip(1 hours);
        _post(102_000_000);
        source.setBroken(true);
        vm.expectRevert(ChainlinkNAVGuard.SourceUnreadable.selector);
        guard.sync();
        assertEq(guard.latestAnswer(), 101_000_000);
    }

    function test_sync_minIntervalBoundary() public {
        _activateDirect();
        skip(1 hours - 1);
        _post(102_000_000);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.AcceptTooSoon.selector, guard.acceptedAt() + 1 hours));
        guard.sync();
        skip(1);
        guard.sync();
        assertEq(guard.latestAnswer(), 102_000_000);
    }

    function test_sync_stepPlus10PercentInclusive() public {
        _activateDirect();
        skip(1 hours);
        _post(111_100_000);
        guard.sync();
        assertEq(guard.latestAnswer(), 111_100_000);
    }

    function test_sync_stepJustOverPlus10PercentReverts() public {
        _activateDirect();
        skip(1 hours);
        _post(111_100_001);
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.PriceDeviationTooLarge.selector, int256(111_100_001), int256(101_000_000))
        );
        guard.sync();
    }

    function test_sync_stepMinus10PercentInclusive() public {
        _activateDirect();
        skip(1 hours);
        _post(90_900_000);
        guard.sync();
        assertEq(guard.latestAnswer(), 90_900_000);
    }

    function test_sync_stepJustUnderMinus10PercentReverts() public {
        _activateDirect();
        skip(1 hours);
        _post(90_899_999);
        vm.expectRevert(
            abi.encodeWithSelector(ChainlinkNAVGuard.PriceDeviationTooLarge.selector, int256(90_899_999), int256(101_000_000))
        );
        guard.sync();
    }

    function test_sync_rejectionLeavesAcceptedStateUnchanged() public {
        _activateDirect();
        uint256 acceptedAtBefore = guard.acceptedAt();
        skip(1 hours);
        _post(150_000_000);
        vm.expectRevert();
        guard.sync();
        (uint80 id, int256 answer, uint256 updatedAt) = _fwdRoundViaGuard();
        assertEq(id, 1);
        assertEq(answer, 101_000_000);
        assertEq(updatedAt, T0);
        assertEq(guard.acceptedAt(), acceptedAtBefore);
    }

    function _fwdRoundViaGuard() internal view returns (uint80 id, int256 answer, uint256 updatedAt) {
        (id, answer,, updatedAt,) = guard.latestRoundData();
    }

    function test_sync_boundIsAgainstAcceptedNotPreviousRaw() public {
        _activateDirect();
        skip(1 hours);
        _post(150_000_000);
        vm.expectRevert();
        guard.sync();
        skip(1 hours);
        _post(110_000_000);
        guard.sync();
        assertEq(guard.latestAnswer(), 110_000_000);

        skip(1 hours);
        _post(121_000_000);
        guard.sync();
        assertEq(guard.latestAnswer(), 121_000_000);
        skip(1 hours);
        _post(133_100_001);
        vm.expectRevert();
        guard.sync();
    }

    function test_sync_rawCannotJumpPastCapAfterLongGap() public {
        _activateDirect();
        for (uint256 i; i < 5; i++) {
            skip(1 hours);
            _post(int256(101_000_000) + int256(i + 1) * 10_000_000);
        }
        vm.expectRevert();
        guard.sync();
        assertEq(guard.latestAnswer(), 101_000_000);
    }

    function testFuzz_sync_acceptedAnswerAlwaysInBandAndRange(int256 candidate) public {
        _activateDirect();
        skip(1 hours);
        _post(candidate);
        try guard.sync() {
            int256 accepted = guard.latestAnswer();
            assertEq(accepted, candidate);
            assertGe(accepted, 30_000_000);
            assertLe(accepted, 200_000_000);
            int256 diff = accepted > 101_000_000 ? accepted - 101_000_000 : 101_000_000 - accepted;
            assertLe(diff * 10_000, 101_000_000 * 1000);
        } catch {
            assertEq(guard.latestAnswer(), 101_000_000);
        }
    }

    // ── reads ─────────────────────────────────────────────────────────────────

    function test_reads_getRoundDataCurrentOnly() public {
        _activateDirect();
        uint80 current = source.round();
        (uint80 id, int256 answer,, uint256 updatedAt, uint80 answeredIn) = guard.getRoundData(current);
        assertEq(id, current);
        assertEq(answeredIn, current);
        assertEq(answer, 101_000_000);
        assertEq(updatedAt, T0);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.HistoricalRoundsNotStored.selector, current - 1, current));
        guard.getRoundData(current - 1);
    }

    function test_reads_staleRoundStillReadableWithOriginalTimestamp() public {
        _activateDirect();
        skip(30 days);
        (, int256 answer,, uint256 updatedAt,) = guard.latestRoundData();
        assertEq(answer, 101_000_000);
        assertEq(updatedAt, T0);
        assertEq(guard.latestAnswer(), 101_000_000);
    }

    function test_reads_metadata() public view {
        assertEq(guard.version(), 1);
        assertEq(guard.description(), "BOND / USD NAV (SmartData)");
    }

    // ── ripcord ───────────────────────────────────────────────────────────────

    function test_pause_onlyGuardian() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGuardian.selector, stranger));
        guard.pause();
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGuardian.selector, address(timelock)));
        guard.pause();
        assertFalse(guard.paused());
    }

    function test_pause_twiceReverts() public {
        vm.prank(guardian);
        guard.pause();
        vm.prank(guardian);
        vm.expectRevert(ChainlinkNAVGuard.IsPaused.selector);
        guard.pause();
    }

    function test_resume_onlyGovernor() public {
        vm.prank(guardian);
        guard.pause();
        vm.prank(guardian);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGovernor.selector, guardian));
        guard.resume();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(ChainlinkNAVGuard.NotGovernor.selector, stranger));
        guard.resume();
        assertTrue(guard.paused());
    }

    function test_resume_whenNotPausedReverts() public {
        vm.prank(address(timelock));
        vm.expectRevert(ChainlinkNAVGuard.NotPaused.selector);
        guard.resume();
    }

    function test_ripcord_heldRoundServedWhileRawMoves() public {
        _cutover();
        (uint80 idBefore, int256 answerBefore, uint256 updatedBefore) = _fwdRound();
        assertEq(answerBefore, 102_000_000);

        skip(2 hours);
        vm.prank(guardian);
        guard.pause();

        _post(105_000_000);
        assertEq(source.price(), 105_000_000);
        vm.expectRevert(ChainlinkNAVGuard.IsPaused.selector);
        guard.sync();

        (uint80 idAfter, int256 answerAfter, uint256 updatedAfter) = _fwdRound();
        assertEq(idAfter, idBefore);
        assertEq(answerAfter, answerBefore);
        assertEq(updatedAfter, updatedBefore);
    }

    function test_ripcord_resumeThenValidSyncAdvances() public {
        _cutover();
        skip(2 hours);
        vm.prank(guardian);
        guard.pause();
        _post(105_000_000);

        vm.prank(address(timelock));
        guard.resume();
        (, int256 stillHeld,,,) = forwarder.latestRoundData();
        assertEq(stillHeld, 102_000_000);

        guard.sync();
        (uint80 id, int256 answer,, uint256 updatedAt,) = forwarder.latestRoundData();
        assertEq(answer, 105_000_000);
        assertEq(id, source.round());
        assertEq(updatedAt, vm.getBlockTimestamp());
    }

    function test_ripcord_resumeThenOutOfBandRoundStillRefused() public {
        _cutover();
        skip(2 hours);
        vm.prank(guardian);
        guard.pause();
        _post(150_000_000);
        vm.prank(address(timelock));
        guard.resume();
        vm.expectRevert();
        guard.sync();
        assertEq(forwarder.latestAnswer(), 102_000_000);
    }

    function test_ripcord_readsSurviveStalePausedState() public {
        _cutover();
        vm.prank(guardian);
        guard.pause();
        skip(10 days);
        (, int256 answer,, uint256 updatedAt,) = forwarder.latestRoundData();
        assertEq(answer, 102_000_000);
        assertEq(updatedAt, vm.getBlockTimestamp() - 10 days);
        assertEq(forwarder.latestAnswer(), 102_000_000);
    }

    function _logForwarder(string memory label) internal view {
        (uint80 id, int256 answer,, uint256 updatedAt,) = forwarder.latestRoundData();
        console.log(label);
        console.log("  forwarder.latestRoundData roundId=%s answer=%s updatedAt=%s", id, uint256(answer), updatedAt);
        console.log("  forwarder.latestAnswer    answer=%s", uint256(forwarder.latestAnswer()));
        console.log("  raw source                roundId=%s answer=%s", source.round(), uint256(source.price()));
    }

    function test_ac3_narrative_pauseHoldsAcceptedRoundThroughForwarder() public {
        _cutover();
        _logForwarder("1. after timelocked cutover (pointer = guard)");
        skip(2 hours);
        vm.prank(guardian);
        guard.pause();
        _post(105_000_000);
        vm.expectRevert(ChainlinkNAVGuard.IsPaused.selector);
        guard.sync();
        _logForwarder("2. paused, new raw round 105000000 posted: accepted round held");
        vm.prank(address(timelock));
        guard.resume();
        guard.sync();
        _logForwarder("3. resumed by timelock, valid sync: accepted round advanced");
        assertEq(forwarder.latestAnswer(), 105_000_000);
    }

    // ── composed cutover through the timelock ─────────────────────────────────

    function test_cutover_earlyExecutionRefused() public {
        bytes32 salt = _scheduleBatch();
        skip(DELAY - 1);
        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        vm.prank(proposer);
        vm.expectRevert();
        timelock.executeBatch(t, v, d, bytes32(0), salt);
        assertEq(forwarder.upstreamOracle(), address(incumbent));
        assertFalse(guard.activated());
    }

    function test_cutover_directRepointRefused() public {
        _scheduleBatch();
        vm.prank(proposer);
        vm.expectRevert();
        forwarder.setUpstreamOracle(address(guard));
        assertEq(forwarder.upstreamOracle(), address(incumbent));
    }

    function test_cutover_succeedsAfterDelayAndServesGuardedRound() public {
        bytes32 salt = _scheduleBatch();
        skip(DELAY);
        source.post(102_000_000, vm.getBlockTimestamp());
        vm.expectEmit(true, true, false, false, address(forwarder));
        emit NAVFeedForwarder.UpstreamOracleUpdated(address(incumbent), address(guard));
        _executeBatch(salt);

        assertEq(forwarder.upstreamOracle(), address(guard));
        assertTrue(guard.activated());
        (uint80 id, int256 answer, uint256 updatedAt) = _fwdRound();
        assertEq(id, source.round());
        assertEq(answer, 102_000_000);
        assertEq(updatedAt, vm.getBlockTimestamp());
        assertEq(forwarder.decimals(), 8);
    }

    function test_cutover_staleIncumbentVsFreshCandidateAtExecutionRefused() public {
        bytes32 salt = _scheduleBatch();
        skip(DELAY);
        source.post(125_000_000, vm.getBlockTimestamp());
        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        vm.prank(proposer);
        vm.expectRevert();
        timelock.executeBatch(t, v, d, bytes32(0), salt);
        assertEq(forwarder.upstreamOracle(), address(incumbent));
        assertFalse(guard.activated());
    }

    function test_cutover_staleCandidateAtExecutionRefused() public {
        bytes32 salt = _scheduleBatch();
        skip(DELAY);
        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        vm.prank(proposer);
        vm.expectRevert();
        timelock.executeBatch(t, v, d, bytes32(0), salt);
        assertEq(forwarder.upstreamOracle(), address(incumbent));
    }

    function test_cutover_incumbentMovedBeforeExecutionRefused() public {
        bytes32 salt = _scheduleBatch();
        KaleidoscopeNAVFeed other = new KaleidoscopeNAVFeed(feedOwner, "other", emergencyUpdater, address(timelock));
        vm.prank(feedOwner);
        other.updateAnswer(100_000_000);

        address[] memory t1 = new address[](1);
        uint256[] memory v1 = new uint256[](1);
        bytes[] memory d1 = new bytes[](1);
        t1[0] = address(forwarder);
        d1[0] = abi.encodeCall(NAVFeedForwarder.setUpstreamOracle, (address(other)));
        bytes32 repoint = keccak256("repoint");
        vm.prank(proposer);
        timelock.scheduleBatch(t1, v1, d1, bytes32(0), repoint, DELAY);

        skip(DELAY);
        source.post(102_000_000, vm.getBlockTimestamp());
        vm.prank(proposer);
        timelock.executeBatch(t1, v1, d1, bytes32(0), repoint);

        (address[] memory t, uint256[] memory v, bytes[] memory d) = _batch();
        vm.prank(proposer);
        vm.expectRevert();
        timelock.executeBatch(t, v, d, bytes32(0), salt);
        assertEq(forwarder.upstreamOracle(), address(other));
        assertFalse(guard.activated());
    }
}
