// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {ScriptRevertAsserts} from "./ScriptRevertAsserts.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";

import {KmsStack} from "../../script-evm/KmsStack.s.sol";
import {DeployGuards} from "../script/lib/DeployGuards.sol";
import {DeployDevNet} from "../script/DeployDevNet.s.sol";
import {GyldAtomicSwap} from "../GyldAtomicSwap.sol";
import {IssuanceManager} from "../IssuanceManager.sol";
import {KaleidoscopeNAVFeed} from "../KaleidoscopeNAVFeed.sol";
import {SanctionsOracleMirror} from "../SanctionsOracleMirror.sol";
import {TokenFactory} from "../TokenFactory.sol";
import {MockUSDC} from "./MockUSDC.sol";

contract KmsStackHarness is KmsStack {
    function phase2Batch(address factory)
        external
        view
        returns (address[] memory targets, uint256[] memory values, bytes[] memory payloads)
    {
        return _phase2(TokenFactory(factory), _roles());
    }

    function _nowSecs() internal view override returns (uint256) {
        return block.timestamp;
    }

    function predictedSwap() external view returns (address proxy) {
        (, proxy) = _predictSwap(_roles());
    }
}

/// First-NAV preflight of the generic KMS recipe (Katana)'s run C (GLD-637), driven through the real
/// `KmsStack.runC` with in-process feeds, a real timelock batch and the KMS role split.
///
/// Deliberately NOT a `Test` suite: it mutates the same process-global env vars as
/// {DeployScriptsTest} (`vm.setEnv`), and forge runs suites in parallel, so a second suite
/// would race it. {DeployScriptsTest} drives {runAll} from its single entry point.
contract KmsNavSeedScenarios is ScriptRevertAsserts {
    address constant CASH_TOKEN = 0x3df20DEB5AE3312541b184B0Df4222A1EbB9de6D;
    uint256 constant CHAIN_ID = 737373;

    address constant GOVERNANCE = address(0xA0001);
    address constant OPS = address(0xA0002);
    address constant NAV_OWNER = address(0xA0003);
    address constant SUBSCRIBER = address(0xA0004);
    address constant REDEEMER = address(0xA0005);
    address constant WHITELIST_ADMIN = address(0xA0006);
    address constant ISSUANCE_PAUSER = address(0xA0007);
    address constant QUOTE_SIGNER = address(0xA0008);
    address constant TREASURER = address(0xA0009);
    address constant ALLOWLIST_ADMIN = address(0xA000A);
    address constant WITHDRAWAL = address(0xA000B);
    address constant SANCTIONS_OWNER = address(0xA000C);
    address constant USER_WITHDRAWAL = address(0xA000D);
    address constant SDN_SUBJECT = address(0x5D4);

    VmSafe.AccountAccess[] internal _lastLog;

    bytes32 constant PHASE2_SALT = keccak256("GLD-807.phase2");

    uint256 constant CAT = 0;
    uint256 constant C = 1;
    uint256 constant KO = 2;

    string constant ISIN_CAT = "US14913UBF66";
    string constant ISIN_C = "US172967LD18";
    string constant ISIN_KO = "US191216DP21";

    KmsStackHarness stack;
    TokenFactory factory;
    IssuanceManager issuanceManager;
    TimelockController timelock;

    function runAll() external {
        _buildStackScheduledAndReady();
        uint256 base = vm.snapshotState();

        _scenario(base, this.accept_everySeriesIsSeededFromItsOwnMarketNav);
        _scenario(base, this.accept_overridesAtExactlyTwoPercentEitherSide);
        _scenario(base, this.accept_rerunNeverRepricesAPricedFeed);
        _scenario(base, this.accept_resumeSeedsOnlyTheUnpricedFeeds);
        _scenario(base, this.reject_parSeedOnTheLastSeriesPlansNoWrite);
        _scenario(base, this.reject_oneEightDpUnitOutsideTheBandEitherSide);
        _scenario(base, this.reject_firstSeriesOutsideTheBand);
        _scenario(base, this.reject_theRetiredSharedAnswer);
        _scenario(base, this.reject_missingMarketReference);
        _scenario(base, this.reject_malformedMarketReference);
        _scenario(base, this.reject_staleReference);
        _scenario(base, this.reject_referenceFromTheFuture);
        _scenario(base, this.reject_referenceForAnotherSeries);
        _scenario(base, this.reject_seedOutsideTheFeedRange);
        _scenario(base, this.accept_staleBoundaryIsInclusive);
    }

    function _scenario(uint256 base, function() external s) internal {
        vm.revertToState(base);
        s();
    }

    // ── Accept ────────────────────────────────────────────────────────────────

    function accept_everySeriesIsSeededFromItsOwnMarketNav() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        stack.runC();
        _assertFirstRound(CAT, 97_500_000);
        _assertFirstRound(C, 101_250_000);
        _assertFirstRound(KO, 90_000_000);
        GyldAtomicSwap swap = GyldAtomicSwap(_swap());
        for (uint256 i; i < 3; ++i) {
            assertTrue(swap.registeredSeries(address(_token(i))), "series not registered after its first NAV");
        }
    }

    function accept_overridesAtExactlyTwoPercentEitherSide() external {
        _setInputs(90_000_000, 90_000_000, 90_000_000);
        vm.setEnv("NAV_SEED_8DP_CAT", "91800000");
        vm.setEnv("NAV_SEED_8DP_C", "88200000");
        stack.runC();
        _assertFirstRound(CAT, 91_800_000);
        _assertFirstRound(C, 88_200_000);
        _assertFirstRound(KO, 90_000_000);
    }

    function accept_rerunNeverRepricesAPricedFeed() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        stack.runC();
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_SEED_8DP_KO", "100000000");
        vm.setEnv("NAV_MARKET_AS_OF_KO", "1");
        VmSafe.AccountAccess[] memory log = _recordRunC();
        assertEq(_callsTo(log, address(_feed(KO)), KaleidoscopeNAVFeed.updateAnswer.selector), 0, "re-priced KO");
        _assertFirstRound(KO, 90_000_000);
    }

    function accept_resumeSeedsOnlyTheUnpricedFeeds() external {
        _executePhase2();
        KaleidoscopeNAVFeed cat = _feed(CAT);
        vm.prank(NAV_OWNER);
        cat.updateAnswer(100_000_000);
        _setInputs(0, 101_250_000, 90_000_000);
        vm.setEnv("NAV_MARKET_ISIN_CAT", "");
        vm.setEnv("NAV_MARKET_8DP_CAT", "");
        vm.setEnv("NAV_MARKET_AS_OF_CAT", "");
        stack.runC();
        _assertFirstRound(CAT, 100_000_000);
        _assertFirstRound(C, 101_250_000);
        _assertFirstRound(KO, 90_000_000);
    }

    function accept_staleBoundaryIsInclusive() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_MARKET_AS_OF_KO", vm.toString(block.timestamp - DeployGuards.FIRST_NAV_MAX_REFERENCE_AGE_SECS));
        stack.runC();
        _assertFirstRound(KO, 90_000_000);
    }

    // ── Reject ────────────────────────────────────────────────────────────────

    /// The KO shape: market well below par, every series otherwise valid, the LAST one seeded
    /// at par. The run must refuse naming the series, the seed and the market, and the
    /// state-diff record proves not even a REVERTED batch execution or feed write was
    /// attempted, so a guard moved after the first write would fail here.
    function reject_parSeedOnTheLastSeriesPlansNoWrite() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_SEED_8DP_KO", "100000000");
        bytes memory err = _refusedRunC();
        assertEq(
            err,
            abi.encodeWithSelector(DeployGuards.FirstNavOutsideBand.selector, "KO", ISIN_KO, 100_000_000, 90_000_000)
        );
        (string memory tag, string memory isin, uint256 seed8, uint256 market8) = this.decodeBand(err);
        emit log_named_string("refused series", tag);
        emit log_named_string("refused isin", isin);
        emit log_named_uint("refused seed (8dp)", seed8);
        emit log_named_uint("refused market (8dp)", market8);
        emit log_named_uint("NAV writes attempted", _callsWith(_lastLog, KaleidoscopeNAVFeed.updateAnswer.selector));
        assertFalse(timelock.isOperationDone(_phase2Id()), "the batch executed before the guard");
        assertEq(factory.tokenByIsin(ISIN_CAT), address(0), "a series was deployed before the guard");
    }

    function reject_oneEightDpUnitOutsideTheBandEitherSide() external {
        _setInputs(90_000_000, 90_000_000, 90_000_000);
        vm.setEnv("NAV_SEED_8DP_KO", "88199999");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavOutsideBand.selector, "KO", ISIN_KO, 88_199_999, 90_000_000)
        );
        vm.setEnv("NAV_SEED_8DP_KO", "91800001");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavOutsideBand.selector, "KO", ISIN_KO, 91_800_001, 90_000_000)
        );
    }

    function reject_firstSeriesOutsideTheBand() external {
        _setInputs(90_000_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_SEED_8DP_CAT", "100000000");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavOutsideBand.selector, "CAT", ISIN_CAT, 100_000_000, 90_000_000)
        );
    }

    function reject_theRetiredSharedAnswer() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_ANSWER_8DP", "100000000");
        assertEq(_refusedRunC(), abi.encodeWithSelector(KmsStack.SharedNavAnswerRetired.selector));
    }

    function reject_missingMarketReference() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_MARKET_8DP_C", "");
        assertEq(
            _refusedRunC(), abi.encodeWithSelector(DeployGuards.FirstNavInputMissing.selector, "C", "NAV_MARKET_8DP_C")
        );
        vm.setEnv("NAV_MARKET_8DP_C", "101250000");
        vm.setEnv("NAV_MARKET_ISIN_KO", "");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavInputMissing.selector, "KO", "NAV_MARKET_ISIN_KO")
        );
    }

    function reject_malformedMarketReference() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_MARKET_8DP_KO", "0.90");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavInputInvalid.selector, "KO", "NAV_MARKET_8DP_KO", "0.90")
        );
        vm.setEnv("NAV_MARKET_8DP_KO", "0");
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavInputInvalid.selector, "KO", "NAV_MARKET_8DP_KO", "0")
        );
    }

    function reject_staleReference() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        uint256 asOf = block.timestamp - DeployGuards.FIRST_NAV_MAX_REFERENCE_AGE_SECS - 1;
        vm.setEnv("NAV_MARKET_AS_OF_KO", vm.toString(asOf));
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavReferenceStale.selector, "KO", asOf, block.timestamp)
        );
    }

    function reject_referenceFromTheFuture() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        uint256 asOf = block.timestamp + 1;
        vm.setEnv("NAV_MARKET_AS_OF_C", vm.toString(asOf));
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavReferenceFromTheFuture.selector, "C", asOf, block.timestamp)
        );
    }

    function reject_referenceForAnotherSeries() external {
        _setInputs(97_500_000, 101_250_000, 90_000_000);
        vm.setEnv("NAV_MARKET_ISIN_KO", ISIN_C);
        assertEq(
            _refusedRunC(),
            abi.encodeWithSelector(DeployGuards.FirstNavReferenceIdentity.selector, "KO", ISIN_KO, ISIN_C)
        );
    }

    /// Market and seed agree, so the band passes; the feed's own $0.10-$2.00 range still binds
    /// and is checked before any NAV write.
    function reject_seedOutsideTheFeedRange() external {
        _setInputs(97_500_000, 101_250_000, 250_000_000);
        bytes memory err = _refusedRunC(true);
        assertEq(
            err,
            abi.encodeWithSelector(
                DeployGuards.FirstNavOutsideFeedRange.selector, "KO", 250_000_000, uint256(3e7), uint256(2e8)
            )
        );
    }

    // ── Fixture ───────────────────────────────────────────────────────────────

    function _buildStackScheduledAndReady() internal {
        vm.chainId(CHAIN_ID);
        vm.warp(1_750_000_000);
        stack = new KmsStackHarness();

        address deployer = DEFAULT_SENDER;
        _setAddr("KMS_DEPLOYER", deployer);
        _setAddr("KMS_GOVERNANCE", GOVERNANCE);
        _setAddr("KMS_OPS", OPS);
        _setAddr("KMS_NAV_FEED_OWNER", NAV_OWNER);
        _setAddr("KMS_SUBSCRIBER", SUBSCRIBER);
        _setAddr("KMS_REDEEMER", REDEEMER);
        _setAddr("KMS_WHITELIST_ADMIN", WHITELIST_ADMIN);
        _setAddr("KMS_ISSUANCE_PAUSER", ISSUANCE_PAUSER);
        _setAddr("KMS_QUOTE_SIGNER", QUOTE_SIGNER);
        _setAddr("KMS_TREASURER", TREASURER);
        _setAddr("KMS_ALLOWLIST_ADMIN", ALLOWLIST_ADMIN);
        _setAddr("KMS_WITHDRAWAL_WALLET", WITHDRAWAL);
        _setAddr("KMS_SANCTIONS_OWNER", SANCTIONS_OWNER);
        _setAddr("KMS_USER_WITHDRAWAL", USER_WITHDRAWAL);
        vm.setEnv("DEPLOY_SALT_TAG", "gld637");
        vm.setEnv("CHAIN_ID", vm.toString(CHAIN_ID));
        _setAddr("CASH_TOKEN", CASH_TOKEN);
        vm.setEnv("CASH_DECIMALS", "6");
        vm.setEnv("NAV_ANSWER_8DP", "");

        SanctionsOracleMirror mirror = new SanctionsOracleMirror(GOVERNANCE, SANCTIONS_OWNER, address(0));
        address[] memory sdn = new address[](1);
        sdn[0] = SDN_SUBJECT;
        vm.prank(SANCTIONS_OWNER);
        mirror.addToSanctionsList(sdn);

        _setAddr("GOVERNANCE_MULTISIG", GOVERNANCE);
        _setAddr("OPS_MULTISIG", OPS);
        _setAddr("SUBSCRIBER_ADDRESS", SUBSCRIBER);
        _setAddr("REDEEMER_ADDRESS", REDEEMER);
        _setAddr("WHITELIST_ADMIN", WHITELIST_ADMIN);
        _setAddr("ISSUANCE_PAUSER", ISSUANCE_PAUSER);
        _setAddr("NAV_FEED_OWNER", NAV_OWNER);
        _setAddr("SANCTIONS_LIST", address(mirror));
        _setAddr("SANCTIONS_PROBE_FLAGGED", SDN_SUBJECT);
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "300");
        DeployDevNet devNet = new DeployDevNet();
        devNet.run();
        factory = devNet.factory();
        issuanceManager = devNet.issuanceMgr();
        timelock = devNet.timelock();
        _setAddr("EVM_FACTORY_ADDRESS", address(factory));
        _setAddr("EVM_ISSUANCE_MANAGER", address(issuanceManager));

        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) =
            stack.phase2Batch(address(factory));
        uint256 delay = timelock.getMinDelay();
        vm.prank(GOVERNANCE);
        timelock.scheduleBatch(targets, values, payloads, bytes32(0), PHASE2_SALT, delay);
        vm.warp(block.timestamp + 300);
        vm.etch(CASH_TOKEN, address(new MockUSDC()).code);
    }

    function _setInputs(uint256 catMarket, uint256 cMarket, uint256 koMarket) internal {
        vm.setEnv("NAV_ANSWER_8DP", "");
        string[3] memory tags = ["CAT", "C", "KO"];
        string[3] memory isins = [ISIN_CAT, ISIN_C, ISIN_KO];
        uint256[3] memory markets = [catMarket, cMarket, koMarket];
        for (uint256 i; i < 3; ++i) {
            vm.setEnv(string.concat("NAV_MARKET_ISIN_", tags[i]), isins[i]);
            vm.setEnv(string.concat("NAV_MARKET_8DP_", tags[i]), vm.toString(markets[i]));
            vm.setEnv(string.concat("NAV_MARKET_AS_OF_", tags[i]), vm.toString(block.timestamp - 60));
            vm.setEnv(string.concat("NAV_SEED_8DP_", tags[i]), "");
        }
    }

    function _executePhase2() internal {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) =
            stack.phase2Batch(address(factory));
        timelock.executeBatch(targets, values, payloads, bytes32(0), PHASE2_SALT);
    }

    function _phase2Id() internal view returns (bytes32) {
        (address[] memory targets, uint256[] memory values, bytes[] memory payloads) =
            stack.phase2Batch(address(factory));
        return timelock.hashOperationBatch(targets, values, payloads, bytes32(0), PHASE2_SALT);
    }

    function _recordRunC() internal returns (VmSafe.AccountAccess[] memory log) {
        vm.startStateDiffRecording();
        stack.runC();
        log = vm.stopAndReturnStateDiff();
    }

    /// Runs C expecting a refusal and returns the raw revert data. Everything the run touched,
    /// reverted calls included, is checked: no NAV write, and no timelock batch unless the feed
    /// range (readable only once the feeds exist) is what refused it.
    function _refusedRunC() internal returns (bytes memory err) {
        return _refusedRunC(false);
    }

    function _refusedRunC(bool batchMayRun) internal returns (bytes memory err) {
        vm.startStateDiffRecording();
        bool ok;
        (ok, err) = address(stack).call(abi.encodeCall(KmsStack.runC, ()));
        VmSafe.AccountAccess[] memory log = vm.stopAndReturnStateDiff();
        _lastLog = log;
        assertFalse(ok, "runC accepted the input");
        if (!batchMayRun) {
            assertEq(_callsTo(log, address(timelock), TimelockController.executeBatch.selector), 0, "batch executed");
        }
        assertEq(_callsWith(log, KaleidoscopeNAVFeed.updateAnswer.selector), 0, "a NAV write was attempted");
    }

    function _callsTo(VmSafe.AccountAccess[] memory log, address to, bytes4 selector)
        internal
        pure
        returns (uint256 n)
    {
        for (uint256 i; i < log.length; ++i) {
            if (log[i].account == to && _isCallWith(log[i], selector)) ++n;
        }
    }

    function _callsWith(VmSafe.AccountAccess[] memory log, bytes4 selector) internal pure returns (uint256 n) {
        for (uint256 i; i < log.length; ++i) {
            if (_isCallWith(log[i], selector)) ++n;
        }
    }

    function _isCallWith(VmSafe.AccountAccess memory a, bytes4 selector) private pure returns (bool) {
        return a.kind == VmSafe.AccountAccessKind.Call && a.data.length >= 4 && bytes4(a.data) == selector;
    }

    function _token(uint256 i) internal view returns (address) {
        string[3] memory isins = [ISIN_CAT, ISIN_C, ISIN_KO];
        return factory.tokenByIsin(isins[i]);
    }

    function _feed(uint256 i) internal view returns (KaleidoscopeNAVFeed) {
        return KaleidoscopeNAVFeed(factory.navFeedOf(_token(i)));
    }

    function _swap() internal view returns (address) {
        return stack.predictedSwap();
    }

    function decodeBand(bytes calldata err)
        external
        pure
        returns (string memory tag, string memory isin, uint256 seed8, uint256 market8)
    {
        return abi.decode(err[4:], (string, string, uint256, uint256));
    }

    function _assertFirstRound(uint256 i, int256 expected) internal {
        (uint80 roundId, int256 answer,, uint256 updatedAt,) = _feed(i).latestRoundData();
        emit log_named_int(string.concat("series ", vm.toString(i), " round 1 answer (8dp)"), answer);
        assertEq(answer, expected, "wrong first answer");
        assertEq(uint256(roundId), 1, "first answer must be round 1");
        assertTrue(updatedAt != 0, "unpriced");
    }

    function _setAddr(string memory key, address value) internal {
        vm.setEnv(key, vm.toString(value));
    }
}
