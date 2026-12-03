// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {ScriptRevertAsserts} from "./ScriptRevertAsserts.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {DeployGuards} from "../script/lib/DeployGuards.sol";
import {ISanctionsList} from "../interfaces/ISanctionsList.sol";
import {DeployDevNet} from "../script/DeployDevNet.s.sol";
import {DeployTimelock} from "../script/DeployTimelock.s.sol";
import {DeployAtomicSettlement} from "../script/DeployAtomicSettlement.s.sol";
import {DeployNAVFeed} from "../script/DeployNAVFeed.s.sol";
import {DeployMockSanctionsList} from "../script/DeployMockSanctionsList.s.sol";
import {DeployMockUSDC} from "../script/DeployMockUSDC.s.sol";
import {DeployMockStablecoin} from "../script/DeployMockStablecoin.s.sol";

import {GyldBondToken} from "../GyldBondToken.sol";
import {IssuanceManager} from "../IssuanceManager.sol";
import {TokenFactory} from "../TokenFactory.sol";
import {MockSanctionsList} from "./MockSanctionsList.sol";
import {SanctionsOracleMirror} from "../SanctionsOracleMirror.sol";
// Audit FIND-006. Imported rather than re-declared: a second copy of a griefer would have
// to relearn the `RETURN_RESERVE` lesson recorded on the original, and a griefer that
// quietly stops griefing makes its test vacuous instead of failing it.
import {GasGriefingOracle} from "./SanctionsOracleMirror.t.sol";
import {MockUSDC} from "./MockUSDC.sol";
import {GyldTestUSD} from "./GyldTestUSD.sol";
import {BscKmsNavSeedScenarios} from "./BscKmsNavSeed.t.sol";

/// @dev External wrapper around the library.
///
/// {DeployGuards.isDevChain} reads `block.chainid`, and CHAINID is a pure opcode that
/// solc's optimizer common-subexpression-eliminates across a whole function body. Calling
/// the inlined internal function repeatedly after `vm.chainId(...)` would therefore keep
/// returning the FIRST chain's answer. Going through an external call forces a fresh read.
contract GuardsHarness {
    function isDevChain() external view returns (bool) {
        return DeployGuards.isDevChain();
    }

    function saltFor(string memory name) external view returns (bytes32) {
        return DeployGuards.saltFor(name);
    }

    function saltFor(string memory name, string memory tag) external view returns (bytes32) {
        return DeployGuards.saltFor(name, tag);
    }

    function requireProdMinDelay(uint256 delay) external view {
        DeployGuards.requireProdMinDelay(delay);
    }

    /// The guard is `internal view` on a library, so a test can only reach it through a
    /// wrapper — and it has to be an EXTERNAL one for the same CHAINID reason as above:
    /// {DeployGuards.requireSanctionsOracleAnswers} short-circuits on `isDevChain()`.
    function requireSanctionsOracleAnswers(
        address oracle,
        address knownFlagged,
        address knownClean,
        string memory label
    ) external view {
        DeployGuards.requireSanctionsOracleAnswers(oracle, knownFlagged, knownClean, label);
    }

    /// The ISIN guards (audit FIND-012) are not chain-gated, so these wrappers exist for
    /// the OTHER reason a wrapper is needed: an `internal` library function is unreachable
    /// from a test contract, and routing through an EXTERNAL one is what lets
    /// {DeployGuardsTest._expectIsinRevert} staticcall it and read the revert REASON rather
    /// than merely assert that something reverted.
    function requireValidIsin(string memory isin) external pure {
        DeployGuards.requireValidIsin(isin);
    }

    function requireIsinVacant(address factory, string memory isin) external view {
        DeployGuards.requireIsinVacant(factory, isin);
    }

    function requireFirstNavNearMarket(string memory tag, string memory isin, uint256 seed8, uint256 market8)
        external
        pure
    {
        DeployGuards.requireFirstNavNearMarket(tag, isin, seed8, market8);
    }

    function requireFreshFirstNavReference(string memory tag, uint256 asOf, uint256 nowSecs) external pure {
        DeployGuards.requireFreshFirstNavReference(tag, asOf, nowSecs);
    }

    function parseFirstNavInput(string memory tag, string memory key, string memory raw, uint256 maxDigits)
        external
        pure
        returns (uint256)
    {
        return DeployGuards.parseFirstNavInput(tag, key, raw, maxDigits);
    }
}

