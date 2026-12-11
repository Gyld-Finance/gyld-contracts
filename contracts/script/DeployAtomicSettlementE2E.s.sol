// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {GyldAtomicSwap} from "../GyldAtomicSwap.sol";
import {GyldBondToken} from "../GyldBondToken.sol";
import {IssuanceManager} from "../IssuanceManager.sol";
import {TokenFactory} from "../TokenFactory.sol";
import {KaleidoscopeNAVFeed} from "../KaleidoscopeNAVFeed.sol";
import {MockSanctionsList} from "../test/MockSanctionsList.sol";
import {MockUSDC} from "../test/MockUSDC.sol";
import {DeployGuards} from "./lib/DeployGuards.sol";

/// @title DeployAtomicSettlementE2E
/// @notice Self-contained Anvil deploy for the Rust M7 e2e golden
///         (`crates/e2e/tests/atomic_swap_flow.rs`). Deploys a minimal but real
///         self-custodial stack, pushes a NAV, seeds the swap's own inventory +
///         USDC liquidity, allowlists the taker, and STOPS — leaving the chain in
///         a ready state at `quoteEpoch == 0` for the Rust test to drive the full
///         AP round trip (BUY → REPLENISH → REDEEM → treasurer WITHDRAW) plus the
///         allowlist / NAV-band / StaleNav revert proofs.
///
///         Unlike `AtomicSettlementFlow.s.sol` (which drives the whole flow in
///         Solidity), this script does NOT execute any swap — the Rust seam
///         (SwapQuoteService + PrivkeySwapQuoteSigner → EvmAtomicSwap adapter →
///         SwapWatcher) is what M7 exercises. This is a fixtures builder only.
///
/// ── Role model (Anvil deterministic accounts) ──────────────────────────────
///   broadcaster / deployer = account[0]  — every admin/ops role, and the
///                                           QUOTE_SIGNER + TREASURER (the Rust
///                                           PrivkeySwapQuoteSigner uses acct[0]'s
///                                           key, so recovered signer holds
///                                           QUOTE_SIGNER_ROLE).
///   taker (AP)             = account[1]  — allowlisted for executeSwap, funded
///                                           with USDC.
///   non-allowlisted taker  = account[3]  — funded, deliberately NOT allowlisted
///                                           (allowlist-revert proof).
///   token operator/pauser  = account[4]  — MUST differ from the NAV feed owner
///                                           (= the deployer): the feed's emergency
///                                           path is a 2-of-2 and TokenFactory
///                                           reverts NavFeedOwnerIsOperator if the
///                                           guardian and the KMS signer collapse
///                                           into one key.
///   withdrawalWallet       = account[5]  — a FIXED destination distinct from the
///                                           treasurer, so the withdraw proof shows
///                                           funds landing at the admin-fixed wallet.
///   factory owner          = account[6]  — signs deployToken, so it is the feed's
///                                           rangeGovernor: must differ from the NAV
///                                           feed owner (account[0]).
///
/// ── Run (start anvil --chain-id 31337 first) ────────────────────────────────
///   forge script contracts/script/DeployAtomicSettlementE2E.s.sol \
///     --rpc-url http://127.0.0.1:8545 --broadcast \
///     --private-key $ANVIL_ACCT0_KEY   # from the Anvil startup banner; 31337-guarded
///
/// ── Outputs (grep the `KEY=VALUE` lines; feed to the Rust test env) ─────────
///   E2E_SWAP  E2E_TOKEN  E2E_USDC  E2E_NAVFEED  E2E_FORWARDER
///   E2E_ISSUANCE_MANAGER  E2E_WITHDRAWAL_WALLET
contract DeployAtomicSettlementE2E is Script {
    address constant TAKER = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8; // acct[1]
    address constant BOB = 0x90F79bf6EB2c4f870365E785982E1f101E93b906; // acct[3] (not allowlisted)
    address constant OPERATOR = 0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65; // acct[4]
    address constant WITHDRAWAL_WALLET = 0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc; // acct[5]
    uint256 immutable FACTORY_OWNER_PK =
        vm.deriveKey("test test test test test test test test test test test junk", 6); // acct[6]

    // $1.00 per token, 8dp — the product's NAV-per-token standard, and the mid the Rust
    // market-data fixture quotes against. 1e18 bond token <-> 1e6 USDC.
    int256 constant NAV = 1e8;
    uint16 constant MAX_BPS = 200; // 2% NAV band
    uint32 constant MAX_NAV_AGE = 86400; // 1 day

    function run() external {
        require(block.chainid == 31337, "DeployAtomicSettlementE2E: Anvil (chainId 31337) only");

        vm.startBroadcast();
        // Use the active broadcaster for roles, not the caller of run(): Forge
        // rejects reading msg.sender in a script that also broadcasts as acct[6].
        (, address deployer,) = vm.readCallers();

        // ── 1. Minimal base stack ────────────────────────────────────────────
        MockSanctionsList sanctions = new MockSanctionsList(deployer);
        MockUSDC usdc = new MockUSDC();

        IssuanceManager issuanceMgr = IssuanceManager(
            address(
                new ERC1967Proxy(
                    address(new IssuanceManager()),
                    abi.encodeCall(IssuanceManager.initialize, (deployer, deployer, deployer))
                )
            )
        );
        issuanceMgr.grantRole(issuanceMgr.WHITELIST_ADMIN_ROLE(), deployer);

        // ISSUANCE_PAUSER_ROLE (audit FIND-001). Anvil-only, so this is topology parity
        // rather than a control: the deployer is already every other role here. Granted to
        // acct[4] anyway, so a local stack has the same mint-brake shape as production —
        // a pauser distinct from the SUBSCRIBER key — and pauseIssuance() is exercisable
        // against this stack instead of reverting for want of a holder.
        issuanceMgr.grantRole(issuanceMgr.ISSUANCE_PAUSER_ROLE(), OPERATOR);

        TokenFactory factory = new TokenFactory(address(new GyldBondToken()), address(sanctions), vm.addr(FACTORY_OWNER_PK));
        issuanceMgr.grantRole(issuanceMgr.REGISTRAR_ROLE(), address(factory));

        // CAT-style series — signed by the factory owner (acct[6]); see the role model.
        // Audit FIND-012: a wrong claim is undone only by a 48 h releaseIsin — validate first.
        DeployGuards.requireValidIsin("US14913UBF66");
        DeployGuards.requireIsinVacant(address(factory), "US14913UBF66");
        vm.stopBroadcast();
        vm.broadcast(FACTORY_OWNER_PK);
        (address token_, address navFeed_, address forwarder_) = factory.deployToken(
            "Caterpillar Inc 3.7% 2028",
            "14913UBF6",
            "US14913UBF66",
            1_851_811_200,
            OPERATOR, // token operator / pauser (acct[4]; must differ from the NAV feed owner)
            address(issuanceMgr),
            deployer // NAV feed owner — the broadcaster, so it can push NAV below
        );
        vm.startBroadcast();
        GyldBondToken token = GyldBondToken(token_);
        KaleidoscopeNAVFeed navFeed = KaleidoscopeNAVFeed(navFeed_);

        // ── 2. NAV FIRST (executeSwap fails closed with InvalidNav otherwise) ─
        navFeed.updateAnswer(NAV);

        // ── 3. Self-custodial swap + wiring ───────────────────────────────────
        //   QUOTE_SIGNER = deployer (acct[0]) so the Rust PrivkeySwapQuoteSigner
        //   signs quotes that recover to a QUOTE_SIGNER_ROLE holder.
        GyldAtomicSwap swap = GyldAtomicSwap(
            address(
                new ERC1967Proxy(
                    address(new GyldAtomicSwap()),
                    abi.encodeCall(
                        GyldAtomicSwap.initialize,
                        (deployer, deployer, deployer, deployer, address(usdc), MAX_BPS, MAX_NAV_AGE)
                    )
                )
            )
        );
        issuanceMgr.addToWhitelist(address(swap)); // swap holds inventory → whitelisted AP (subscribe recipient)
        swap.registerSeries(address(token), factory.forwarderOf(address(token)));
        swap.setWithdrawalWallet(WITHDRAWAL_WALLET); // fixed treasury destination (distinct from treasurer)
        // setAllowed is gated on ALLOWLIST_ADMIN_ROLE, not DEFAULT_ADMIN_ROLE (GYL-1050).
        swap.grantRole(swap.ALLOWLIST_ADMIN_ROLE(), deployer);
        swap.setAllowed(TAKER, true); // acct[1] may be an executeSwap taker

        // ── 4. Seed the swap's OWN inventory + USDC liquidity ─────────────────
        // At NAV $1.00 the swap's 100-token inventory is only 100 USDC of notional; the
        // USDC faucet amounts below are deliberate headroom for the Rust test, not a
        // priced quantity, so they are left generous rather than rescaled with the NAV.
        issuanceMgr.subscribe(address(token), address(swap), 100e18); // 100 tokens minted DIRECTLY to the swap
        usdc.mint(address(swap), 100_000e6); // redeem-leg liquidity
        usdc.mint(TAKER, 1_000_000e6); // taker buys with this
        usdc.mint(BOB, 100_000e6); // funded for the allowlist-revert proof

        // Invariants (fail-loud if the fixture drifts).
        require(swap.quoteEpoch() == 0, "swap must be at epoch 0 for the Rust test");
        require(swap.registeredSeries(address(token)), "series not registered");
        require(swap.withdrawalWallet() == WITHDRAWAL_WALLET, "withdrawalWallet mismatch");
        require(swap.isAllowed(TAKER), "taker not allowlisted");
        require(!swap.isAllowed(BOB), "bob must NOT be allowlisted");
        require(issuanceMgr.whitelisted(address(swap)), "swap not whitelisted AP");
        require(token.balanceOf(address(swap)) == 100e18, "swap inventory not seeded");
        require(token.totalSupply() == 100e18, "unexpected supply after subscribe");

        vm.stopBroadcast();

        console2.log("=== DeployAtomicSettlementE2E: fixtures ready (epoch 0) ===");
        console2.log("E2E_SWAP=%s", address(swap));
        console2.log("E2E_TOKEN=%s", token_);
        console2.log("E2E_USDC=%s", address(usdc));
        console2.log("E2E_NAVFEED=%s", navFeed_);
        console2.log("E2E_FORWARDER=%s", forwarder_);
        console2.log("E2E_ISSUANCE_MANAGER=%s", address(issuanceMgr));
        console2.log("E2E_WITHDRAWAL_WALLET=%s", WITHDRAWAL_WALLET);
    }
}
