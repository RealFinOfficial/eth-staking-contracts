// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

import {BonusEscrow} from "../../../contracts/lp-staking/BonusEscrow.sol";
import {LPStakingVault} from "../../../contracts/lp-staking/LPStakingVault.sol";
import {LPTimelock} from "../../../contracts/lp-staking/deploy/LPTimelock.sol";
import {IBonusEscrowHooks} from "../../../contracts/lp-staking/interfaces/IBonusEscrowHooks.sol";
import {INonfungiblePositionManager} from "../../../contracts/lp-staking/interfaces/INonfungiblePositionManager.sol";
import {ISwapRouter02} from "../../../contracts/lp-staking/interfaces/ISwapRouter02.sol";
import {IUniswapV3Pool} from "../../../contracts/lp-staking/interfaces/IUniswapV3Pool.sol";
import {LiquidityAmounts} from "../../../contracts/lp-staking/libraries/LiquidityAmounts.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";
import {SwapParams, TwapGuard} from "../../../contracts/lp-staking/libraries/TwapGuard.sol";
import {TickMath} from "../../../contracts/lp-staking/libraries/TickMath.sol";
import {V3BonusVault} from "../../../contracts/staking-v3/V3BonusVault.sol";
import {OracleReader} from "../utils/OracleReader.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev The position manager lets anyone add liquidity to any position; the repo's interface leaves it out.
interface IIncreaseLiquidity {
    struct IncreaseLiquidityParams {
        uint256 tokenId;
        uint256 amount0Desired;
        uint256 amount1Desired;
        uint256 amount0Min;
        uint256 amount1Min;
        uint256 deadline;
    }

    function increaseLiquidity(IncreaseLiquidityParams calldata params)
        external
        payable
        returns (uint128 liquidity, uint256 amount0, uint256 amount1);
}

/**
 * @notice The rule on a bonus at a rebalance (40 % $ASSET, the value, the refusal) on the LIVE Avalanche
 *         C-Chain stack: both new implementations go behind the two live proxies in ONE batch of the live
 *         timelock (scheduled and executed as its Safe, after its real delay). Every reservation is equal
 *         to the wei before and after, and one real position of each contract is rebalanced: #93203 (the
 *         ApeBond bonus in {BonusEscrow}) and #93168 (the LP loyalty bonus in {V3BonusVault}). Prices are
 *         moved by real swaps in the real pool. USDC is token0 there, so the $ASSET price falls as the
 *         tick rises. The figures are printed (`-vv`). Read-only: a local fork, nothing is sent.
 *
 *  WHICH CURRENT PRICE (2026-12-30). The rule reads the pool's tick before the trades of the current
 *  second and not `slot0`. Three things are shown on the real pool: the oracle reading itself; that a
 *  rebalance whose own swap leg moves the pool by hundreds of ticks goes through in a calm or settled
 *  market with the bonus its preview announced (the largest live record, #93047, and both test
 *  positions made ten times larger); and that a push in the rebalance's own second is not seen at all.
 *  AND THE PRICE NOW (the audit of the same day). What a second-old price cannot see is a real move
 *  of the market in that second: after a buy that lifts the price, a thin range around the earlier
 *  price is USDC only under the price that stands. The new position must hold some $ASSET at `slot0`
 *  too when the pool has moved in the second, which refuses exactly that.
 *
 *  The endpoint rule is the fork tier's (BaseForge): no endpoint and none configured -> skip; an
 *  endpoint configured but missing -> fail. The tokens are the chain's, so LP_TOKEN_ORDER changes
 *  nothing here.
 */