/// @title DeployGuardsTest
/// @notice Pure guard-library semantics. Touches no environment variables, so unlike
///         {DeployScriptsTest} it is safe to split into as many test functions as useful.
contract DeployGuardsTest is ScriptRevertAsserts {
    GuardsHarness harness;

    uint256 constant PROD_L2 = 8453; // a production L2 that a `!= 1` denylist lets through
    uint256 constant ANVIL = 31337;

    /// Stand-ins for the two run-time inputs the deploy script takes from the operator:
    /// an address on the CURRENT SDN feed, and one that must not be flagged.
    address constant KNOWN_FLAGGED = address(0x5D4);
    address constant KNOWN_CLEAN = address(0xC1EA);

    /// A real, independently-issued ISIN (Apple Inc). Used as the well-formed input the
    /// {requireIsinVacant} cases vary the FACTORY around, and as the base the malformed
    /// {requireValidIsin} fixtures are derived from one character at a time.
    string constant APPLE = "US0378331005";

    function setUp() public {
        harness = new GuardsHarness();
    }

    /// Catches the root cause of the whole ticket.
    ///
    /// Every "mainnet protection" guard in the scripts was `require(block.chainid != 1)`.
    /// The incident chain was a production L2 (chain 8453), not chain 1, so it walked straight through,
    /// as does every other L2 and every chain that does not exist yet. The replacement is
    /// an ALLOWLIST: an unrecognised chain is production and gets the strict path.
    function test_isDevChain_isAnAllowlist_notADenylist() public {
        assertTrue(_isDev(31337), "Anvil must be a dev chain");
        assertTrue(_isDev(11155111), "Sepolia must be a dev chain");

        // The old `chainid != 1` denylist classified every one of these as "not mainnet".
        uint256[7] memory production =
            [uint256(1), 8453, 42161, 10, 137, 84532, 999_999_999];
        for (uint256 i = 0; i < production.length; i++) {
            assertFalse(
                _isDev(production[i]),
                string.concat("chainId ", vm.toString(production[i]), " must be treated as production")
            );
        }
    }

    /// Catches (GLD-807): BSC testnet (97) slipping back onto the dev allowlist, where every
    /// production guard is a no-op. It runs the production path, as do BSC mainnet (56),
    /// opBNB (204) and the opBNB testnet (5611).
    function test_isDevChain_bscFamilyIsProduction() public {
        assertFalse(_isDev(97), "BSC testnet (97) must take the production path (GLD-807)");
        assertFalse(_isDev(56), "BSC mainnet (56) must be treated as production");
        assertFalse(_isDev(204), "opBNB mainnet (204) must be treated as production");
        assertFalse(_isDev(5611), "opBNB testnet (5611) is not on the allowlist");
    }

    /// Catches (GLD-807): the 5-minute testnet floor leaking to another chain, or BSC
    /// testnet accepting a delay below it.
    function test_requireProdMinDelay_isFiveMinutesOnBscTestnetOnly() public {
        vm.chainId(97);
        harness.requireProdMinDelay(300);
        vm.expectRevert(
            bytes("DeployGuards: TIMELOCK_DELAY_SECONDS=299 is below the 300s (5min) minimum on production chainId 97")
        );
        harness.requireProdMinDelay(299);

        vm.chainId(8453);
        vm.expectRevert(
            bytes(
                "DeployGuards: TIMELOCK_DELAY_SECONDS=300 is below the 172800s (48h) minimum on production chainId 8453"
            )
        );
        harness.requireProdMinDelay(300);
        harness.requireProdMinDelay(48 hours);
    }

    /// Catches (GLD-807): DEPLOY_SALT_TAG moving the addresses of existing stacks (an empty
    /// tag must reproduce the pre-tag salt) or failing to move a fresh one.
    function test_saltFor_tagIsOptional_andScopesAFreshStack() public {
        vm.chainId(97);
        string memory name = "DeployDevNet:GyldBondToken.impl";
        assertEq(
            harness.saltFor(name, ""),
            keccak256(abi.encodePacked("gyld.v1", name, uint256(97))),
            "empty tag moved a salt"
        );
        assertTrue(harness.saltFor(name, "kms1") != harness.saltFor(name, ""), "tag did not change the salt");
    }

    /// Catches: the same bootstrap contract landing on the SAME address on two chains.
    /// Plain CREATE addresses are `keccak(deployer, nonce)` — no chain component at all,
    /// which is why `0x7c1798…70ad` is a live GyldBondToken on a production L2 and a
    /// MockSanctionsList on Sepolia. The salt now carries `block.chainid`.
    function test_saltFor_isChainScoped() public {
        string[6] memory names = [
            "DeployDevNet:TimelockController",
            "DeployDevNet:IssuanceManager.impl",
            "DeployDevNet:IssuanceManager.proxy",
            "DeployDevNet:GyldBondToken.impl",
            "DeployDevNet:MockSanctionsList",
            // The last bootstrap contract to move off plain CREATE (GYL-1135): its
            // constructor was `Ownable(msg.sender)`, so CREATE2 would have made the
            // canonical proxy its owner until `owner_` became an explicit parameter.
            "DeployDevNet:TokenFactory"
        ];
        for (uint256 i = 0; i < names.length; i++) {
            vm.chainId(8453);
            bytes32 onProdL2 = harness.saltFor(names[i]);
            vm.chainId(11155111);
            bytes32 onSepolia = harness.saltFor(names[i]);
            vm.chainId(31337);
            bytes32 onAnvil = harness.saltFor(names[i]);

            assertTrue(onProdL2 != onSepolia, string.concat("ProdL2/Sepolia salt collision: ", names[i]));
            assertTrue(onProdL2 != onAnvil, string.concat("ProdL2/Anvil salt collision: ", names[i]));
            assertTrue(onSepolia != onAnvil, string.concat("Sepolia/Anvil salt collision: ", names[i]));
        }
    }

    /// Two DIFFERENT contracts must never share a salt, or the second deploy on a chain
    /// would silently target the first one's address.
    function test_saltFor_isUniquePerContractName() public {
        vm.chainId(8453);
        assertTrue(
            harness.saltFor("DeployDevNet:TimelockController") != harness.saltFor("DeployDevNet:GyldBondToken.impl"),
            "distinct contracts share a salt"
        );
    }

    // ── requireSanctionsOracleAnswers (audit FIND-008) ────────────────────────

    /// The shape a production deploy is supposed to be given: the real mirror, seeded by
    /// the keeper, answering `true` for a live designation and `false` for everyone else.
    function test_requireSanctionsOracleAnswers_acceptsACorrectlySeededOracle() public {
        SanctionsOracleMirror oracle = _seededMirror();
        vm.chainId(PROD_L2);
        harness.requireSanctionsOracleAnswers(address(oracle), KNOWN_FLAGGED, KNOWN_CLEAN, "SANCTIONS_LIST");
    }

    /// THE headline case, and the one {GyldBondToken}'s own admission probe structurally
    /// cannot catch: a freshly deployed {SanctionsOracleMirror} with an empty local list
    /// and no forwarding oracle. It has code, it is not a dev mock, it implements the
    /// interface, and it answers `false` for `address(0)` exactly as a working oracle
    /// does — so every structural guard passes while it screens nobody at all.
    function test_requireSanctionsOracleAnswers_rejectsAnUnseededMirror() public {
        SanctionsOracleMirror oracle = new SanctionsOracleMirror(address(this), address(this), address(0));

        // The probe the token performs cannot tell this apart from a working oracle.
        assertFalse(oracle.isSanctioned(address(0)), "unseeded mirror should answer false for address(0)");

        _expectGuardRevert(address(oracle), "does NOT flag known-sanctioned");
    }

    /// The opposite failure: an oracle wired to `true` passes the "does it flag anyone"
    /// half and would then revert every single transfer.
    function test_requireSanctionsOracleAnswers_rejectsAnAlwaysTrueOracle() public {
        _expectGuardRevert(address(new AlwaysSanctionedOracle()), "flags known-clean");
    }

    /// Fail-loud, not fail-open. A staticcall that reverts must NOT be read as "does not
    /// flag" — that would turn an unreachable oracle into a silently disabled one.
    function test_requireSanctionsOracleAnswers_failsLoudWhenTheOracleReverts() public {
        _expectGuardRevert(address(new RevertingOracle()), "sanctions oracle did not answer");
    }

    /// Same property for a well-behaved-looking call that returns fewer than 32 bytes:
    /// `abi.decode` would read past the buffer, so the length is checked first.
    function test_requireSanctionsOracleAnswers_failsLoudOnShortReturnData() public {
        _expectGuardRevert(address(new ShortAnswerOracle()), "sanctions oracle did not answer");
    }

    /// An address with no code staticcalls "successfully" with zero-length returndata —
    /// the classic silent pass. It must be caught by the same length check.
    function test_requireSanctionsOracleAnswers_failsLoudWhenTheOracleHasNoCode() public {
        _expectGuardRevert(address(0xDEAD), "sanctions oracle did not answer");
    }

    // ── audit FIND-006: right answers are not enough, they must be affordable ────

    /// The case the value checks alone cannot see, and the one FIND-006 is really about:
    /// an oracle that gives the CORRECT answer for both subjects and cannot afford to give
    /// it on the transfer path. The mirror short-circuits `KNOWN_FLAGGED` off its local list
    /// and forwards `KNOWN_CLEAN` to an upstream that burns the whole `FORWARDING_GAS`
    /// allowance before answering `false` — structurally perfect, correct on both counts,
    /// and over budget.
    ///
    /// Before this check the configuration was admitted: the guard read it with the entire
    /// deploy transaction behind it, so the mirror always reached its allowance and the
    /// answer came back. What a real transfer offers is 63/64 of whatever it has left.
    function test_requireSanctionsOracleAnswers_rejectsAnUpstreamThatBurnsTheAllowance() public {
        SanctionsOracleMirror oracle = _seededMirror();
        oracle.setForwardingOracle(address(new GasGriefingOracle()));

        // The answers themselves are right — this is not the value check firing.
        assertTrue(oracle.isSanctioned(KNOWN_FLAGGED), "flagged subject should still flag");
        assertFalse(oracle.isSanctioned(KNOWN_CLEAN), "clean subject should still be clean");

        // And it ANSWERED — the distinction the two revert messages exist to keep. Reading
        // this as "did not answer" would send an operator looking for an unreachable oracle.
        _expectGuardRevert(address(oracle), "but spent");
        _expectGuardRevert(address(oracle), "no margin left on the transfer path");

        // `KNOWN_FLAGGED` never reaches the griefer (local list short-circuits at
        // `SanctionsOracleMirror:79`), so it is the clean subject that names itself here.
        _expectGuardRevert(address(oracle), vm.toString(KNOWN_CLEAN));
    }

    /// The other half of the cap, and the reason it is 40_000 rather than something tighter:
    /// the shape production actually deploys — a seeded mirror forwarding to a live vendor
    /// oracle — must still pass, with margin. If a future change to either contract pushes a
    /// healthy screen near the budget, this fails before the guard starts refusing real
    /// oracles on deploy day.
    function test_requireSanctionsOracleAnswers_admitsAHealthyForwardingMirror() public {
        SanctionsOracleMirror oracle = _seededMirror();
        oracle.setForwardingOracle(address(new MockSanctionsList(address(this))));

        vm.chainId(PROD_L2);
        harness.requireSanctionsOracleAnswers(address(oracle), KNOWN_FLAGGED, KNOWN_CLEAN, "SANCTIONS_LIST");

        // Pin the headroom, not just the pass. A bare call above would keep passing at
        // 19_999 gas, one refactor away from a deploy that cannot screen anyone. `vm.cool`
        // because the guard meets these slots cold on a real deploy and this test does not.
        vm.cool(address(oracle));
        uint256 startGas = gasleft();
        oracle.isSanctioned(KNOWN_CLEAN);
        uint256 gasUsed = startGas - gasleft();
        assertLt(
            gasUsed,
            DeployGuards.SCREENING_GAS_BUDGET / 2,
            "a healthy forwarding screen has lost its margin under SCREENING_GAS_BUDGET"
        );
    }

    /// Dev chains cannot supply a live SDN designation, so the guard is a no-op there —
    /// even for an oracle that would be rejected outright on production.
    function test_requireSanctionsOracleAnswers_isANoOpOnADevChain() public {
        SanctionsOracleMirror unseeded = new SanctionsOracleMirror(address(this), address(this), address(0));

        vm.chainId(ANVIL);
        harness.requireSanctionsOracleAnswers(address(unseeded), KNOWN_FLAGGED, KNOWN_CLEAN, "SANCTIONS_LIST");
        harness.requireSanctionsOracleAnswers(address(0xDEAD), KNOWN_FLAGGED, KNOWN_CLEAN, "SANCTIONS_LIST");

        // ...and the very same oracle is refused once the chain is production.
        _expectGuardRevert(address(unseeded), "does NOT flag known-sanctioned");
    }

    // ── requireValidIsin (audit FIND-012) ─────────────────────────────────────

    /// The guard must agree with the algorithm the check digits were ISSUED under, so it is
    /// pinned against ISINs assigned by real numbering agencies rather than against itself.
    /// AU0000XVGZA3 is the load-bearing one: five letters in the body, each expanding to TWO
    /// digits, which is the half of ISO 6166 an all-numeric fixture would never exercise.
    function test_requireValidIsin_acceptsIndependentlyIssuedIsins() public view {
        harness.requireValidIsin(APPLE);            // Apple Inc, CUSIP 037833100
        harness.requireValidIsin("US5949181045");   // Microsoft Corp, CUSIP 594918104
        harness.requireValidIsin("GB0002634946");   // BAE Systems plc
        harness.requireValidIsin("DE0005557508");   // Deutsche Telekom AG
        harness.requireValidIsin("AU0000XVGZA3");   // ISO 6166 reference vector
    }

    /// The whole point of the guard: a single transposed or mistyped character. The body is
    /// byte-identical to Apple's and only the check digit moves.
    function test_requireValidIsin_rejectsABadCheckDigit() public view {
        _expectBadIsin("US0378331006", "has a bad check digit");
    }

    function test_requireValidIsin_rejectsTheWrongLength() public view {
        _expectBadIsin("US037833100", "ISIN must be 12 characters");
        _expectBadIsin("US03783310055", "ISIN must be 12 characters");
    }

    /// The country prefix is two A-Z letters — lowercase is not merely a formatting nit,
    /// `tokenByIsin` keys on the raw string, so "us..." would claim a DIFFERENT slot from
    /// the "US..." the same bond is registered under everywhere else.
    function test_requireValidIsin_rejectsAMalformedPrefix() public view {
        _expectBadIsin("us0378331005", "ISIN prefix must be two A-Z letters");
        _expectBadIsin("U50378331005", "ISIN prefix must be two A-Z letters");
    }

    /// The check digit is decimal by definition; a letter there would otherwise be compared
    /// against a nonsense numeric value.
    function test_requireValidIsin_rejectsANonNumericCheckDigit() public view {
        _expectBadIsin("US037833100A", "ISIN check digit must be numeric");
    }

    // ── requireIsinVacant (audit FIND-012) ────────────────────────────────────

    /// Deliberately run against the REAL {TokenFactory}: the guard reaches it through a
    /// hand-encoded `tokenByIsin(string)` selector, so this is what proves that signature
    /// still exists and still returns an address. A mock alone would keep passing after a
    /// rename on the factory.
    function test_requireIsinVacant_acceptsAnUnclaimedIsinOnTheRealFactory() public {
        TokenFactory factory = new TokenFactory(
            address(new GyldBondToken()), address(new MockSanctionsList(address(this))), address(this)
        );
        assertEq(factory.tokenByIsin(APPLE), address(0), "fixture factory should be empty");
        harness.requireIsinVacant(address(factory), APPLE);
    }

    /// The case the guard exists for. Reaching `IsinAlreadyDeployed` on chain wastes a
    /// whole 48 h timelock round-trip; this fails while the mistake is still free.
    function test_requireIsinVacant_rejectsAnAlreadyDeployedIsin() public {
        MockIsinRegistry factory = new MockIsinRegistry();
        factory.setToken(APPLE, address(0xB0AD));
        _expectIsinRevert(
            abi.encodeCall(GuardsHarness.requireIsinVacant, (address(factory), APPLE)), "is already deployed at"
        );
    }

    /// Fail-loud, not fail-open — the same property as the sanctions probe. An address with
    /// no code staticcalls "successfully" with zero-length returndata, and an unrelated
    /// contract with no such function reverts outright. Neither may be read as "vacant",
    /// which is how a typo'd factory address would silently disarm the guard entirely.
    function test_requireIsinVacant_failsLoudWhenTheTargetCannotAnswer() public view {
        _expectIsinRevert(
            abi.encodeCall(GuardsHarness.requireIsinVacant, (address(0xDEAD), APPLE)),
            "factory did not answer tokenByIsin"
        );
        // A real contract that simply has no `tokenByIsin` — the harness itself will do.
        _expectIsinRevert(
            abi.encodeCall(GuardsHarness.requireIsinVacant, (address(harness), APPLE)),
            "factory did not answer tokenByIsin"
        );
    }

    // ── requireFirstNavNearMarket (GLD-637) ───────────────────────────────────

    /// Market 90_000_000 (a $0.90 NAV): 2 % is exactly 1_800_000 either side, inclusive.
    function test_requireFirstNavNearMarket_acceptsTheInclusiveTwoPercentBand() public view {
        harness.requireFirstNavNearMarket("KO", "US191216DP21", 90_000_000, 90_000_000);
        harness.requireFirstNavNearMarket("KO", "US191216DP21", 88_200_000, 90_000_000);
        harness.requireFirstNavNearMarket("KO", "US191216DP21", 91_800_000, 90_000_000);
    }

    function test_requireFirstNavNearMarket_refusesOneEightDpUnitOutsideEitherSide() public view {
        _expectOutsideBand(88_199_999, 90_000_000);
        _expectOutsideBand(91_800_001, 90_000_000);
    }

    /// The KO shape: a par seed against a market 10 % below par.
    function test_requireFirstNavNearMarket_refusesAParSeedAgainstAMarketBelowPar() public view {
        _expectOutsideBand(100_000_000, 90_000_000);
    }

    /// Against market 100_000_000, seed 102_040_000 is 2.04 % of market but 1.9992 % of the seed:
    /// only a market denominator refuses it.
    function test_requireFirstNavNearMarket_measuresAgainstMarketNotSeed() public view {
        harness.requireFirstNavNearMarket("C", "US172967LD18", 102_000_000, 100_000_000);
        _expectOutsideBand(102_040_000, 100_000_000);
        _expectOutsideBand(97_959_999, 100_000_000);
    }

    function test_requireFirstNavNearMarket_refusesZeroAndMisScaledValues() public view {
        _expectOutsideBand(0, 90_000_000);
        _expectOutsideBand(90_000_000, 0);
        _expectOutsideBand(DeployGuards.NAV_8DP_INPUT_CEILING + 1, DeployGuards.NAV_8DP_INPUT_CEILING + 1);
    }

    function test_requireFirstNavNearMarket_isExactAtTheCeilingWithoutOverflow() public view {
        uint256 top = DeployGuards.NAV_8DP_INPUT_CEILING;
        harness.requireFirstNavNearMarket("KO", "US191216DP21", top, top);
        _expectOutsideBand(top - top / 50 - 1, top);
    }

    function test_requireFreshFirstNavReference_isInclusiveAtTheQuoteAgeAndRefusesTheFuture() public view {
        uint256 nowSecs = 1_750_000_000;
        harness.requireFreshFirstNavReference("KO", nowSecs, nowSecs);
        harness.requireFreshFirstNavReference("KO", nowSecs - 1800, nowSecs);
        _expectNavRevert(
            abi.encodeCall(GuardsHarness.requireFreshFirstNavReference, ("KO", nowSecs - 1801, nowSecs)),
            abi.encodeWithSelector(DeployGuards.FirstNavReferenceStale.selector, "KO", nowSecs - 1801, nowSecs)
        );
        _expectNavRevert(
            abi.encodeCall(GuardsHarness.requireFreshFirstNavReference, ("KO", nowSecs + 1, nowSecs)),
            abi.encodeWithSelector(DeployGuards.FirstNavReferenceFromTheFuture.selector, "KO", nowSecs + 1, nowSecs)
        );
    }

    function test_parseFirstNavInput_isStrictDecimal() public view {
        assertEq(harness.parseFirstNavInput("KO", "K", "90000000", 16), 90_000_000);
        string[7] memory bad = ["", "0", "0x10", "1_0", " 10", "1.5", "-5"];
        for (uint256 i; i < bad.length; ++i) {
            bytes memory want = bytes(bad[i]).length == 0
                ? abi.encodeWithSelector(DeployGuards.FirstNavInputMissing.selector, "KO", "K")
                : abi.encodeWithSelector(DeployGuards.FirstNavInputInvalid.selector, "KO", "K", bad[i]);
            _expectNavRevert(abi.encodeCall(GuardsHarness.parseFirstNavInput, ("KO", "K", bad[i], 16)), want);
        }
        _expectNavRevert(
            abi.encodeCall(GuardsHarness.parseFirstNavInput, ("KO", "K", "12345678901234567", 16)),
            abi.encodeWithSelector(DeployGuards.FirstNavInputInvalid.selector, "KO", "K", "12345678901234567")
        );
    }

    function _expectOutsideBand(uint256 seed8, uint256 market8) internal view {
        _expectNavRevert(
            abi.encodeCall(GuardsHarness.requireFirstNavNearMarket, ("KO", "US191216DP21", seed8, market8)),
            abi.encodeWithSelector(DeployGuards.FirstNavOutsideBand.selector, "KO", "US191216DP21", seed8, market8)
        );
    }

    function _expectNavRevert(bytes memory call_, bytes memory expected) internal view {
        (bool ok, bytes memory ret) = address(harness).staticcall(call_);
        assertFalse(ok, "expected the first-NAV guard to revert");
        assertEq(ret, expected, "wrong first-NAV refusal");
    }

    /// {_expectGuardRevert}'s shape for the ISIN guards: same substring match on the REASON,
    /// over an arbitrary encoded call because these two guards take different arguments.
    function _expectIsinRevert(bytes memory call_, string memory needle) internal view {
        (bool ok, bytes memory ret) = address(harness).staticcall(call_);
        assertFalse(ok, string.concat("expected the guard to revert with: ", needle));
        string memory reason = _revertReason(ret);
        assertTrue(
            _contains(reason, needle),
            string.concat("wrong revert reason\n   expected substring: ", needle, "\n   actual: ", reason)
        );
    }

    function _expectBadIsin(string memory isin, string memory needle) internal view {
        _expectIsinRevert(abi.encodeCall(GuardsHarness.requireValidIsin, (isin)), needle);
    }

    /// The real production oracle, seeded the way the keeper seeds it.
    function _seededMirror() internal returns (SanctionsOracleMirror oracle) {
        oracle = new SanctionsOracleMirror(address(this), address(this), address(0));
        address[] memory sdn = new address[](1);
        sdn[0] = KNOWN_FLAGGED;
        oracle.addToSanctionsList(sdn);
    }

    /// Matches the REASON, not merely the fact of a revert — same contract as
    /// {ScriptRevertAsserts._expectRunRevert}, which cannot be reused directly because the
    /// guard is not a `run()`. Substring, because the messages interpolate addresses.
    function _expectGuardRevert(address oracle, string memory needle) internal {
        vm.chainId(PROD_L2);
        (bool ok, bytes memory ret) = address(harness).staticcall(
            abi.encodeWithSelector(
                GuardsHarness.requireSanctionsOracleAnswers.selector,
                oracle,
                KNOWN_FLAGGED,
                KNOWN_CLEAN,
                "SANCTIONS_LIST"
            )
        );
        assertFalse(ok, string.concat("expected the guard to revert with: ", needle));
        string memory reason = _revertReason(ret);
        assertTrue(
            _contains(reason, needle),
            string.concat("wrong revert reason\n   expected substring: ", needle, "\n   actual: ", reason)
        );
    }

    function _isDev(uint256 chainId) internal returns (bool) {
        vm.chainId(chainId);
        return harness.isDevChain();
    }
}

/// An oracle wired to `true`: structurally perfect, and it would freeze the token.
contract AlwaysSanctionedOracle is ISanctionsList {
    function isSanctioned(address) external pure override returns (bool) {
        return true;
    }
}

/// An oracle that cannot answer at all. Must fail the deploy loudly rather than read
/// as "does not flag".
contract RevertingOracle is ISanctionsList {
    function isSanctioned(address) external pure override returns (bool) {
        revert("oracle unavailable");
    }
}

/// Answers with 4 bytes instead of 32 — a successful call whose payload `abi.decode`
/// must never be pointed at.
contract ShortAnswerOracle {
    fallback() external {
        assembly {
            mstore(0, 1)
            return(0, 4)
        }
    }
}

/// The one thing {DeployGuards.requireIsinVacant} reads off a factory, with a setter so a
/// test can stage an ALREADY-CLAIMED ISIN. Populating the real {TokenFactory} would mean
/// driving a full `deployToken` (NAV feed, forwarder, roles) to assert one mapping read;
/// test_requireIsinVacant_acceptsAnUnclaimedIsinOnTheRealFactory is what keeps this
/// signature honest against the real contract.
contract MockIsinRegistry {
    mapping(string => address) private _tokenByIsin;

    function setToken(string memory isin, address token) external {
        _tokenByIsin[isin] = token;
    }

    function tokenByIsin(string memory isin) external view returns (address) {
        return _tokenByIsin[isin];
    }
}