contract BonusRebalanceForkTest is Test {
    uint256 internal constant PINNED_BLOCK = 104_398_800;

    LPStakingVault internal constant VAULT = LPStakingVault(0x7954b91BDAFfBf8A3b73c2E9b3a065C352DA7Ad5);
    BonusEscrow internal constant ESCROW = BonusEscrow(0xb63E4D7BdE61A815B561C0f79312942FD5C1E593);
    V3BonusVault internal constant BONUS_VAULT = V3BonusVault(0x915699FED7e87d7Ce190C7BF6acFF4C525f46a2d);
    LPTimelock internal constant TIMELOCK = LPTimelock(payable(0x885d4bb17a32f47ACDD4F308c2BF16898A3686b9));
    address internal constant TIMELOCK_SAFE = 0x7AFC42481f54B6053416E4A54A867f27c3385381;
    IUniswapV3Pool internal constant POOL = IUniswapV3Pool(0x9A66A08b34c62d5b32Eb96Ca5FF47A741503783c);
    INonfungiblePositionManager internal constant NPM =
        INonfungiblePositionManager(0x655C406EBFa14EE2006250925e54ec43AD184f8B);

    uint256 internal constant ESCROW_ID = 93203;
    uint256 internal constant LP_ID = 93168;
    /// @dev The largest live ApeBond record: its rebalance into $ASSET only swaps about half of it.
    uint256 internal constant LARGE_ESCROW_ID = 93047;
    int24 internal constant SPACING = 60;
    /// @dev The campaign band: 6,932 ticks each side of the price.
    int24 internal constant HALF_BAND = 6932;
    uint256 internal constant Q96 = 1 << 96;

    /// @dev Every escrow reservation of the block (93177 is forfeited), every LP record of the bonus vault.
    uint256[5] internal escrowIds = [uint256(92985), 93028, 93047, 93203, 93177];
    uint256[6] internal lpIds = [uint256(93059), 93060, 93061, 93063, 93168, 93225];

    IERC20 internal usdc;
    IERC20 internal asset;
    ISwapRouter02 internal router;
    address internal market;

    struct Try {
        bool ok;
        bytes err;
        uint256 kept;
        uint256 newId;
        uint256 usdcBack;
        uint256 assetBack;
        IBonusEscrowHooks.Snapshot position;
        int24 tickAfter;
    }

    /// @dev The holder's move in the second of a jump: the sale of the swap leg and the range it fits.
    struct OwnSale {
        SwapParams sale;
        int24 lower;
        int24 upper;
    }

    /// @dev One re-centre, tried again every minute.
    struct Plan {
        uint256 id;
        uint256 before;
        int24 lower;
        int24 upper;
        SwapParams swap;
        bytes4 expected;
        bytes4 last;
        bool refused;
    }

    function setUp() public {
        string memory url = vm.envOr("AVALANCHE_RPC_URL", string(""));
        if (bytes(url).length == 0) {
            if (vm.envOr("LP_FORK_RPC_REQUIRED", false)) revert("AVALANCHE_RPC_URL unresolved");
            vm.skip(true, "no Avalanche endpoint; set AVALANCHE_RPC_URL or INFURA_API_KEY");
        }
        vm.createSelectFork(url, PINNED_BLOCK);
        assertEq(block.chainid, 43114);
        usdc = IERC20(POOL.token0());
        asset = IERC20(POOL.token1());
        router = ISwapRouter02(address(VAULT.swapRouter()));
        assertEq(address(ESCROW.bonusToken()), address(asset));
        assertEq(BONUS_VAULT.bonusToken(), address(asset));

        market = makeAddr("market");
        deal(address(usdc), market, 1_000_000e6);
        deal(address(asset), market, 5_000_000e18);
        vm.startPrank(market);
        usdc.approve(address(router), type(uint256).max);
        asset.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    // ──────────────────────── The upgrade ──────────────────────

    /// @dev The sums prove that the two id lists are complete: nothing owed is left out.
    function test_Upgrade_EveryReservationIsEqualToTheWei() public {
        console2.log("=== UPGRADE, fork block", block.number);
        bytes32 before = _book("before");
        _upgrade();
        assertEq(_book("after "), before, "every field of every record");
    }

    function _upgrade() internal {
        address[] memory targets = new address[](2);
        (targets[0], targets[1]) = (address(ESCROW), address(BONUS_VAULT));
        bytes[] memory calls = new bytes[](2);
        address escrowImpl = address(new BonusEscrow(ESCROW.bonusToken(), address(VAULT)));
        address bonusImpl = address(new V3BonusVault());
        calls[0] = abi.encodeCall(ESCROW.upgradeToAndCall, (escrowImpl, ""));
        calls[1] = abi.encodeCall(BONUS_VAULT.upgradeToAndCall, (bonusImpl, ""));
        uint256[] memory values = new uint256[](2);
        uint256 delay = TIMELOCK.getMinDelay();
        vm.prank(TIMELOCK_SAFE);
        TIMELOCK.scheduleBatch(targets, values, calls, bytes32(0), bytes32(0), delay);
        _pass(delay);
        vm.prank(TIMELOCK_SAFE);
        TIMELOCK.executeBatch(targets, values, calls, bytes32(0), bytes32(0));
        assertEq(BONUS_VAULT.MIN_SHARE_BPS(), 4_000, "the new code runs");

        if (VAULT.rebalancePaused()) {
            vm.prank(VAULT.operator());
            VAULT.unpauseRebalance();
        }
    }

    function _book(string memory when) internal view returns (bytes32 state) {
        uint256 sum;
        for (uint256 i = 0; i < escrowIds.length; ++i) {
            uint256 id = escrowIds[i];
            (address who, uint256 amount, uint64 unlockAt, bool claimed, bool forfeited) = ESCROW.reservationOf(id);
            console2.log(string.concat(when, " | BonusEscrow #", vm.toString(id), " | wei:"), amount);
            state = keccak256(abi.encode(state, who, amount, unlockAt, claimed, forfeited));
            sum += amount;
            assertEq(forfeited, id == 93177, "only 93177 is forfeited");
        }
        console2.log(string.concat(when, " | BonusEscrow totalReserved | wei:"), ESCROW.totalReserved());
        assertEq(ESCROW.totalReserved(), sum, "the escrow list is complete");
        state = keccak256(abi.encode(state, _lpBook(when), ESCROW.adapter(), BONUS_VAULT.vault()));
    }

    function _lpBook(string memory when) internal view returns (bytes32 state) {
        uint256 sum;
        for (uint256 i = 0; i < lpIds.length; ++i) {
            uint256 id = lpIds[i];
            (address who, uint256 amount, uint64 unlockAt, bool claimed, bool forfeited) = BONUS_VAULT.lpReservation(id);
            console2.log(string.concat(when, " | V3BonusVault #", vm.toString(id), " | wei:"), amount);
            state = keccak256(abi.encode(state, who, amount, unlockAt, claimed, forfeited, BONUS_VAULT.lpSettled(id)));
            sum += amount;
            assertFalse(claimed || forfeited, "live");
        }
        console2.log(string.concat(when, " | V3BonusVault totalLpReserved | wei:"), BONUS_VAULT.totalLpReserved());
        console2.log(string.concat(when, " | V3BonusVault totalReserved | wei:"), BONUS_VAULT.totalReserved());
        assertEq(BONUS_VAULT.totalLpReserved(), sum, "the LP list is complete");
        state = keccak256(abi.encode(state, BONUS_VAULT.totalLpReserved(), BONUS_VAULT.totalReserved()));
    }

    // ──────────────────────── Calm market ──────────────────────

    function test_Calm_BonusEscrow() public {
        _calm(ESCROW_ID);
    }

    function test_Calm_V3BonusVault() public {
        _calm(LP_ID);
    }

    function _calm(uint256 id) internal {
        _upgrade();
        uint256 before = _bonus(id);
        console2.log(string.concat("=== CALM MARKET, ", _subject(id), ", bonus (wei):"), before);

        (int24 lower, int24 upper) = _campaignBand();
        Try memory t = _attempt(id, lower, upper, _fitSwap(id, lower, upper));
        console2.log("full re-centre on the campaign band, bonus after (wei):", t.kept);
        assertTrue(t.ok, "a full re-centre passes");
        assertEq(t.kept, before, "to the wei");

        SwapParams memory none;
        int24 tick = _tick();
        t = _attempt(id, _floor(tick) + 600, _floor(tick) + 1_200, none);
        console2.log(string.concat("USDC only, 6 to 11 % under the price: ", _name(t.err)));
        assertEq(t.err, abi.encodeWithSelector(BonusEscrow.BonusTokenShareTooLow.selector, 0, 4_000, false));
        assertEq(_bonus(id), before, "nothing lost");

        // A band that needs less USDC than the position holds: the rest goes back to the wallet.
        IBonusEscrowHooks.Snapshot memory old_ = _position(id);
        t = _attempt(id, _floor(tick - HALF_BAND), _floor(tick + 3_000), none);
        assertTrue(t.ok, "the partial move passes");
        console2.log("part of the tokens back to the wallet, USDC (6 dec), $ASSET (wei):", t.usdcBack, t.assetBack);
        uint256 atCurrent = _byValue(before, old_, t.position, tick);
        uint256 atMean = _byValue(before, old_, t.position, OracleHistory.meanTick(POOL, 1800));
        console2.log("  bonus after (wei), kept:", t.kept, _pct(t.kept, before));
        console2.log("  bonus x value kept / value before (wei):", Math.min(atCurrent, atMean));
        assertLt(t.kept, before, "reduced");
        assertEq(t.kept, Math.min(atCurrent, atMean), "in the proportion of the value");
    }

    // ──────────────────────── After a move of the market ───────

    function test_AfterARise30_BonusEscrow() public {
        _afterAMove(ESCROW_ID, "+30 %", 1.3e18, BonusEscrow.PriceNotSettled.selector);
    }

    function test_AfterARise30_V3BonusVault() public {
        _afterAMove(LP_ID, "+30 %", 1.3e18, BonusEscrow.PriceNotSettled.selector);
    }

    function test_AfterAFall20_BonusEscrow() public {
        _afterAMove(ESCROW_ID, "-20 %", 0.8e18, BonusEscrow.BonusTokenShareTooLow.selector);
    }

    function test_AfterAFall20_V3BonusVault() public {
        _afterAMove(LP_ID, "-20 %", 0.8e18, BonusEscrow.BonusTokenShareTooLow.selector);
    }

    /// @dev One full re-centre, tried every minute and rolled back. The rebalance carries a swap leg, so
    ///      in the first minutes the vault's own TWAP guard answers before the bonus rule; the preview of
    ///      the same move has no such guard and shows the rule alone. The swap leg depends on the current
    ///      price only, so it is fitted once, 40 minutes after the move, when the guard lets it run.
    function _afterAMove(uint256 id, string memory what, uint256 factor, bytes4 expected) internal {
        _upgrade();
        Plan memory p;
        p.id = id;
        p.expected = expected;
        p.before = _bonus(id);
        console2.log(string.concat("=== MARKET ", what, ", full re-centre, ", _subject(id), ", bonus (wei):"), p.before);
        _moveTo(uint160(Math.mulDiv(_sqrtPrice(), 1e9, Math.sqrt(factor))));
        (p.lower, p.upper) = _campaignBand();
        uint256 snap = vm.snapshotState();
        _pass(2400);
        p.swap = _fitSwap(id, p.lower, p.upper);
        IBonusEscrowHooks.Snapshot memory new_ = _attempt(id, p.lower, p.upper, p.swap).position;
        vm.revertToState(snap);

        _pass(60);
        bytes memory reason = _preview(id, new_);
        console2.log(string.concat("minute 1 | preview | ", _name(reason)));
        assertEq(bytes4(reason), expected, "the rule refuses from the first minute");
        for (uint256 minute = 1; minute <= 40; ++minute) {
            if (_minute(p, minute)) return;
            _pass(60);
        }
        fail("no pass in 40 minutes");
    }

    /// @dev One try. Prints the first line of each kind of answer. True when the rebalance passed.
    function _minute(Plan memory p, uint256 minute) internal returns (bool) {
        Try memory t = _attempt(p.id, p.lower, p.upper, p.swap);
        string memory at = string.concat("minute ", vm.toString(minute), " | rebalance | ");
        if (t.ok) {
            console2.log(string.concat(at, "FIRST PASS, kept ", _pct(t.kept, p.before), ", bonus after (wei):"), t.kept);
            assertTrue(p.refused, "refused by the rule before it passed");
            assertGe(t.kept * 100, p.before * 99, "at least 99 %");
            return true;
        }
        assertEq(_bonus(p.id), p.before, "a refusal costs nothing");
        bytes4 selector = bytes4(t.err);
        if (selector == p.expected) {
            p.refused = true;
            if (selector == BonusEscrow.BonusTokenShareTooLow.selector) assertTrue(_atMean(t.err), "at the mean");
        }
        if (selector != p.last) console2.log(string.concat(at, _name(t.err)));
        p.last = selector;
        return false;
    }

    // ──────────────────────── Which current price ─────────────

    /// @dev The fact the rule stands on, read from the real pool. In a quiet second the last second of
    ///      the oracle is the spot tick. In the second of a trade it is the tick BEFORE the first trade,
    ///      whatever follows in that second, and the mean does not move. One second later it is the
    ///      price that was left standing.
    function test_Oracle_TheOpeningTickIsThePriceBeforeTheTradesOfTheSecond() public {
        OracleReader reader = new OracleReader();
        _pass(1);
        int24 before = _tick();
        (int24 mean, int24 opening) = reader.meanAndOpeningTick(address(POOL), 1800);
        assertEq(opening, before, "a quiet second: the spot tick");
        assertEq(mean, OracleHistory.meanTick(POOL, 1800), "the mean is meanTick's");

        _moveBy(1.05e18);
        int24 afterFirst = _tick();
        assertLt(afterFirst, before - 400, "$ASSET rose by 5 %: the tick fell");
        (int24 meanNow, int24 openingNow) = reader.meanAndOpeningTick(address(POOL), 1800);
        assertEq(openingNow, before, "the second of the trade: the tick before it");
        assertEq(meanNow, mean, "and the mean has not moved");

        _moveBy(0.8e18);
        assertGt(_tick(), before + 1_000, "a second trade, the other way");
        (, openingNow) = reader.meanAndOpeningTick(address(POOL), 1800);
        assertEq(openingNow, before, "a second trade of the same second changes nothing");
        console2.log("=== ORACLE | tick before the trades, slot0 after two trades of one second:");
        console2.log("    ", vm.toString(before), vm.toString(_tick()));

        _pass(1);
        (, openingNow) = reader.meanAndOpeningTick(address(POOL), 1800);
        assertEq(openingNow, _tick(), "the next second: the price that was left");
    }

    /// @dev The case that was refused in a calm market, on the live record it hit: all of #93047 into
    ///      $ASSET over the price. Its swap leg moves the pool by hundreds of ticks; read at `slot0` the
    ///      value result stands over 1 % of the bonus above the mean's, which is what {PriceNotSettled}
    ///      refuses, on every try. Read before the swap the two prices agree, and the rebalance leaves
    ///      what its preview announced: the bonus less the value the swap cost.
    function test_OwnSwap_ALargeSwapLegInACalmMarketGoesThrough() public {
        _upgrade();
        uint256 id = LARGE_ESCROW_ID;
        uint256 before = _bonus(id);
        IBonusEscrowHooks.Snapshot memory old_ = _position(id);
        int24 tick = _tick();
        int24 upper = _floor(tick - 900);
        (uint256 usdcHeld,) = _holdings(old_);
        SwapParams memory swap = SwapParams(true, usdcHeld * 9_999 / 10_000, 0, 0, 0);

        Try memory t = _attempt(id, upper - 6_000, upper, swap);
        int24 mean = OracleHistory.meanTick(POOL, 1800);
        console2.log("=== OWN SWAP, calm market, BonusEscrow #93047 into $ASSET only, bonus (wei):", before);
        console2.log("    tick before, after its own swap, 30-minute mean:");
        console2.log("    ", vm.toString(tick), vm.toString(t.tickAfter), vm.toString(mean));
        assertTrue(t.ok, "the rebalance goes through");
        assertGt(tick - t.tickAfter, 200, "its own swap moved the pool by over 2 %");
        assertGt(
            _byValue(before, old_, t.position, t.tickAfter) - _byValue(before, old_, t.position, mean),
            before / 100,
            "read at slot0 the two results stand over 1 % apart: PriceNotSettled, on every try"
        );
        assertEq(
            t.kept,
            Math.min(_byValue(before, old_, t.position, tick), _byValue(before, old_, t.position, mean)),
            "the smaller value result at the price before the swap and at the mean, to the wei"
        );
        assertEq(_previewed(id, t.position), t.kept, "the preview, asked before the swap, said exactly this");
        assertGe(t.kept * 100, before * 98, "the swap cost under 2 % of the value");
        console2.log("    bonus after (wei), kept:", t.kept, _pct(t.kept, before));
    }

    function test_OwnSwap_ATenTimesLargerPositionAfterASettledRise_BonusEscrow() public {
        _largeAfterASettledMove(ESCROW_ID, "+70 %", 1.7e18);
    }

    function test_OwnSwap_ATenTimesLargerPositionAfterASettledRise_V3BonusVault() public {
        _largeAfterASettledMove(LP_ID, "+70 %", 1.7e18);
    }

    function test_OwnSwap_ATenTimesLargerPositionAfterASettledFall_BonusEscrow() public {
        _largeAfterASettledMove(ESCROW_ID, "-45 %", 0.55e18);
    }

    function test_OwnSwap_ATenTimesLargerPositionAfterASettledFall_V3BonusVault() public {
        _largeAfterASettledMove(LP_ID, "-45 %", 0.55e18);
    }

    /// @dev The measurement of 30 December as a test. The market moved and has stood for 3 hours, so
    ///      the mean is the price. A position ten times its live size is re-centred on the campaign
    ///      band with a fitted swap leg, which moves the pool by many hundreds of ticks. It was refused
    ///      for that swap alone. It goes through, with the bonus its preview announced.
    function _largeAfterASettledMove(uint256 id, string memory what, uint256 factor) internal {
        _upgrade();
        _enlarge(id, 10);
        uint256 before = _bonus(id);
        _moveBy(factor);
        _pass(3 hours);
        (int24 lower, int24 upper) = _campaignBand();
        int24 tick = _tick();
        assertApproxEqAbs(OracleHistory.meanTick(POOL, 1800), tick, 1, "the market has settled");

        IBonusEscrowHooks.Snapshot memory old_ = _position(id);
        Try memory t = _attempt(id, lower, upper, _fitSwap(id, lower, upper));
        console2.log(string.concat("=== OWN SWAP, market ", what, " and 3 hours of quiet, ", _subject(id), " x 10"));
        console2.log("    ticks its own swap moved the pool:", _abs(t.tickAfter - tick));
        assertTrue(t.ok, "the full re-centre goes through");
        assertGt(_abs(t.tickAfter - tick), 300, "its own swap moved the pool by over 3 %");
        assertEq(t.kept, _byValue(before, old_, t.position, tick), "the value result at the settled price, to the wei");
        assertEq(_previewed(id, t.position), t.kept, "the preview, asked before the swap, said exactly this");
        assertGe(t.kept * 100, before * 95, "the swap cost under 5 % of the value");
        console2.log("    bonus after (wei), kept:", t.kept, _pct(t.kept, before));
    }

    function test_SameSecond_APushIsNotSeen_BonusEscrow() public {
        _pushInTheSameSecond(ESCROW_ID);
    }

    function test_SameSecond_APushIsNotSeen_V3BonusVault() public {
        _pushInTheSameSecond(LP_ID);
    }

    /// @dev $ASSET is pushed 26 % down and the holder re-ranges around the pushed price, which is USDC
    ///      only, far under the real price. In the second of the push the rule does not see it: the
    ///      range is refused at the CURRENT price, where it holds no $ASSET. Left standing for a second
    ///      the pushed price is the current one, and the mean refuses, as before.
    function _pushInTheSameSecond(uint256 id) internal {
        _upgrade();
        _pass(1);
        uint256 before = _bonus(id);
        _moveBy(0.74e18);
        int24 pushed = _tick();
        SwapParams memory none;

        Try memory t = _attempt(id, _floor(pushed - 420), _floor(pushed + 420), none);
        console2.log(string.concat("=== PUSH -26 %, ", _subject(id), " | the same second: ", _name(t.err)));
        assertEq(t.err, abi.encodeWithSelector(BonusEscrow.BonusTokenShareTooLow.selector, 0, 4_000, false));

        _pass(1);
        t = _attempt(id, _floor(pushed - 420), _floor(pushed + 420), none);
        console2.log(string.concat("    one second later: ", _name(t.err)));
        assertEq(t.err, abi.encodeWithSelector(BonusEscrow.BonusTokenShareTooLow.selector, 0, 4_000, true));
        assertEq(_bonus(id), before, "nothing lost");
    }

    function test_SameSecond_AfterARealJumpARangeAroundTheEarlierPriceIsRefused_BonusEscrow() public {
        _jumpInTheSameSecond(ESCROW_ID);
    }

    function test_SameSecond_AfterARealJumpARangeAroundTheEarlierPriceIsRefused_LargeBonusEscrow() public {
        _jumpInTheSameSecond(LARGE_ESCROW_ID);
    }

    function test_SameSecond_AfterARealJumpARangeAroundTheEarlierPriceIsRefused_V3BonusVault() public {
        _jumpInTheSameSecond(LP_ID);
    }

    /// @dev The audit's case on the real pool. Another trader's buy lifts $ASSET by 5 % and by 8 %, and
    ///      in the same second the holder sells all the $ASSET of the position into a 1.2 % range around
    ///      the price BEFORE the buy. A second ago, and at the mean, that range held its share; where the
    ///      pool stands it is USDC only under the price. Refused at the current price, nothing lost. (At
    ///      10 % the LP vault's own guard stops the swap leg first.) This is ONE shape of the move and
    ///      not the whole second: see {_ownSaleInTheSecondOfAJump} for what the same second still allows.
    function _jumpInTheSameSecond(uint256 id) internal {
        _upgrade();
        _pass(1);
        uint256 before = _bonus(id);
        int24 lower = _floor(_tick()) - 60;
        uint256 snap = vm.snapshotState();
        for (uint256 factor = 1.05e18; factor <= 1.08e18; factor += 0.03e18) {
            _moveBy(factor);
            (, uint256 assetHeld) = _holdings(_position(id));
            SwapParams memory sellAll = SwapParams(false, assetHeld * 9_999 / 10_000, 0, 0, 0);
            Try memory t = _attempt(id, lower, lower + 120, sellAll);
            console2.log(string.concat("=== JUMP in the same second, ", _subject(id), ": ", _name(t.err)));
            assertEq(t.err, abi.encodeWithSelector(BonusEscrow.BonusTokenShareTooLow.selector, 0, 4_000, false));
            assertEq(_bonus(id), before, "nothing lost");
            vm.revertToState(snap);
            snap = vm.snapshotState();
        }
    }

    function test_SameSecond_AfterARealJumpTheHoldersOwnSaleLeavesUsdcUnderThePrice_BonusEscrow() public {
        _ownSaleInTheSecondOfAJump(ESCROW_ID);
    }

    function test_SameSecond_AfterARealJumpTheHoldersOwnSaleLeavesUsdcUnderThePrice_LargeBonusEscrow() public {
        _ownSaleInTheSecondOfAJump(LARGE_ESCROW_ID);
    }

    function test_SameSecond_AfterARealJumpTheHoldersOwnSaleLeavesUsdcUnderThePrice_V3BonusVault() public {
        _ownSaleInTheSecondOfAJump(LP_ID);
    }

    /// @dev LEFT OPEN by decision of 31 Dec 2026, and pinned here so that it cannot change unseen.
    ///      Another trader's buy lifts $ASSET by 8 %. In the same second the holder sells the $ASSET of
    ///      his position with the swap leg, which brings the pool down by the footprint of that sale, and
    ///      sets the upper price edge of the new range just over the price his own sale left. The range
    ///      reaches down to the price before the buy, so it holds its 40 % there and at the mean; at
    ///      `slot0` it holds a sliver of $ASSET, so the check of the price now passes as well. Once the
    ///      pool is back at the price the buy left, the position is USDC only, under that price by the
    ///      footprint of the holder's own sale (less the tick spacing), with the bonus and no capital of
    ///      his own. One second later the same move is refused. It needs a real jump and a transaction
    ///      in its second, and what it reaches is the state of the open case of 29 Dec: USDC a few
    ///      percent under the price after a rise. 40 % at `slot0` whenever the price rose in the second
    ///      would close it, and would refuse honest re-centres whose own swap buys $ASSET; a closure
    ///      without that cost needs the vault to tell the hooks the price before its own swap.
    function _ownSaleInTheSecondOfAJump(uint256 id) internal {
        _upgrade();
        _pass(1);
        uint256 before = _bonus(id);
        int24 mean = OracleHistory.meanTick(POOL, 1800);
        // Of the tick before the buy and the mean, the lower one is where a range holds less $ASSET.
        int24 reach = _tick() < mean ? _tick() : mean;
        _moveBy(1.08e18);
        uint160 real = _sqrtPrice();
        int24 jumped = _tick();
        OwnSale memory m = _fitOwnSale(id, reach);

        Try memory t = _attempt(id, m.lower, m.upper, m.sale);
        assertTrue(t.ok, "the move goes through in the second of the jump");
        assertGe(t.kept * 100, before * 99, "with the bonus");
        uint256 footprint = uint256(int256(t.tickAfter - jumped));
        uint256 under = uint256(int256(m.lower - jumped));
        assertGt(under, 0, "the range's upper price edge is under the price the buy left");
        assertLe(under, footprint, "by no more than the footprint of the holder's own sale");
        assertGt(under + uint256(int256(SPACING)), footprint, "and by no less than it, the tick spacing aside");

        // One second later the pool's price of a second ago is the price the buy left: refused.
        uint256 snap = vm.snapshotState();
        _pass(1);
        Try memory late = _attempt(id, m.lower, m.upper, m.sale);
        assertEq(late.err, abi.encodeWithSelector(BonusEscrow.BonusTokenShareTooLow.selector, 0, 4_000, false));
        vm.revertToState(snap);

        _ownSaleForReal(id, m, real, t.kept);
        console2.log(
            string.concat("=== OWN SALE in the second of a jump of +8 %, ", _subject(id), " (left open by decision)")
        );
        console2.log("    the holder's own sale moved the pool, ticks:", footprint);
        console2.log("    the position is USDC only, its upper price edge under the price, ticks:", under);
        console2.log("    bonus after (wei), kept:", t.kept, _pct(t.kept, before));
    }

    /// @dev The sale that fits its range: bisection on what the mint leaves over, on trials rolled back.
    function _fitOwnSale(uint256 id, int24 reach) internal returns (OwnSale memory best) {
        (, uint256 assetHeld) = _holdings(_position(id));
        uint256 least = type(uint256).max;
        uint256 low = assetHeld / 3;
        uint256 high = assetHeld * 9_999 / 10_000;
        for (uint256 i = 0; i < 14; ++i) {
            OwnSale memory c;
            c.sale = SwapParams(false, (low + high) / 2, 0, 0, 0);
            (c.lower, c.upper) = _rangeJustOverThePrice(_tickAfter(id, c.sale), reach);
            (bool ok, uint256 left0, uint256 left1) = _trial(id, c.lower, c.upper, c.sale);
            if (ok && left0 + left1 < least) {
                least = left0 + left1;
                best = c;
            }
            // USDC left over: too much $ASSET was sold for the sliver at the top of the range.
            if (!ok || left0 > left1) high = c.sale.amountIn;
            else low = c.sale.amountIn;
        }
    }

    /// @dev The same move for real, and then the market brings the pool back to the price the buy left.
    function _ownSaleForReal(uint256 id, OwnSale memory m, uint160 real, uint256 kept) internal {
        address staker = VAULT.stakerOf(id);
        vm.prank(staker);
        uint256 newId = VAULT.rebalance(id, m.lower, m.upper, m.sale, vm.getBlockTimestamp());
        _moveTo(real);
        (uint256 usdcHeld, uint256 assetLeft) = _holdings(_position(newId));
        assertEq(assetLeft, 0, "USDC only once the pool is back at the price the buy left");
        assertGt(usdcHeld, 0, "and all of it is there");
        assertEq(_bonusOf(newId, _inEscrow(id)), kept, "with the bonus the rebalance left");
    }

    /// @dev A range whose upper price edge (its lower tick) lies just over the price at `spot`, so the
    ///      position holds a sliver of $ASSET there, and which reaches far enough down to hold at least
    ///      41 % $ASSET at `reach`.
    function _rangeJustOverThePrice(int24 spot, int24 reach) internal pure returns (int24 lower, int24 upper) {
        lower = _floor(spot - 1);
        upper = _floor(lower + int24((int256(reach - lower) * 100) / 46));
        if (upper < lower + SPACING) upper = lower + SPACING;
        while (upper > lower + SPACING) {
            (uint256 value, uint256 held) = PositionValue.partsAt(1e18, lower, upper, reach, false);
            if (held * 10_000 >= value * 4_100) break;
            upper -= SPACING;
        }
    }

    /// @dev Where the pool stands after the swap leg of a rebalance of `id`: a trial on the campaign
    ///      band with the two hooks mocked, rolled back. The range does not matter to the swap.
    function _tickAfter(uint256 id, SwapParams memory swap) internal returns (int24 tick) {
        (int24 lower, int24 upper) = _campaignBand();
        bytes memory hook = abi.encodeWithSelector(IBonusEscrowHooks.onRebalance.selector);
        vm.mockCall(address(ESCROW), hook, "");
        vm.mockCall(address(BONUS_VAULT), hook, "");
        address staker = VAULT.stakerOf(id);
        uint256 snap = vm.snapshotState();
        vm.prank(staker);
        VAULT.rebalance(id, lower, upper, swap, vm.getBlockTimestamp());
        tick = _tick();
        vm.revertToState(snap);
        vm.clearMockedCalls();
    }

    // ──────────────────────── Mechanics ────────────────────────

    function _pass(uint256 secs) internal {
        vm.warp(vm.getBlockTimestamp() + secs);
        vm.roll(vm.getBlockNumber() + secs);
    }

    /// @dev Trades until $ASSET costs `factor` (1e18 = unchanged) times what it costs now.
    function _moveBy(uint256 factor) internal {
        _moveTo(uint160(Math.mulDiv(_sqrtPrice(), 1e9, Math.sqrt(factor))));
    }

    /// @dev Anyone may add liquidity to a position: the market makes `id` `times` its size. The bonus
    ///      record does not change.
    function _enlarge(uint256 id, uint256 times) internal {
        (uint256 usdcHeld, uint256 assetHeld) = _holdings(_position(id));
        vm.startPrank(market);
        usdc.approve(address(NPM), type(uint256).max);
        asset.approve(address(NPM), type(uint256).max);
        IIncreaseLiquidity(address(NPM))
            .increaseLiquidity(
                IIncreaseLiquidity.IncreaseLiquidityParams({
                tokenId: id,
                amount0Desired: usdcHeld * (times - 1),
                amount1Desired: assetHeld * (times - 1),
                amount0Min: 0,
                amount1Min: 0,
                deadline: vm.getBlockTimestamp()
            })
            );
        vm.stopPrank();
    }

    /// @dev Trades in the real pool through the real router until the price is `target`.
    function _moveTo(uint160 target) internal {
        bool sellAsset = target > _sqrtPrice();
        IERC20 tokenIn = sellAsset ? asset : usdc;
        ISwapRouter02.ExactInputSingleParams memory params = ISwapRouter02.ExactInputSingleParams({
            tokenIn: address(tokenIn),
            tokenOut: address(sellAsset ? usdc : asset),
            fee: POOL.fee(),
            recipient: market,
            amountIn: tokenIn.balanceOf(market),
            amountOutMinimum: 0,
            sqrtPriceLimitX96: target
        });
        vm.prank(market);
        router.exactInputSingle(params);
        assertEq(_sqrtPrice(), target, "the price is at the target");
    }

    /// @dev The staker's rebalance through the live vault, rolled back.
    function _attempt(uint256 id, int24 lower, int24 upper, SwapParams memory swap) internal returns (Try memory t) {
        address staker = VAULT.stakerOf(id);
        uint256 snap = vm.snapshotState();
        t.usdcBack = usdc.balanceOf(staker);
        t.assetBack = asset.balanceOf(staker);
        vm.prank(staker);
        try VAULT.rebalance(id, lower, upper, swap, vm.getBlockTimestamp()) returns (uint256 newId) {
            t.ok = true;
            t.newId = newId;
            t.kept = _bonusOf(newId, _inEscrow(id));
            t.position = _position(newId);
            t.tickAfter = _tick();
        } catch (bytes memory err) {
            t.err = err;
        }
        t.usdcBack = usdc.balanceOf(staker) - t.usdcBack;
        t.assetBack = asset.balanceOf(staker) - t.assetBack;
        vm.revertToState(snap);
    }

    /// @dev The swap leg that leaves the least refund, by bisection on trials that are rolled back. In the
    ///      trials only the two hooks are mocked; the rebalance that counts meets the real contracts.
    function _fitSwap(uint256 id, int24 lower, int24 upper) internal returns (SwapParams memory best) {
        SwapParams memory trial;
        (bool ok, uint256 left0, uint256 left1) = _trial(id, lower, upper, trial);
        assertTrue(ok, "the trial without a swap runs");
        uint256 least = left0 + left1;
        trial.zeroForOne = left0 > left1;
        uint256 low;
        uint256 high = trial.zeroForOne ? left0 : _inAsset(left1);
        for (uint256 i = 0; i < 30 && high > low + 1; ++i) {
            trial.amountIn = (low + high) / 2;
            (ok, left0, left1) = _trial(id, lower, upper, trial);
            if (ok && left0 + left1 < least) {
                least = left0 + left1;
                best = SwapParams(trial.zeroForOne, trial.amountIn, 0, 0, 0);
            }
            if (ok && (trial.zeroForOne ? left0 > left1 : left1 > left0)) low = trial.amountIn;
            else high = trial.amountIn;
        }
    }

    /// @dev What comes back to the wallet, both parts in USDC (6 decimals).
    function _trial(uint256 id, int24 lower, int24 upper, SwapParams memory swap)
        internal
        returns (bool ok, uint256 left0, uint256 left1)
    {
        uint160 s = _sqrtPrice();
        bytes memory hook = abi.encodeWithSelector(IBonusEscrowHooks.onRebalance.selector);
        vm.mockCall(address(ESCROW), hook, "");
        vm.mockCall(address(BONUS_VAULT), hook, "");
        address staker = VAULT.stakerOf(id);
        uint256 snap = vm.snapshotState();
        (left0, left1) = (usdc.balanceOf(staker), asset.balanceOf(staker));
        vm.prank(staker);
        try VAULT.rebalance(id, lower, upper, swap, vm.getBlockTimestamp()) {
            ok = true;
        } catch {}
        left0 = usdc.balanceOf(staker) - left0;
        left1 = Math.mulDiv(Math.mulDiv(asset.balanceOf(staker) - left1, Q96, s), Q96, s);
        vm.revertToState(snap);
        vm.clearMockedCalls();
    }

    function _preview(uint256 id, IBonusEscrowHooks.Snapshot memory new_) internal view returns (bytes memory reason) {
        bytes memory call_ = _inEscrow(id)
            ? abi.encodeCall(ESCROW.previewRebalance, (id, _position(id), new_))
            : abi.encodeCall(BONUS_VAULT.previewLpRebalance, (id, _position(id), new_));
        bool ok;
        (ok, reason) = (_inEscrow(id) ? address(ESCROW) : address(BONUS_VAULT)).staticcall(call_);
        assertFalse(ok, "the preview refuses");
    }

    /// @dev What the preview answers for the move of `id` into `new_`, asked now.
    function _previewed(uint256 id, IBonusEscrowHooks.Snapshot memory new_) internal view returns (uint256 newAmount) {
        if (_inEscrow(id)) (, newAmount) = ESCROW.previewRebalance(id, _position(id), new_);
        else (, newAmount) = BONUS_VAULT.previewLpRebalance(id, _position(id), new_);
    }

    // ──────────────────────── Reads ────────────────────────────

    function _bonus(uint256 id) internal view returns (uint256) {
        return _bonusOf(id, _inEscrow(id));
    }

    function _inEscrow(uint256 id) internal pure returns (bool) {
        return id == ESCROW_ID || id == LARGE_ESCROW_ID;
    }

    /// @dev The USDC and the $ASSET inside a position at the pool's price now.
    function _holdings(IBonusEscrowHooks.Snapshot memory s)
        internal
        view
        returns (uint256 usdcHeld, uint256 assetHeld)
    {
        return LiquidityAmounts.getAmountsForLiquidity(
            _sqrtPrice(),
            TickMath.getSqrtRatioAtTick(s.tickLower),
            TickMath.getSqrtRatioAtTick(s.tickUpper),
            s.liquidity
        );
    }

    function _abs(int24 x) internal pure returns (uint256) {
        return uint256(int256(x < 0 ? -x : x));
    }

    function _bonusOf(uint256 id, bool inEscrow) internal view returns (uint256 amount) {
        if (inEscrow) (, amount,,,) = ESCROW.reservationOf(id);
        else (, amount,,,) = BONUS_VAULT.lpReservation(id);
    }

    function _position(uint256 id) internal view returns (IBonusEscrowHooks.Snapshot memory s) {
        (,,,,, s.tickLower, s.tickUpper, s.liquidity,,,,) = NPM.positions(id);
    }

    function _byValue(
        uint256 amount,
        IBonusEscrowHooks.Snapshot memory old_,
        IBonusEscrowHooks.Snapshot memory new_,
        int24 tick
    ) internal pure returns (uint256) {
        uint256 vo = PositionValue.valueAt(old_.liquidity, old_.tickLower, old_.tickUpper, tick, false);
        uint256 vn = PositionValue.valueAt(new_.liquidity, new_.tickLower, new_.tickUpper, tick, false);
        return vn >= vo ? amount : Math.mulDiv(amount, vn, vo);
    }

    function _sqrtPrice() internal view returns (uint160 s) {
        (s,,,,,,) = POOL.slot0();
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,,,,) = POOL.slot0();
    }

    function _campaignBand() internal view returns (int24, int24) {
        int24 tick = _tick();
        return (_floor(tick - HALF_BAND), _floor(tick + HALF_BAND) + SPACING);
    }

    function _floor(int24 tick) internal pure returns (int24) {
        int24 r = tick % SPACING;
        return r < 0 ? tick - r - SPACING : tick - r;
    }

    function _inAsset(uint256 usdcAmount) internal view returns (uint256) {
        uint160 s = _sqrtPrice();
        return Math.mulDiv(Math.mulDiv(usdcAmount, s, Q96), s, Q96);
    }

    // ──────────────────────── Logs ─────────────────────────────

    function _subject(uint256 id) internal pure returns (string memory) {
        return string.concat(_inEscrow(id) ? "BonusEscrow #" : "V3BonusVault #", vm.toString(id));
    }

    /// @dev `part / whole` in percent with three decimals, rounded down.
    function _pct(uint256 part, uint256 whole) internal pure returns (string memory) {
        uint256 x = part * 1e5 / whole;
        bytes memory frac = bytes(vm.toString(1000 + x % 1000));
        frac[0] = ".";
        return string.concat(vm.toString(x / 1000), string(frac), " %");
    }

    function _atMean(bytes memory err) internal view returns (bool atMean) {
        (,, atMean) = abi.decode(this.args(err), (uint256, uint256, bool));
    }

    /// @dev External only to slice the selector off with calldata.
    function args(bytes calldata err) external pure returns (bytes memory) {
        return err[4:];
    }

    function _name(bytes memory err) internal view returns (string memory) {
        bytes4 selector = bytes4(err);
        if (selector == BonusEscrow.BonusTokenShareTooLow.selector) {
            (uint256 share, uint256 least, bool atMean) = abi.decode(this.args(err), (uint256, uint256, bool));
            return string.concat(
                "BonusTokenShareTooLow(",
                vm.toString(share),
                ", ",
                vm.toString(least),
                atMean ? ", atMeanPrice=true)" : ", atMeanPrice=false)"
            );
        }
        if (selector == BonusEscrow.PriceNotSettled.selector) {
            (int24 current, int24 mean) = abi.decode(this.args(err), (int24, int24));
            return string.concat("PriceNotSettled(", vm.toString(current), ", ", vm.toString(mean), ")");
        }
        if (selector == TwapGuard.TwapDeviationTooHigh.selector) {
            (int24 spot, int24 twap, int24 most) = abi.decode(this.args(err), (int24, int24, int24));
            return string.concat(
                "the vault's guard, TwapDeviationTooHigh(",
                vm.toString(spot),
                ", ",
                vm.toString(twap),
                ", ",
                vm.toString(most),
                ")"
            );
        }
        return string.concat("another error ", vm.toString(err));
    }
}