/// @title DeployScriptsTest
/// @notice Executes the deploy scripts themselves — nothing in the suite did before.
///
/// Every scenario below is calibrated against THE CONFIGURATION A PRODUCTION-L2 DEMO
/// STACK WAS ONCE DEPLOYED WITH (GYL-1135): a TimelockController with `delay = 0` whose
/// sole proposer is the deployer EOA, and `IssuanceManager.initialize(deployer, deployer,
/// deployer)` with no hand-over at all. That stack has since been retired and is not
/// tracked (DEPLOYMENTS.md is the register). Each `_reject…` scenario feeds the scripts
/// one slice of that configuration and asserts they now refuse to deploy it.
///
/// ── Why this is ONE test function ─────────────────────────────────────────────
/// `forge test` (1.5.x) executes the test functions of a suite IN PARALLEL, while
/// `vm.setEnv` mutates process-global state that every thread shares. Splitting these
/// scenarios into separate test functions makes them race: one test blanks
/// `GOVERNANCE_MULTISIG` while another is mid-`run()` expecting it set, and the suite
/// fails a different subset on every invocation. They are therefore driven sequentially
/// from a single entry point, with `vm.snapshotState` / `vm.revertToState` isolating EVM
/// state between scenarios (also required because two successful runs on one chain would
/// otherwise collide at the same deterministic CREATE2 addresses). Guard behaviour that
/// needs no environment variables lives in {DeployGuardsTest} above, split normally.
///
/// ── How a `forge script` runs inside `forge test` ─────────────────────────────
/// `vm.startBroadcast()` executes as `tx.origin` (DEFAULT_SENDER) while `msg.sender`
/// inside `run()` is this test contract; under a real `forge script` the two are the same
/// account. That is why the scripts identify the deployer via {DeployGuards.broadcaster}
/// (`tx.origin`). Foundry also rewrites CREATE2 to the canonical `0x4e59…4956C` proxy here
/// exactly as it does when broadcasting, so the deterministic addressing below is the real
/// production scheme rather than a test-only approximation.
contract DeployScriptsTest is ScriptRevertAsserts {
    uint256 constant PROD_L2 = 8453; // a production L2 that a `!= 1` denylist lets through
    uint256 constant SEPOLIA = 11155111;
    uint256 constant ANVIL = 31337;

    // Distinct production role holders — none of them the deployer.
    address constant GOVERNANCE = address(0x60E1);
    address constant OPS = address(0x0B5);
    address constant SUBSCRIBER = address(0x5BC1);
    address constant REDEEMER = address(0xEDEE);
    address constant WHITELIST_ADMIN = address(0x117E);
    address constant ISSUANCE_PAUSER = address(0xBA5E);
    address constant NAV_OWNER = address(0x0AC1);
    address constant TREASURER = address(0x77EA);
    address constant QUOTE_SIGNER = address(0x519E);
    address constant ALLOWLIST_ADMIN = address(0xA110);
    address constant WITHDRAWAL = address(0x7DA5);

    /// The dev mock. Production scenarios must REFUSE this contract as SANCTIONS_LIST.
    MockSanctionsList sanctions;
    /// The real production oracle (GYL-1051) — what a production run must be given.
    SanctionsOracleMirror prodOracle;
    /// Stands in for an address on the live OFAC/SDN feed: {prodOracle} flags it, and it is
    /// what `SANCTIONS_PROBE_FLAGGED` names so the deploy's behavioural screen can pass.
    address constant SDN_SUBJECT = address(0x5D4);
    MockUSDC usdc;
    uint256 snap;

    function setUp() public {
        // TimelockController treats timestamp 1 as its "done" sentinel, and forge starts
        // tests at timestamp 1, so a delay-0 schedule+execute would look already-executed.
        vm.warp(1_750_000_000);
        sanctions = new MockSanctionsList(address(this));
        prodOracle = new SanctionsOracleMirror(GOVERNANCE, OPS, address(0));

        // Audit FIND-006: seeded, because the production fixture must model an oracle that
        // actually screens. It was previously constructed and left empty, which answers
        // `false` for every address — the unseeded-mirror case D-33 exists to refuse, and
        // the behavioural guard in DeployDevNet now rejects it outright. A fixture that
        // cannot pass the deploy's own compliance check is not a production happy path.
        address[] memory sdn = new address[](1);
        sdn[0] = SDN_SUBJECT;
        vm.prank(OPS); // SANCTIONS_UPDATER_ROLE on prodOracle
        prodOracle.addToSanctionsList(sdn);

        usdc = new MockUSDC();
    }

    /// Single entry point — see the contract-level note on why these are not separate
    /// test functions. Each scenario restores EVM state before the next one starts.
    function test_deployScripts_rejectTheLiveIncidentConfiguration() public {
        snap = vm.snapshotState();

        // ── DeployDevNet ──────────────────────────────────────────────────────
        _run(this.reject_devNet_unsetGovernanceMultisig);
        _run(this.reject_devNet_governanceIsTheDeployer);
        _run(this.reject_devNet_zeroTimelockDelayOnProdL2);
        _run(this.reject_devNet_unsetTimelockDelayOnProdL2);
        _run(this.reject_devNet_unsetSanctionsListOnProdL2);
        _run(this.reject_devNet_sanctionsListWithoutCode);
        _run(this.reject_devNet_sanctionsListIsADevMock);
        _run(this.reject_devNet_unseededSanctionsOracleOnProd);
        _run(this.reject_devNet_sanctionsOracleWithNoGasMarginOnProd);
        _run(this.reject_devNet_subscriberEqualsRedeemer);
        _run(this.reject_devNet_issuancePauserEqualsSubscriber);
        _run(this.reject_devNet_unsetIssuancePauserOnProd);
        _run(this.accept_devNet_productionHappyPath);
        _run(this.accept_devNet_anvilDevPathStillWorks);
        _run(this.accept_devNet_everySeriesTokenAdminIsTheTimelock);
        _run(this.accept_bootstrapAddressesDifferAcrossChains);

        // ── DeployTimelock ────────────────────────────────────────────────────
        _run(this.reject_timelock_unsetIssuanceManagerOnProd);
        _run(this.reject_timelock_zeroDelayOnProdL2);
        _run(this.reject_timelock_multisigIsTheDeployer);
        _run(this.accept_timelock_productionHappyPath);

        // ── DeployAtomicSettlement ────────────────────────────────────────────
        _run(this.reject_atomic_unsetTimelockOnProd);
        _run(this.reject_atomic_treasurerIsTheDeployer);
        _run(this.reject_atomic_cosmeticZeroDelayTimelock);
        _run(this.reject_atomic_deployerIsSoleProposer);
        _run(this.accept_atomic_productionHappyPath);

        // ── DeployNAVFeed ─────────────────────────────────────────────────────
        _run(this.reject_navFeed_forwarderOwnerIsAnEoa);
        _run(this.reject_navFeed_unsetForwarderOwnerOnProd);
        _run(this.reject_navFeed_unsetGuardianOnProd);
        _run(this.reject_navFeed_guardianIsTheOperator);

        // ── BscKmsStack run C: first-NAV preflight (GLD-637) ──────────────────
        new BscKmsNavSeedScenarios().runAll();
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  DeployDevNet
    // ══════════════════════════════════════════════════════════════════════════

    /// Catches: the deployer silently becoming governance because the var was never
    /// exported. `_envOrDefault("GOVERNANCE_MULTISIG", msg.sender)` made an unset var
    /// indistinguishable from "the deployer is governance".
    function reject_devNet_unsetGovernanceMultisig() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        vm.setEnv("GOVERNANCE_MULTISIG", "");
        _expectRunRevert(address(new DeployDevNet()), "env var GOVERNANCE_MULTISIG is required on chainId 8453");
    }

    /// Catches: the exact live incident topology — a privileged role pointed at the
    /// broadcaster. Setting the var is not enough; it must not name the deployer.
    function reject_devNet_governanceIsTheDeployer() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("GOVERNANCE_MULTISIG", DEFAULT_SENDER);
        _expectRunRevert(address(new DeployDevNet()), "GOVERNANCE_MULTISIG must not be the deployer EOA");
    }

    /// Catches: `TIMELOCK_DELAY_SECONDS=0` on a production chain — the single value that
    /// turned the incident stack's timelock into a rubber stamp, and what `.env.example`
    /// shipped on line 2. The old guard (`block.chainid == 31337 ? 0 : 172800`) had no
    /// floor at all.
    function reject_devNet_zeroTimelockDelayOnProdL2() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "0");
        _expectRunRevert(
            address(new DeployDevNet()),
            "TIMELOCK_DELAY_SECONDS=0 is below the 172800s (48h) minimum on production chainId 8453"
        );
    }

    /// Catches: relying on an implicit default for the delay on production.
    function reject_devNet_unsetTimelockDelayOnProdL2() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "");
        _expectRunRevert(address(new DeployDevNet()), "env var TIMELOCK_DELAY_SECONDS is required");
    }

    /// Catches: deploying a WRITABLE MockSanctionsList as the compliance oracle on a
    /// production chain. The old guard was `require(block.chainid != 1)`, so on a production L2 this
    /// would have wired in a mock that screens nobody.
    function reject_devNet_unsetSanctionsListOnProdL2() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        vm.setEnv("SANCTIONS_LIST", "");
        _expectRunRevert(address(new DeployDevNet()), "env var SANCTIONS_LIST is required on chainId 8453");
    }

    /// Catches: a sanctions oracle that is an EOA or a typo'd address with no code —
    /// every `isSanctioned` staticcall against it fails or returns nothing.
    function reject_devNet_sanctionsListWithoutCode() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("SANCTIONS_LIST", address(0xDEAD));
        _expectRunRevert(address(new DeployDevNet()), "SANCTIONS_LIST (0x000000000000000000000000000000000000dEaD) has no code");
    }

    /// Catches: an ALREADY-DEPLOYED dev mock handed to a production run as SANCTIONS_LIST.
    ///
    /// `requireProdContract` only proves `code.length != 0`, which a MockSanctionsList
    /// satisfies — so before {DeployGuards.requireProdNotMock} the whole production path
    /// accepted a writable fake oracle as long as it was already on chain (and
    /// `DeployMockSanctionsList.s.sol` had no chain guard at all, so putting one there was
    /// a single unguarded `forge script` away). Screening is fail-closed in GyldBondToken,
    /// so whoever can write that list can freeze every holder of every series.
    function reject_devNet_sanctionsListIsADevMock() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("SANCTIONS_LIST", address(sanctions));
        _expectRunRevert(
            address(new DeployDevNet()),
            "is a DEV MOCK whose sanctions list is writable - it must never be used on production chainId 8453"
        );
    }

    /// Audit FIND-006. Catches the failure every structural guard above is blind to: an
    /// oracle that is a real contract, is not the dev mock, implements the interface, and
    /// screens NOBODY. A freshly deployed SanctionsOracleMirror answers `false` for every
    /// address, so it satisfies `requireProdContract` and `requireProdNotMock` alike and
    /// would ship a series with compliance silently switched off.
    ///
    /// This is also the test that proves the behavioural guard is WIRED IN. It lived in
    /// DeployGuards with full unit coverage and no caller for its whole existence, which is
    /// a control that exists on paper only — exactly what a reviewer greps for.
    function reject_devNet_unseededSanctionsOracleOnProd() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("SANCTIONS_LIST", address(new SanctionsOracleMirror(GOVERNANCE, OPS, address(0))));
        _expectRunRevert(
            address(new DeployDevNet()),
            "does NOT flag known-sanctioned"
        );
    }

    /// The other half: an oracle that answers correctly but cannot afford to. The deploy
    /// reads it with the whole transaction behind it; a transfer forwards 63/64 of what is
    /// left, so an oracle with no margin passes admission and fails on a holder's transfer.
    function reject_devNet_sanctionsOracleWithNoGasMarginOnProd() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();

        SanctionsOracleMirror spent = new SanctionsOracleMirror(GOVERNANCE, OPS, address(0));
        address[] memory sdn = new address[](1);
        sdn[0] = SDN_SUBJECT;
        vm.prank(OPS);
        spent.addToSanctionsList(sdn);
        GasGriefingOracle upstream = new GasGriefingOracle();
        vm.prank(GOVERNANCE);
        spent.setForwardingOracle(address(upstream));

        _setAddr("SANCTIONS_LIST", address(spent));
        _expectRunRevert(
            address(new DeployDevNet()),
            "no margin left on the transfer path"
        );
    }

    /// Catches: collapsing the deliberate mint/burn two-key quorum into one address.
    function reject_devNet_subscriberEqualsRedeemer() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("REDEEMER_ADDRESS", SUBSCRIBER);
        _expectRunRevert(
            address(new DeployDevNet()),
            "SUBSCRIBER_ADDRESS and REDEEMER_ADDRESS must be different addresses on production"
        );
    }

    /// Catches: pointing the mint-path brake at the very key it exists to stop. The pause
    /// added for audit FIND-001 is only a control while a second party holds it.
    function reject_devNet_issuancePauserEqualsSubscriber() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        _setAddr("ISSUANCE_PAUSER", SUBSCRIBER);
        _expectRunRevert(
            address(new DeployDevNet()),
            "SUBSCRIBER_ADDRESS and ISSUANCE_PAUSER must be different addresses on production"
        );
    }

    /// Catches the FIND-001 regression directly: ISSUANCE_PAUSER unset on production must
    /// abort rather than deploy a "pausable" manager whose pauser role has no holder.
    function reject_devNet_unsetIssuancePauserOnProd() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();
        vm.setEnv("ISSUANCE_PAUSER", "");
        _expectRunRevert(address(new DeployDevNet()), "env var ISSUANCE_PAUSER is required on chainId 8453");
    }

    /// Every bond series this run deploys must leave DEFAULT_ADMIN_ROLE with the timelock
    /// and NOT with the broadcaster — the per-token form of the GYL-1135 property
    /// (the other scenarios in this file assert it for IssuanceManager and the swap, but
    /// this is the only place it is checked on the tokens themselves).
    ///
    /// Asserted on Anvil because that is the only path where the delay-0 factory hand-off
    /// completes inside a single run and the series are actually deployed.
    function accept_devNet_everySeriesTokenAdminIsTheTimelock() external {
        vm.chainId(ANVIL);
        _clearEnv();

        DeployDevNet script = new DeployDevNet();
        script.run();

        assertEq(script.bondTokenCount(), 3, "expected the three dev series to be deployed");
        for (uint256 i = 0; i < script.bondTokenCount(); i++) {
            GyldBondToken t = GyldBondToken(script.bondTokens(i));
            assertTrue(t.hasRole(bytes32(0), address(script.timelock())), "timelock is not the token admin");
            assertFalse(t.hasRole(bytes32(0), DEFAULT_SENDER), "deployer kept DEFAULT_ADMIN on a series");
        }
    }

    /// The production happy path. Asserts the property the incident violated: when the
    /// script finishes, the deployer holds NOTHING, the timelock is a real 48h gate the
    /// deployer cannot propose through, and the publicly-known Anvil key is not an AP.
    function accept_devNet_productionHappyPath() external {
        vm.chainId(PROD_L2);
        _devNetProdEnv();

        DeployDevNet script = new DeployDevNet();
        script.run();

        IssuanceManager im = script.issuanceMgr();
        TimelockController tl = script.timelock();

        assertTrue(im.hasRole(im.DEFAULT_ADMIN_ROLE(), address(tl)), "timelock is not IssuanceManager admin");
        assertFalse(im.hasRole(im.DEFAULT_ADMIN_ROLE(), DEFAULT_SENDER), "deployer kept DEFAULT_ADMIN");
        assertFalse(im.hasRole(im.WHITELIST_ADMIN_ROLE(), DEFAULT_SENDER), "deployer kept WHITELIST_ADMIN");
        assertFalse(im.hasRole(im.SUBSCRIBER_ROLE(), DEFAULT_SENDER), "deployer kept SUBSCRIBER_ROLE");
        assertFalse(im.hasRole(im.REDEEMER_ROLE(), DEFAULT_SENDER), "deployer kept REDEEMER_ROLE");
        assertFalse(im.hasRole(im.REGISTRAR_ROLE(), DEFAULT_SENDER), "deployer kept REGISTRAR_ROLE");

        // audit FIND-001: the mint-path brake must actually be held by the ops key, and not
        // by the deployer. Shipped once with no holder at all, which made pauseIssuance()
        // uncallable by anyone.
        assertTrue(
            im.hasRole(im.ISSUANCE_PAUSER_ROLE(), ISSUANCE_PAUSER), "ops key is not the issuance pauser"
        );
        assertFalse(im.hasRole(im.ISSUANCE_PAUSER_ROLE(), DEFAULT_SENDER), "deployer kept ISSUANCE_PAUSER_ROLE");

        // A timelock that gates nothing is the heart of the incident.
        assertEq(tl.getMinDelay(), 48 hours, "production timelock delay must be 48h");
        assertFalse(tl.hasRole(DeployGuards.PROPOSER_ROLE, DEFAULT_SENDER), "deployer is a timelock proposer");
        assertFalse(tl.hasRole(DeployGuards.CANCELLER_ROLE, DEFAULT_SENDER), "deployer is a timelock canceller");
        assertFalse(tl.hasRole(bytes32(0), DEFAULT_SENDER), "deployer is timelock admin");
        assertTrue(tl.hasRole(DeployGuards.PROPOSER_ROLE, GOVERNANCE), "governance multisig cannot propose");

        // Ownable2Step hand-off is genuinely in flight; the multisig accepts it through
        // the timelock once the delay elapses.
        assertEq(script.factory().pendingOwner(), address(tl), "factory pendingOwner is not the timelock");
        assertFalse(script.factoryOwnershipAccepted(), "a 48h delay cannot be executed inside the deploy");

        // The real oracle was used — no mock deployed — and Anvil account[1], whose
        // private key is printed in the Anvil banner, is not a whitelisted AP.
        assertEq(script.sanctionsOracle(), address(prodOracle), "sanctions oracle mismatch");
        assertFalse(
            im.whitelisted(DeployGuards.ANVIL_ACCOUNT_1),
            "publicly-known Anvil key was whitelisted on a production chain"
        );
    }

    /// Regression: hardening production is worthless if it breaks local development.
    /// The zero-config Anvil flow must still deploy end to end.
    function accept_devNet_anvilDevPathStillWorks() external {
        vm.chainId(ANVIL);
        _clearEnv();

        DeployDevNet script = new DeployDevNet();
        script.run();

        assertEq(script.timelockDelay(), 0, "Anvil delay should default to 0");
        assertTrue(script.factoryOwnershipAccepted(), "factory ownership not accepted on Anvil");
        assertEq(script.factory().owner(), address(script.timelock()), "factory owner is not the timelock");
        assertEq(script.factory().pendingOwner(), address(0), "factory still has a pending owner");
        assertTrue(script.issuanceMgr().whitelisted(DeployGuards.ANVIL_ACCOUNT_1), "Anvil acct[1] not whitelisted");
        assertGt(script.sanctionsOracle().code.length, 0, "no mock sanctions oracle deployed");

        // Even on Anvil the deployer does not keep admin — the hand-over is not
        // production-only behaviour that first executes on the day it matters.
        IssuanceManager im = script.issuanceMgr();
        assertFalse(im.hasRole(im.DEFAULT_ADMIN_ROLE(), DEFAULT_SENDER), "deployer kept admin on Anvil");
    }

    /// Catches: identical bootstrap addresses on different chains — the H-3 finding, where
    /// `0x7c1798…70ad` is a MockSanctionsList on Sepolia but a live GyldBondToken on a
    /// production L2, and `0x18ce55…6317` is a GyldBondToken on Sepolia but a TokenFactory there.
    ///
    /// Deployed through the canonical CREATE2 proxy, an address depends ONLY on
    /// (salt, initcode) — the deployer's nonce is irrelevant. The constructor arguments
    /// below are byte-identical across the two runs, so without the `block.chainid` term
    /// in the salt these deployments would land on exactly the same addresses (and the
    /// second run would revert on the collision).
    ///
    /// EVM state is rolled back between the two runs on purpose. That is what reproduces
    /// the real-world shape of the incident: the SAME deployer at the SAME nonce, running
    /// on two chains. Without it a plain-CREATE contract would land on two different
    /// addresses merely because the second script instance sits at a different address,
    /// and the collision this test exists to catch would be invisible — TokenFactory,
    /// which used plain CREATE until GYL-1135, collides here if the salted CREATE2 path
    /// is removed.
    function accept_bootstrapAddressesDifferAcrossChains() external {
        _devNetProdEnv();
        uint256 pristine = vm.snapshotState();

        vm.chainId(PROD_L2);
        DeployDevNet onProdL2 = new DeployDevNet();
        onProdL2.run();
        address prodScript = address(onProdL2);
        address prodTimelock = address(onProdL2.timelock());
        address prodIssuance = address(onProdL2.issuanceMgr());
        address prodFactory = address(onProdL2.factory());

        // Rewind everything the production-L2 run touched, including nonces, so the Sepolia run
        // starts from a byte-identical world with only `block.chainid` differing.
        vm.revertToState(pristine);

        vm.chainId(SEPOLIA);
        DeployDevNet onSepolia = new DeployDevNet();
        onSepolia.run();

        // Guard on the premise: if the two runs did not start from the same deployer+nonce
        // the divergence assertions below would pass for the wrong reason.
        assertEq(prodScript, address(onSepolia), "the two runs must model the same deployer at the same nonce");

        assertTrue(prodTimelock != address(onSepolia.timelock()), "TimelockController collides across chains");
        assertTrue(prodIssuance != address(onSepolia.issuanceMgr()), "IssuanceManager proxy collides across chains");
        assertTrue(prodFactory != address(onSepolia.factory()), "TokenFactory collides across chains");
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  DeployTimelock
    // ══════════════════════════════════════════════════════════════════════════

    /// Catches: the silent skip. `try vm.envAddress("ISSUANCE_MANAGER_ADDRESS") {} catch {}`
    /// meant a forgotten export left the deployer as the IssuanceManager's sole
    /// DEFAULT_ADMIN while the script still printed "complete".
    function reject_timelock_unsetIssuanceManagerOnProd() external {
        vm.chainId(PROD_L2);
        _timelockProdEnv();
        vm.setEnv("ISSUANCE_MANAGER_ADDRESS", "");
        _expectRunRevert(
            address(new DeployTimelock()), "env var ISSUANCE_MANAGER_ADDRESS is required on chainId 8453"
        );
    }

    /// Catches: `TIMELOCK_DELAY_SECONDS=0` on a production L2. The old check was
    /// `block.chainid != 1 || d >= 48 hours` — it accepted 0 on every chain except Ethereum.
    function reject_timelock_zeroDelayOnProdL2() external {
        vm.chainId(PROD_L2);
        _timelockProdEnv();
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "0");
        _expectRunRevert(
            address(new DeployTimelock()),
            "TIMELOCK_DELAY_SECONDS=0 is below the 172800s (48h) minimum on production chainId 8453"
        );
    }

    /// Catches: a timelock whose only proposer is the deployer — governance in name only.
    function reject_timelock_multisigIsTheDeployer() external {
        vm.chainId(PROD_L2);
        _timelockProdEnv();
        _setAddr("MULTISIG_ADDRESS", DEFAULT_SENDER);
        _expectRunRevert(address(new DeployTimelock()), "MULTISIG_ADDRESS must not be the deployer EOA");
    }

    function accept_timelock_productionHappyPath() external {
        vm.chainId(PROD_L2);
        (TokenFactory factory, IssuanceManager im) = _timelockProdEnv();

        DeployTimelock script = new DeployTimelock();
        script.run();

        TimelockController tl = script.timelock();
        assertEq(tl.getMinDelay(), 48 hours, "delay");
        assertTrue(im.hasRole(im.DEFAULT_ADMIN_ROLE(), address(tl)), "timelock is not IssuanceManager admin");
        assertFalse(im.hasRole(im.DEFAULT_ADMIN_ROLE(), DEFAULT_SENDER), "deployer kept DEFAULT_ADMIN");
        assertEq(factory.pendingOwner(), address(tl), "factory hand-off not started");
        assertFalse(tl.hasRole(DeployGuards.PROPOSER_ROLE, DEFAULT_SENDER), "deployer can propose");
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  DeployAtomicSettlement
    // ══════════════════════════════════════════════════════════════════════════

    /// Catches: the silent skip that leaves the deployer permanent DEFAULT_ADMIN of the
    /// contract that HOLDS the settlement inventory. It used to print
    /// "!! TIMELOCK_ADDRESS unset - deployer keeps DEFAULT_ADMIN (dev only)" and continue.
    function reject_atomic_unsetTimelockOnProd() external {
        vm.chainId(PROD_L2);
        _atomicProdEnv();
        vm.setEnv("TIMELOCK_ADDRESS", "");
        _expectRunRevert(
            address(new DeployAtomicSettlement()), "env var TIMELOCK_ADDRESS is required on chainId 8453"
        );
    }

    /// Catches: a privileged swap role pointed back at the broadcaster.
    function reject_atomic_treasurerIsTheDeployer() external {
        vm.chainId(PROD_L2);
        _atomicProdEnv();
        _setAddr("TREASURER_ADDRESS", DEFAULT_SENDER);
        _expectRunRevert(address(new DeployAtomicSettlement()), "TREASURER_ADDRESS must not be the deployer EOA");
    }

    /// Catches the subtlest form of the incident: the hand-over is performed CORRECTLY —
    /// the timelock really does hold DEFAULT_ADMIN and the deployer really was revoked —
    /// but the timelock has `delay = 0` and the deployer is its proposer, so the deployer
    /// can still execute anything instantly. Role-level assertions all pass here; only
    /// {DeployGuards.assertTimelockSane} catches it. This is the incident timelock.
    function reject_atomic_cosmeticZeroDelayTimelock() external {
        vm.chainId(PROD_L2);
        _atomicProdEnv();
        _setAddr("TIMELOCK_ADDRESS", address(_timelock(0, DEFAULT_SENDER)));
        _expectRunRevert(
            address(new DeployAtomicSettlement()), "minDelay is 0s, below the 172800s (48h) production minimum"
        );
    }

    /// Same shape with a compliant 48h delay but the deployer still holding PROPOSER_ROLE:
    /// the delay alone does not make governance non-unilateral.
    function reject_atomic_deployerIsSoleProposer() external {
        vm.chainId(PROD_L2);
        _atomicProdEnv();
        _setAddr("TIMELOCK_ADDRESS", address(_timelock(48 hours, DEFAULT_SENDER)));
        _expectRunRevert(
            address(new DeployAtomicSettlement()), "holds PROPOSER_ROLE on the timelock - the handover is cosmetic"
        );
    }

    function accept_atomic_productionHappyPath() external {
        vm.chainId(PROD_L2);
        _atomicProdEnv();

        DeployAtomicSettlement script = new DeployAtomicSettlement();
        script.run();

        address swap = address(script.swap());
        assertTrue(_hasRole(swap, bytes32(0), script.timelockAddress()), "timelock is not swap admin");
        assertFalse(_hasRole(swap, bytes32(0), DEFAULT_SENDER), "deployer kept swap DEFAULT_ADMIN");

        // GYL-1050: the KMS allowlist key survives the hand-over; the deployer's transient
        // copy of the same role does not.
        assertTrue(_hasRole(swap, keccak256("ALLOWLIST_ADMIN_ROLE"), ALLOWLIST_ADMIN), "allowlist admin lost its role");
        assertFalse(_hasRole(swap, keccak256("ALLOWLIST_ADMIN_ROLE"), DEFAULT_SENDER), "deployer kept ALLOWLIST_ADMIN");
        assertFalse(_hasRole(swap, keccak256("TREASURER_ROLE"), DEFAULT_SENDER), "deployer kept TREASURER_ROLE");
        assertFalse(_hasRole(swap, keccak256("PAUSER_ROLE"), DEFAULT_SENDER), "deployer kept PAUSER_ROLE");
        assertTrue(_hasRole(swap, keccak256("TREASURER_ROLE"), TREASURER), "treasurer lost TREASURER_ROLE");
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  DeployNAVFeed
    // ══════════════════════════════════════════════════════════════════════════

    /// Catches: the forwarder — the permanent address Morpho/Aave read prices from —
    /// owned by a single EOA that can repoint `setUpstreamOracle` at anything it likes.
    function reject_navFeed_forwarderOwnerIsAnEoa() external {
        vm.chainId(PROD_L2);
        _navFeedEnv();
        _setAddr("FORWARDER_OWNER", address(0xB0B));
        _expectRunRevert(
            address(new DeployNAVFeed()), "FORWARDER_OWNER (0x0000000000000000000000000000000000000B0b) has no code"
        );
    }

    /// Catches: FORWARDER_OWNER silently falling back to OPERATOR_ADDRESS (the hot
    /// NAV-pushing key) on a production chain — what `catch { forwarderOwner = operator; }` did.
    function reject_navFeed_unsetForwarderOwnerOnProd() external {
        vm.chainId(PROD_L2);
        _navFeedEnv();
        vm.setEnv("FORWARDER_OWNER", "");
        _expectRunRevert(address(new DeployNAVFeed()), "env var FORWARDER_OWNER is required on chainId 8453");
    }

    /// Catches: NAV_GUARDIAN unset on production and silently defaulting. The feed's
    /// emergency correction path is a 2-of-2, and a defaulted guardian is the D-7 defect
    /// (audit FIND-003) — one key holding both halves of the quorum.
    function reject_navFeed_unsetGuardianOnProd() external {
        vm.chainId(PROD_L2);
        _navFeedEnv();
        _setAddr("FORWARDER_OWNER", address(_timelock(48 hours, GOVERNANCE)));
        vm.setEnv("NAV_GUARDIAN", "");
        _expectRunRevert(address(new DeployNAVFeed()), "env var NAV_GUARDIAN is required on chainId 8453");
    }

    /// Catches: the guardian and the feed owner set to the SAME address on production,
    /// which collapses the 2-of-2 into a 1-of-1. `KaleidoscopeNAVFeed`'s constructor
    /// refuses it on-chain too; this fails earlier, naming the variable to fix.
    function reject_navFeed_guardianIsTheOperator() external {
        vm.chainId(PROD_L2);
        _navFeedEnv();
        _setAddr("FORWARDER_OWNER", address(_timelock(48 hours, GOVERNANCE)));
        _setAddr("NAV_GUARDIAN", NAV_OWNER); // == OPERATOR_ADDRESS
        _expectRunRevert(
            address(new DeployNAVFeed()), "OPERATOR_ADDRESS and NAV_GUARDIAN must be different addresses"
        );
    }

    // ══════════════════════════════════════════════════════════════════════════
    //  Fixtures
    // ══════════════════════════════════════════════════════════════════════════

    /// Runs one scenario and restores EVM state afterwards, so scenarios cannot leak
    /// contracts into each other or collide at the same deterministic CREATE2 address.
    function _run(function() external scenario) internal {
        scenario();
        // A scenario whose in-band assertion fired reverted INSIDE `vm.startBroadcast()`,
        // so `vm.stopBroadcast()` never ran. Broadcast state is cheatcode state, not EVM
        // state, so `revertToState` does not clear it and the next scenario's prank would
        // fail. Clearing it is best-effort: it reverts when no broadcast is active.
        (bool cleared,) = address(vm).call(abi.encodeWithSignature("stopBroadcast()"));
        cleared;
        vm.revertToState(snap);
    }

    /// Full, valid production environment for DeployDevNet.
    function _devNetProdEnv() internal {
        _clearEnv();
        _setAddr("GOVERNANCE_MULTISIG", GOVERNANCE);
        _setAddr("OPS_MULTISIG", OPS);
        _setAddr("SUBSCRIBER_ADDRESS", SUBSCRIBER);
        _setAddr("REDEEMER_ADDRESS", REDEEMER);
        _setAddr("WHITELIST_ADMIN", WHITELIST_ADMIN);
        _setAddr("ISSUANCE_PAUSER", ISSUANCE_PAUSER);
        _setAddr("NAV_FEED_OWNER", NAV_OWNER);
        _setAddr("SANCTIONS_LIST", address(prodOracle));
        // The live SDN designation the deploy screens against (audit FIND-006). On a real
        // run the operator reads this from the current OFAC feed at deploy time.
        _setAddr("SANCTIONS_PROBE_FLAGGED", SDN_SUBJECT);
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "172800");
    }

    /// Valid production environment for DeployTimelock, with a factory owned by the
    /// deployer and an IssuanceManager whose DEFAULT_ADMIN is the deployer — the
    /// pre-hand-over state this script exists to resolve.
    function _timelockProdEnv() internal returns (TokenFactory factory, IssuanceManager im) {
        _clearEnv();
        vm.startPrank(DEFAULT_SENDER, DEFAULT_SENDER);
        factory = new TokenFactory(address(new GyldBondToken()), address(sanctions), DEFAULT_SENDER);
        im = _issuanceManager();
        vm.stopPrank();

        _setAddr("MULTISIG_ADDRESS", GOVERNANCE);
        _setAddr("EVM_FACTORY_ADDRESS", address(factory));
        _setAddr("ISSUANCE_MANAGER_ADDRESS", address(im));
        vm.setEnv("TIMELOCK_DELAY_SECONDS", "172800");
    }

    /// Valid production environment for DeployAtomicSettlement.
    function _atomicProdEnv() internal {
        _clearEnv();
        vm.startPrank(DEFAULT_SENDER, DEFAULT_SENDER);
        IssuanceManager im = _issuanceManager();
        vm.stopPrank();

        _setAddr("USDC_ADDRESS", address(usdc));
        _setAddr("EVM_ISSUANCE_MANAGER", address(im));
        _setAddr("TIMELOCK_ADDRESS", address(_timelock(48 hours, GOVERNANCE)));
        _setAddr("OPS_MULTISIG", OPS);
        _setAddr("TREASURER_ADDRESS", TREASURER);
        _setAddr("QUOTE_SIGNER", QUOTE_SIGNER);
        _setAddr("ALLOWLIST_ADMIN", ALLOWLIST_ADMIN);
        _setAddr("WITHDRAWAL_WALLET", WITHDRAWAL);
    }

    function _navFeedEnv() internal {
        _clearEnv();
        _setAddr("OPERATOR_ADDRESS", NAV_OWNER);
        // Distinct from OPERATOR_ADDRESS by construction: the feed's emergency path is a
        // 2-of-2 and its constructor rejects a guardian equal to the owner (FIND-003).
        _setAddr("NAV_GUARDIAN", OPS);
        vm.setEnv("FEED_DESCRIPTION", "TBA / USD NAV");
    }

    function _issuanceManager() internal returns (IssuanceManager) {
        return IssuanceManager(
            address(
                new ERC1967Proxy(
                    address(new IssuanceManager()),
                    abi.encodeCall(IssuanceManager.initialize, (DEFAULT_SENDER, SUBSCRIBER, REDEEMER))
                )
            )
        );
    }

    function _timelock(uint256 minDelay, address proposer) internal returns (TimelockController) {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;
        address[] memory executors = new address[](1);
        executors[0] = address(0);
        return new TimelockController(minDelay, proposers, executors, address(0));
    }

    /// Every env var any script reads is explicitly blanked. A real `.env` is auto-loaded
    /// from the project root, and an empty value makes `vm.envAddress` / `vm.envUint`
    /// revert — exactly how an unset variable behaves.
    function _clearEnv() internal {
        string[27] memory keys = [
            "GOVERNANCE_MULTISIG",
            "OPS_MULTISIG",
            "SUBSCRIBER_ADDRESS",
            "REDEEMER_ADDRESS",
            "WHITELIST_ADMIN",
            "ISSUANCE_PAUSER",
            "NAV_FEED_OWNER",
            "SANCTIONS_LIST",
            "SANCTIONS_PROBE_FLAGGED",
            "TIMELOCK_DELAY_SECONDS",
            "MULTISIG_ADDRESS",
            "EVM_FACTORY_ADDRESS",
            "ISSUANCE_MANAGER_ADDRESS",
            "USDC_ADDRESS",
            "EVM_ISSUANCE_MANAGER",
            "TIMELOCK_ADDRESS",
            "TREASURER_ADDRESS",
            "QUOTE_SIGNER",
            "ALLOWLIST_ADMIN",
            "WITHDRAWAL_WALLET",
            "MAX_QUOTE_DEVIATION_BPS",
            "MAX_NAV_AGE_SECS",
            "SERIES_TOKENS",
            "ALLOWED_TAKERS",
            "OPERATOR_ADDRESS",
            "FORWARDER_OWNER",
            "NAV_GUARDIAN"
        ];
        for (uint256 i = 0; i < keys.length; i++) {
            vm.setEnv(keys[i], "");
        }
        vm.setEnv("FEED_DESCRIPTION", "");
    }

    function _setAddr(string memory key, address value) internal {
        vm.setEnv(key, vm.toString(value));
    }

    function _hasRole(address target, bytes32 role, address account) internal view returns (bool) {
        (bool ok, bytes memory ret) =
            target.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", role, account));
        require(ok, "hasRole staticcall failed");
        return abi.decode(ret, (bool));
    }

    // Revert assertions (_expectRunRevert / _revertReason / _contains) live in
    // {ScriptRevertAsserts}.
}

/// @title DeployMockSanctionsListTest
/// @notice The one script whose entire product is a FAKE compliance oracle.
///
/// It shipped with no chain guard of any kind — not even the `block.chainid != 1` denylist
/// the other scripts had — so `forge script DeployMockSanctionsList --rpc-url <production-rpc>` put a
/// writable sanctions oracle on a production chain. Combined with
/// {DeployGuards.requireProdContract}, which can only assert `code.length != 0`, that mock
/// then SATISFIED the production `SANCTIONS_LIST` requirement: a live route straight around
/// the rest of the GYL-1135 hardening. GyldBondToken screening is fail-closed, so anyone
/// able to write that list can freeze transfers for every holder of every series.
///
/// Safe to split into parallel test functions: this script reads no environment variables,
/// so unlike {DeployScriptsTest} there is no process-global state to race on.
contract DeployMockSanctionsListTest is ScriptRevertAsserts {
    /// The guard is an ALLOWLIST, so every chain that is not Anvil/Sepolia is refused —
    /// including chains that do not exist yet (999_999_999 stands in for one).
    function test_run_refusedOnEveryProductionChain() public {
        uint256[7] memory production = [uint256(1), 8453, 56, 42161, 10, 137, 999_999_999];
        for (uint256 i = 0; i < production.length; i++) {
            vm.chainId(production[i]);
            _expectRunRevert(
                address(new DeployMockSanctionsList()),
                string.concat(
                    "deploying a MockSanctionsList (a writable fake compliance oracle) is dev-only",
                    " and is NOT production-safe on chainId ",
                    vm.toString(production[i])
                )
            );
        }
    }

    /// Chain 84532 (an L2 testnet) is NOT on the dev allowlist — only Anvil and Ethereum
    /// Sepolia are. A near-miss chain id must not slip through.
    function test_run_refusedOnAnUnlistedTestnet() public {
        vm.chainId(84532);
        _expectRunRevert(address(new DeployMockSanctionsList()), "is dev-only and is NOT production-safe on chainId 84532");
    }

    /// The dev path still works, and the deployed mock is owned by the broadcaster — not
    /// by whoever calls it. Nobody else can mutate the list.
    function test_run_deploysAnOwnedMockOnADevChain() public {
        vm.chainId(31337);
        DeployMockSanctionsList script = new DeployMockSanctionsList();
        script.run();

        MockSanctionsList mock = script.mock();
        assertGt(address(mock).code.length, 0, "no mock deployed on Anvil");
        assertEq(mock.owner(), DEFAULT_SENDER, "mock owner is not the broadcaster");

        address stranger = address(0xBAD);
        address[] memory addrs = new address[](1);
        addrs[0] = address(0xB0B);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(MockSanctionsList.NotOwner.selector, stranger));
        mock.addToSanctionsList(addrs);
    }

    function test_run_deploysOnSepolia() public {
        vm.chainId(11155111);
        DeployMockSanctionsList script = new DeployMockSanctionsList();
        script.run();
        assertGt(address(script.mock()).code.length, 0, "no mock deployed on Sepolia");
    }
}

/// @title DeployMockUSDCTest
/// @notice The last ungated deploy script in the repo (GYL-1135 follow-up).
///
/// It shipped with no chain guard of any kind — not even the `block.chainid != 1` denylist
/// the other scripts had — so `forge script DeployMockUSDC --rpc-url <production-rpc>` deployed a
/// fake USDC on a production chain and minted 100,000 of it to three hardcoded Anvil
/// accounts, including `0x7099…79C8` whose private key is printed in the Anvil banner.
/// The mock token itself is worthless, but a "USDC" contract at a plausible address that
/// anyone with a public key can mint from is exactly the confusion the rest of this ticket
/// exists to prevent — and `ci/check_chain_guards.py` structurally could not catch it,
/// because it bans denylist guards and cannot see a MISSING one (fixed alongside this).
///
/// Safe to split into parallel test functions: this script reads no environment variables,
/// so unlike {DeployScriptsTest} there is no process-global state to race on.
contract DeployMockUSDCTest is ScriptRevertAsserts {
    /// The guard is an ALLOWLIST, so every chain that is not Anvil/Sepolia is refused —
    /// including chains that do not exist yet (999_999_999 stands in for one).
    function test_run_refusedOnEveryProductionChain() public {
        uint256[7] memory production = [uint256(1), 8453, 56, 42161, 10, 137, 999_999_999];
        for (uint256 i = 0; i < production.length; i++) {
            vm.chainId(production[i]);
            _expectRunRevert(
                address(new DeployMockUSDC()),
                string.concat(
                    "deploying MockUSDC and minting to publicly-keyed Anvil accounts is dev-only",
                    " and is NOT production-safe on chainId ",
                    vm.toString(production[i])
                )
            );
        }
    }

    /// Chain 84532 (an L2 testnet) is NOT on the dev allowlist — only Anvil and Ethereum
    /// Sepolia are. A near-miss chain id must not slip through.
    function test_run_refusedOnAnUnlistedTestnet() public {
        vm.chainId(84532);
        _expectRunRevert(address(new DeployMockUSDC()), "is dev-only and is NOT production-safe on chainId 84532");
    }

    /// The dev path still works and still funds the three Anvil accounts the local
    /// docker-compose flow expects — gating must not break local development.
    function test_run_mintsToTheAnvilAccountsOnADevChain() public {
        vm.chainId(31337);
        DeployMockUSDC script = new DeployMockUSDC();
        script.run();

        MockUSDC usdc = script.usdc();
        assertGt(address(usdc).code.length, 0, "no MockUSDC deployed on Anvil");
        assertEq(usdc.balanceOf(0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266), 100_000 * 1e6, "account0 not funded");
        assertEq(usdc.balanceOf(DeployGuards.ANVIL_ACCOUNT_1), 100_000 * 1e6, "account1 not funded");
        assertEq(usdc.balanceOf(0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC), 100_000 * 1e6, "account2 not funded");
    }

    function test_run_deploysOnSepolia() public {
        vm.chainId(11155111);
        DeployMockUSDC script = new DeployMockUSDC();
        script.run();
        assertGt(address(script.usdc()).code.length, 0, "no MockUSDC deployed on Sepolia");
    }
}

/// @title DeployMockStablecoinTest
/// @notice GLD-713: the 18dp "Gyld Test USD" cash token for BSC testnet (97).
///
/// Every env-reading assertion lives in ONE test function: `vm.setEnv` mutates
/// process-global state shared by every thread (see {DeployScriptsTest}), so a default
/// check split from an override check would race. The chain-guard tests read no env —
/// the guard fires before any `vm.env*` call — so they stay separate.
contract DeployMockStablecoinTest is ScriptRevertAsserts {
    string constant GUARD = "deploying the Gyld Test USD (gUSD) mock stablecoin is dev-only";

    /// Catches: a public-chain-deployable test stablecoin escaping onto a production chain
    /// — BSC mainnet (56) and opBNB (204) above all, the chains this token imitates.
    function test_run_refusedOnEveryProductionChain() public {
        uint256[7] memory production = [uint256(56), 97, 204, 1, 8453, 5611, 999_999_999];
        for (uint256 i = 0; i < production.length; i++) {
            vm.chainId(production[i]);
            _expectRunRevert(
                address(new DeployMockStablecoin()),
                string.concat(GUARD, " and is NOT production-safe on chainId ", vm.toString(production[i]))
            );
        }
    }

    /// Defaults (18dp, 1,000,000 gUSD to the broadcaster, broadcaster is minter) on
    /// Sepolia, then the MOCK_STABLE_DECIMALS override and its 6-or-18 rule.
    function test_run_onSepolia_defaultsTo18dp_andHonoursTheDecimalsOverride() public {
        vm.chainId(11155111);
        vm.setEnv("MOCK_STABLE_DECIMALS", "");
        vm.setEnv("MOCK_STABLE_MINT_TO", "");
        vm.setEnv("MOCK_STABLE_MINT_AMOUNT", "");

        DeployMockStablecoin script = new DeployMockStablecoin();
        script.run();
        GyldTestUSD gusd = script.stable();
        address deployer = DeployGuards.broadcaster();
        assertEq(gusd.decimals(), 18, "default must be 18dp (BNB-chain stablecoin shape)");
        assertEq(gusd.symbol(), "gUSD");
        assertEq(gusd.name(), "Gyld Test USD");
        assertEq(gusd.minter(), deployer, "broadcaster must be the minter");
        assertEq(gusd.balanceOf(deployer), 1_000_000e18, "initial supply not minted to broadcaster");

        // Minting is gated: a public-chain test token must not be a free faucet.
        vm.prank(address(0xBEEF));
        vm.expectRevert(abi.encodeWithSelector(GyldTestUSD.NotMinter.selector, address(0xBEEF)));
        gusd.mint(address(0xBEEF), 1);

        vm.setEnv("MOCK_STABLE_DECIMALS", "6");
        vm.setEnv("MOCK_STABLE_MINT_TO", vm.toString(address(0xA11CE)));
        vm.setEnv("MOCK_STABLE_MINT_AMOUNT", "5");
        script = new DeployMockStablecoin();
        script.run();
        assertEq(script.stable().decimals(), 6, "MOCK_STABLE_DECIMALS override ignored");
        assertEq(script.stable().balanceOf(address(0xA11CE)), 5e6, "MINT_TO / MINT_AMOUNT ignored");

        // Not one of the swap's accepted cash decimals (6 or 18): refused before broadcast.
        vm.setEnv("MOCK_STABLE_DECIMALS", "19");
        _expectRunRevert(address(new DeployMockStablecoin()), "MOCK_STABLE_DECIMALS=19 is not 6 or 18");
        vm.setEnv("MOCK_STABLE_DECIMALS", "5");
        _expectRunRevert(address(new DeployMockStablecoin()), "MOCK_STABLE_DECIMALS=5 is not 6 or 18");
        vm.setEnv("MOCK_STABLE_DECIMALS", "12");
        _expectRunRevert(address(new DeployMockStablecoin()), "MOCK_STABLE_DECIMALS=12 is not 6 or 18");

        vm.setEnv("MOCK_STABLE_DECIMALS", "");
        vm.setEnv("MOCK_STABLE_MINT_TO", "");
        vm.setEnv("MOCK_STABLE_MINT_AMOUNT", "");
    }
}
