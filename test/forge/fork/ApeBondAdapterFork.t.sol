// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";

import {ApeBondPositionAdapter} from "../../../contracts/lp-staking/ApeBondPositionAdapter.sol";
import {BonusEscrow} from "../../../contracts/lp-staking/BonusEscrow.sol";
import {LPStakingVault} from "../../../contracts/lp-staking/LPStakingVault.sol";
import {LPTimelock} from "../../../contracts/lp-staking/deploy/LPTimelock.sol";
import {INonfungiblePositionManager} from "../../../contracts/lp-staking/interfaces/INonfungiblePositionManager.sol";
import {ISwapRouter02} from "../../../contracts/lp-staking/interfaces/ISwapRouter02.sol";
import {IUniswapV3Pool} from "../../../contracts/lp-staking/interfaces/IUniswapV3Pool.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";
import {TickMath} from "../../../contracts/lp-staking/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @dev ApeBond's PositionForwarder: writes the caller's NFT id into `data` and calls `target`. Open to anyone.
interface IPositionForwarder {
    function forward(address positionManager, address target, uint256 idOffset, bytes calldata data) external;
}

/**
 * @notice The final adapter on the LIVE Avalanche C-Chain stack: deployed beside the live vault and
 *         escrow, configured like the live one plus the fee, and taken over by ONE batch of the live
 *         timelock (scheduled and executed as its Safe, after its real delay), the batch that
 *         `scripts/deploy-apebond.js` writes in the mode `replace-adapter`. Every purchase has the shape of
 *         ApeBond's route: a swap of about half of the input in the real pool, 2.5 % of the input in
 *         USDC to the adapter, the mint on the campaign's band, and `depositFor` through ApeBond's own
 *         live PositionForwarder. ApeBond's router is not in it. USDC is token0, so the $ASSET price
 *         falls as the tick rises. The figures are printed (`-vv`). A local fork, nothing is sent.
 *
 *  THE CORNER (krumbgf's request of 29 Dec 2026). The adapter asks 2.5 % of the position's value, ApeBond
 *  sends 2.5 % of the input. Minutes after a fall the 30-minute mean still stands over the price, and a
 *  large purchase lifts the current one. {_corner} buys at the sizes where the floor is highest: the
 *  purchase that ends at the 30-minute mean, at the vault's 5-minute mean, at the vault's bound, and
 *  four in between. What it found is in {_pinned} and in item 17 of the audit notes.
 *
 *  The endpoint rule is {BonusRebalanceForkTest}'s. The tokens are the chain's, so LP_TOKEN_ORDER
 *  changes nothing here.
 */
contract ApeBondAdapterForkTest is Test {
    uint256 internal constant PINNED_BLOCK = 104_537_600;

    LPStakingVault internal constant VAULT = LPStakingVault(0x7954b91BDAFfBf8A3b73c2E9b3a065C352DA7Ad5);
    BonusEscrow internal constant ESCROW = BonusEscrow(0xb63E4D7BdE61A815B561C0f79312942FD5C1E593);
    ApeBondPositionAdapter internal constant OLD = ApeBondPositionAdapter(0x961D1a3e05238dBC29129bd85103FF5695043549);
    LPTimelock internal constant TIMELOCK = LPTimelock(payable(0x885d4bb17a32f47ACDD4F308c2BF16898A3686b9));
    address internal constant TIMELOCK_SAFE = 0x7AFC42481f54B6053416E4A54A867f27c3385381;
    IUniswapV3Pool internal constant POOL = IUniswapV3Pool(0x9A66A08b34c62d5b32Eb96Ca5FF47A741503783c);
    INonfungiblePositionManager internal constant NPM =
        INonfungiblePositionManager(0x655C406EBFa14EE2006250925e54ec43AD184f8B);
    IPositionForwarder internal constant FORWARDER = IPositionForwarder(0xD18469Ef8E5630263dC36AAe7CE502700cBa06d4);
    address internal constant APEBOND_FEE = 0x3f5bEDD3BAEf93AA4F8aA1891967A8027b82b7F5;
    bytes32 internal constant CAMPAIGN = 0x71a3e7b7af16954bf12c6327955d9c03e76a63190b16ad2625a697d5b0ddd0c4;
    uint256 internal constant FEE_BPS = 250;

    IERC20 internal usdc;
    IERC20 internal asset;
    ISwapRouter02 internal router;
    ApeBondPositionAdapter internal adapter;
    address internal market;
    address internal buyer;

    struct Purchase {
        uint256 tokenId;
        uint256 input;
        uint256 fee;
        uint128 liquidity;
        int24 lower;
        int24 upper;
    }

    /// @dev One cell of the corner grid: the least margins (millionths) under three floors, the input of the
    ///      least one under the contract's floor, the smallest input refused, the purchases that got so far.
    struct Cell {
        int256 two;
        int256 three;
        int256 opening;
        uint256 input;
        uint256 refused;
        uint256 asked;
    }

    function setUp() public {
        string memory url = vm.envOr("AVALANCHE_RPC_URL", string(""));
        if (bytes(url).length == 0) {
            if (vm.envOr("LP_FORK_RPC_REQUIRED", false)) revert("AVALANCHE_RPC_URL unresolved");
            vm.skip(true, "no Avalanche endpoint; set AVALANCHE_RPC_URL or INFURA_API_KEY");
        }
        vm.createSelectFork(url, PINNED_BLOCK);
        usdc = IERC20(POOL.token0());
        asset = IERC20(POOL.token1());
        router = ISwapRouter02(address(VAULT.swapRouter()));
        market = _rich("market");
        buyer = _rich("buyer");
        _replaceAdapter();
    }

    function _rich(string memory name) internal returns (address who) {
        who = makeAddr(name);
        deal(address(usdc), who, 10_000_000e6);
        deal(address(asset), who, 50_000_000e18);
        vm.startPrank(who);
        usdc.approve(address(router), type(uint256).max);
        asset.approve(address(router), type(uint256).max);
        usdc.approve(address(NPM), type(uint256).max);
        asset.approve(address(NPM), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev The steps of `deploy-apebond.js` in the mode `replace-adapter`, in its order.
    function _replaceAdapter() internal {
        adapter = new ApeBondPositionAdapter(
            address(NPM), address(VAULT), address(ESCROW), address(this), OLD.guardian(), OLD.minCliffSeconds(), 1800
        );
        ApeBondPositionAdapter.CampaignConfig memory c;
        (c.enabled, c.downTicks, c.upTicks, c.toleranceTicks, c.bonusCliffSeconds, c.bonusBps, c.minBonusAmount) =
            OLD.campaigns(CAMPAIGN);
        adapter.setSoulZapCaller(address(FORWARDER), true);
        adapter.setCampaignFee(CAMPAIGN, uint16(FEE_BPS), APEBOND_FEE);
        adapter.setCampaign(CAMPAIGN, c);
        adapter.setCampaignCaller(CAMPAIGN, address(FORWARDER), true);
        adapter.transferOwnership(address(TIMELOCK));
        address[] memory t = new address[](4);
        bytes[] memory d = new bytes[](4);
        (t[0], d[0]) = (address(adapter), abi.encodeCall(adapter.acceptOwnership, ()));
        (t[1], d[1]) = (address(VAULT), abi.encodeCall(VAULT.setStakeOperator, (address(adapter), true)));
        (t[2], d[2]) = (address(VAULT), abi.encodeCall(VAULT.setStakeOperator, (address(OLD), false)));
        (t[3], d[3]) = (address(ESCROW), abi.encodeCall(ESCROW.setAdapter, (address(adapter))));
        uint256 delay = TIMELOCK.getMinDelay();
        vm.prank(TIMELOCK_SAFE);
        TIMELOCK.scheduleBatch(t, new uint256[](4), d, bytes32(0), bytes32(0), delay);
        _pass(delay);
        vm.prank(TIMELOCK_SAFE);
        TIMELOCK.executeBatch(t, new uint256[](4), d, bytes32(0), bytes32(0));
    }

    // ──────────────────────── The replacement ──────────────────

    function test_Replacement_TheLiveTimelockSwitchesTheAdapterInOneBatch() public view {
        assertEq(adapter.owner(), address(TIMELOCK), "the timelock accepted the new adapter");
        assertEq(adapter.pendingOwner(), address(0), "nothing pending");
        assertEq(ESCROW.adapter(), address(adapter), "the escrow takes its reservations");
        assertTrue(VAULT.isStakeOperator(address(adapter)), "the vault takes its deposits");
        assertFalse(VAULT.isStakeOperator(address(OLD)), "and no longer the old one's");
        (uint16 bps, address receiver) = adapter.campaignFees(CAMPAIGN);
        assertEq(bps, FEE_BPS, "2.5 %");
        assertEq(receiver, APEBOND_FEE, "to ApeBond");
        assertEq(uint256(adapter.SHARE_WINDOW()), uint256(ESCROW.VALUATION_WINDOW()), "the live escrow's window");
        assertEq(adapter.MIN_SHARE_BPS(), ESCROW.MIN_SHARE_BPS(), "the live escrow's share");
    }

    // ──────────────────────── The four real purchases ──────────

    /// @dev The fees of #92985, #93028, #93047 and #93203 to the unit, each 2.5 % of its input, with the
    ///      swap share of #93203 (795.37161 of the 1,579.50 USDC left after the fee).
    function test_RealPurchases_PassAndForwardExactlyTheFeeSent() public {
        uint256[4] memory fees = [uint256(125_000), 125_000, 56_164_384, 40_500_000];
        for (uint256 i = 0; i < fees.length; ++i) {
            Purchase memory p = _buyWithInput(fees[i] * 40, fees[i]);
            uint256 received = usdc.balanceOf(APEBOND_FEE);
            uint256 required = _required(p);
            (bool ok, bytes memory err) = _deposit(p, address(adapter), p.fee);
            assertTrue(ok, _name(err));
            assertEq(usdc.balanceOf(APEBOND_FEE) - received, fees[i], "ApeBond received exactly the fee sent");
            assertEq(usdc.balanceOf(address(adapter)), 0, "the adapter keeps nothing");
            assertEq(VAULT.stakerOf(p.tokenId), buyer, "staked for the buyer");
            (address who, uint256 bonus,,,) = ESCROW.reservationOf(p.tokenId);
            assertEq(who, buyer, "with a bonus");
            console2.log("=== REAL SHAPE | input, fee sent, fee asked (USDC, 6 dec):", p.input, p.fee, required);
            console2.log("    bonus (wei):", bonus);
            _pass(1 hours);
        }
    }

    // ──────────────────────── Without the fee ──────────────────

    /// @dev The transaction of 25 Dec 2026 (#93177): an own position through the open forwarder, no fee.
    function test_NoFee_ADepositRoundApeBondsPageIsRefused() public {
        Purchase memory p = _buyWithInput(3_190_000, 0);
        uint256 reserved = ESCROW.totalReserved();
        (bool ok, bytes memory err) = _deposit(p, address(adapter), 0);
        assertFalse(ok, "refused");
        assertEq(
            err, abi.encodeWithSelector(ApeBondPositionAdapter.FeeBelowRequired.selector, 0, _required(p)), "no fee"
        );
        assertEq(ESCROW.totalReserved(), reserved, "no bonus");
        assertEq(NPM.ownerOf(p.tokenId), buyer, "the whole transaction unwound");
    }

    /// @dev Both sides switch at one moment: today's route (the fee straight to ApeBond) is refused by the
    ///      new adapter, and the old adapter no longer deposits.
    function test_Switch_NeitherTodaysRouteNorTheOldAdapterWorks() public {
        Purchase memory p = _buyWithInput(1_620e6, 40_500_000);
        vm.prank(buyer);
        usdc.transfer(APEBOND_FEE, p.fee);
        (bool ok, bytes memory err) = _deposit(p, address(adapter), 0);
        assertFalse(ok, "the fee did not pass through the adapter");
        assertEq(bytes4(err), ApeBondPositionAdapter.FeeBelowRequired.selector);
        (ok, err) = _deposit(p, address(OLD), 0);
        assertFalse(ok, "the old adapter");
        assertEq(bytes4(err), LPStakingVault.NotZapper.selector, "the vault no longer takes its deposits");
    }

    // ──────────────────────── The corner of the floor ──────────

    function test_Corner_Fall05() public {
        _corner(50);
    }

    function test_Corner_Fall08() public {
        _corner(85);
    }

    function test_Corner_Fall10() public {
        _corner(100);
    }

    function test_Corner_Fall12() public {
        _corner(120);
    }

    function test_Corner_Fall15() public {
        _corner(150);
    }

    function test_Corner_Fall20() public {
        _corner(200);
    }

    function test_Corner_Fall25() public {
        _corner(250);
    }

    function test_Corner_Fall30() public {
        _corner(300);
    }

    /// @dev One fall, the purchases from one minute to twenty after it. Each is a real deposit with
    ///      exactly 2.5 % of its input, and the adapter's answer is compared with the margin computed here.
    function _corner(uint256 permille) internal {
        uint16[8] memory times = [uint16(60), 120, 180, 240, 300, 420, 600, 1200];
        uint256 snap = vm.snapshotState();
        for (uint256 j = 0; j < times.length; ++j) {
            _moveBy(1e18 - permille * 1e15);
            _pass(times[j]);
            Cell memory c = _cell();
            console2.log(
                string.concat(
                    "=== CORNER | fall ",
                    vm.toString(permille),
                    " permille, ",
                    vm.toString(uint256(times[j])),
                    " s ago | purchases that met the floor: ",
                    vm.toString(c.asked)
                )
            );
            console2.log(
                string.concat(
                    "    least margin in ppm: two values ",
                    vm.toString(c.two),
                    ", with the vault's mean ",
                    vm.toString(c.three),
                    ", with the price before the swap ",
                    vm.toString(c.opening)
                )
            );
            console2.log("    at an input of (USDC), smallest input refused (USDC, 0 = none):", c.input, c.refused);
            _pinned(permille, times[j], c);
            vm.revertToState(snap);
            snap = vm.snapshotState();
        }
    }

    /// @dev What the grid found, pinned so that it cannot change unseen.
    ///      WHY A THIRD VALUE: with the 30-minute mean and the current price alone, a purchase with exactly
    ///      2.5 % is refused from a fall of 12 % on, up to four minutes after it.
    ///      WHAT IT LEAVES: refusals only up to three minutes after a fall of 15 % or more, and only for
    ///      purchases above 7,000 USDC. The value at the price before the purchase's own swap
    ///      (`OracleHistory.meanAndOpeningTick`) would leave none: it is printed beside the others.
    function _pinned(uint256 permille, uint256 secs, Cell memory c) internal pure {
        if (c.asked == 0) return; // the vault's bound or the 40 % rule answered every size
        if (permille >= 120 && secs <= 240) assertLt(c.two, 0, "two values refuse an honest purchase");
        else assertGt(c.two, 0, "two values are enough here");
        if (permille < 150 || secs > 180) {
            assertGt(c.three, 0, "three values: every size passes");
        } else if (c.refused > 0) {
            assertGt(c.refused, 7_000, "three values: only large purchases are refused");
        }
        assertGt(c.opening, 25_000, "the price before the swap would never refuse one");
    }

    function _cell() internal returns (Cell memory c) {
        (c.two, c.three, c.opening) = (1e9, 1e9, 1e9);
        (int24 spot, int24 vaultMean,,) = VAULT.previewTwap();
        int24 end = vaultMean - 953;
        int24[7] memory targets;
        (targets[0], targets[1], targets[2]) = (end, vaultMean, OracleHistory.meanTick(POOL, 1800));
        for (int24 i = 1; i <= 4; ++i) {
            targets[uint24(i) + 2] = spot + (end - spot) * i / 5;
        }
        uint256 snap = vm.snapshotState();
        for (uint256 i = 0; i < targets.length; ++i) {
            if (targets[i] < end || targets[i] > spot - 20) continue;
            _one(targets[i], vaultMean, c);
            // The cell's figures live in memory and survive the revert.
            vm.revertToState(snap);
            snap = vm.snapshotState();
        }
    }

    function _one(int24 target, int24 vaultMean, Cell memory c) internal {
        Purchase memory p = _buyUpTo(target);
        (bool ok, bytes memory err) = _deposit(p, address(adapter), p.fee);
        bytes4 why = bytes4(err);
        // The vault's bound and the 40 % rule answer before the fee.
        if (why == ApeBondPositionAdapter.PriceOutsideTwapBounds.selector) return;
        if (why == ApeBondPositionAdapter.BonusTokenShareTooLow.selector) return;
        ++c.asked;
        (int24 mean, int24 opening) = OracleHistory.meanAndOpeningTick(POOL, 1800);
        uint256 two = Math.min(_value(p, mean), _value(p, _tick()));
        int256 three = _margin(p.fee, Math.min(two, _value(p, vaultMean)));
        assertEq(ok, three >= 0, "the adapter answers as computed");
        if (!ok) {
            assertEq(why, ApeBondPositionAdapter.FeeBelowRequired.selector, _name(err));
            if (c.refused == 0 || p.input / 1e6 < c.refused) c.refused = p.input / 1e6;
        }
        c.two = _least(c.two, _margin(p.fee, two));
        c.opening = _least(c.opening, _margin(p.fee, Math.min(two, _value(p, opening))));
        if (three < c.three) (c.three, c.input) = (three, p.input / 1e6);
    }

    // ──────────────────────── The 40 % rule after a fall ───────

    function test_Share_AfterAFallOf10() public {
        _firstPass(100);
    }

    function test_Share_AfterAFallOf15() public {
        _firstPass(150);
    }

    function test_Share_AfterAFallOf20() public {
        _firstPass(200);
    }

    function test_Share_AfterAFallOf30() public {
        _firstPass(300);
    }

    /// @dev An honest purchase of 1,620 USDC on the campaign's band, tried every 30 s after the fall.
    function _firstPass(uint256 permille) internal {
        _moveBy(1e18 - permille * 1e15);
        console2.log(string.concat("=== SHARE | fall ", vm.toString(permille), " permille, 1,620 USDC on the band"));
        bytes4 last;
        _pass(1);
        for (uint256 secs = 1; secs <= 1_801; secs += 30) {
            uint256 snap = vm.snapshotState();
            Purchase memory p = _buyWithInput(1_620e6, 40_500_000);
            (bool ok, bytes memory err) = _deposit(p, address(adapter), p.fee);
            vm.revertToState(snap);
            if (ok) {
                console2.log("    first pass, seconds after the fall:", secs);
                return;
            }
            if (bytes4(err) != last) console2.log(string.concat("    ", vm.toString(secs), " s: ", _name(err)));
            last = bytes4(err);
            _pass(30);
        }
        fail("no pass in 30 minutes");
    }

    // ──────────────────────── The purchase-side case ───────────

    /// @dev krumbgf's case of 28 Dec 2026: $ASSET held 50 % down for five minutes, a band bought around
    ///      that price, and the price let go. The live adapter took it; the new one refuses it whole.
    function test_HeldPrice_ABandBoughtFarUnderTheRealPriceIsRefused() public {
        uint160 real = _sqrtPrice();
        _moveBy(0.5e18);
        _pass(301);
        Purchase memory p = _mintOwn(6_000e6, 200_000e18);

        uint256 reserved = ESCROW.totalReserved();
        uint256 received = usdc.balanceOf(APEBOND_FEE);
        (bool ok, bytes memory err) = _deposit(p, address(adapter), 1_000e6);
        console2.log(string.concat("=== HELD 50 % DOWN FOR 5 MINUTES | the new adapter: ", _name(err)));
        assertFalse(ok, "refused");
        assertEq(bytes4(err), ApeBondPositionAdapter.BonusTokenShareTooLow.selector, "by the 40 % rule");
        (,, bool atMean) = abi.decode(this.args(err), (uint256, uint256, bool));
        assertTrue(atMean, "at the 30-minute mean");
        assertEq(ESCROW.totalReserved(), reserved, "no bonus");
        assertEq(usdc.balanceOf(APEBOND_FEE), received, "and no fee taken");

        // The same position through the adapter that is live today.
        vm.startPrank(address(TIMELOCK));
        ESCROW.setAdapter(address(OLD));
        VAULT.setStakeOperator(address(OLD), true);
        vm.stopPrank();
        (ok, err) = _deposit(p, address(OLD), 0);
        assertTrue(ok, "the live adapter accepts it");
        _moveTo(real);
        (uint256 value, uint256 held) = PositionValue.partsAt(p.liquidity, p.lower, p.upper, _tick(), false);
        console2.log(
            "    the live adapter accepts it; back at the real price its $ASSET share (bps):", held * 10_000 / value
        );
        assertLt(held * 10_000 / value, 500, "under 5 % in $ASSET once the price is back");
    }

    // ──────────────────────── Purchases ────────────────────────

    /// @dev Buys until the pool stands at `target`, mints what fits beside it, and takes as the input what
    ///      leaves exactly that much after a fee of 2.5 %: the swap and the mint use all of the net.
    function _buyUpTo(int24 target) internal returns (Purchase memory p) {
        uint256 before = usdc.balanceOf(buyer);
        uint256 got = _swapUsdc(before, TickMath.getSqrtRatioAtTick(target));
        _mint(p, usdc.balanceOf(buyer), got);
        p.input = Math.ceilDiv((before - usdc.balanceOf(buyer)) * 10_000, 10_000 - FEE_BPS);
        p.fee = p.input * FEE_BPS / 10_000;
    }

    /// @dev A purchase of `input` with the fee and the swap share of #93203.
    function _buyWithInput(uint256 input, uint256 fee) internal returns (Purchase memory p) {
        uint256 net = input - fee;
        uint256 swapped = net * 795_371_610 / 1_579_500_000;
        uint256 got = _swapUsdc(swapped, 0);
        _mint(p, net - swapped, got);
        (p.input, p.fee) = (input, fee);
    }

    function _mintOwn(uint256 usdcAmount, uint256 assetAmount) internal returns (Purchase memory p) {
        _mint(p, usdcAmount, assetAmount);
    }

    function _swapUsdc(uint256 amount, uint160 limit) internal returns (uint256) {
        vm.prank(buyer);
        return router.exactInputSingle(
            ISwapRouter02.ExactInputSingleParams(address(usdc), address(asset), 3000, buyer, amount, 0, limit)
        );
    }

    function _mint(Purchase memory p, uint256 usdcAmount, uint256 assetAmount) internal {
        (p.lower, p.upper,) = adapter.campaignRange(CAMPAIGN);
        INonfungiblePositionManager.MintParams memory m = INonfungiblePositionManager.MintParams({
            token0: address(usdc),
            token1: address(asset),
            fee: 3000,
            tickLower: p.lower,
            tickUpper: p.upper,
            amount0Desired: usdcAmount,
            amount1Desired: assetAmount,
            amount0Min: 0,
            amount1Min: 0,
            recipient: buyer,
            deadline: vm.getBlockTimestamp()
        });
        vm.prank(buyer);
        (p.tokenId, p.liquidity,,) = NPM.mint(m);
    }

    /// @dev The rest of the route in one call, so a refusal takes all of it back.
    function _deposit(Purchase memory p, address to, uint256 fee) internal returns (bool ok, bytes memory err) {
        try this.route(p.tokenId, to, fee) {
            ok = true;
        } catch (bytes memory reason) {
            err = reason;
        }
    }

    function route(uint256 tokenId, address to, uint256 fee) external {
        vm.startPrank(buyer);
        if (fee > 0) usdc.transfer(to, fee);
        NPM.transferFrom(buyer, address(FORWARDER), tokenId);
        FORWARDER.forward(address(NPM), to, 4, abi.encodeCall(adapter.depositFor, (0, CAMPAIGN, buyer)));
        vm.stopPrank();
    }

    // ──────────────────────── Figures ──────────────────────────

    /// @dev What the adapter asks for `p` now: 2.5 % of the lowest of the three values.
    function _required(Purchase memory p) internal view returns (uint256) {
        (, int24 vaultMean,,) = VAULT.previewTwap();
        uint256 two = Math.min(_value(p, OracleHistory.meanTick(POOL, 1800)), _value(p, _tick()));
        return Math.min(two, _value(p, vaultMean)) * FEE_BPS / 10_000;
    }

    function _value(Purchase memory p, int24 tick) internal pure returns (uint256) {
        return PositionValue.valueAt(p.liquidity, p.lower, p.upper, tick, true);
    }

    /// @dev By how much the fee sent is above the fee asked, in millionths; negative = refused.
    function _margin(uint256 fee, uint256 value) internal pure returns (int256) {
        uint256 asked = value * FEE_BPS / 10_000;
        return fee >= asked ? int256((fee - asked) * 1e6 / asked) : -int256(Math.ceilDiv((asked - fee) * 1e6, asked));
    }

    function _least(int256 a, int256 b) internal pure returns (int256) {
        return a < b ? a : b;
    }

    /// @dev External only to slice the selector off with calldata.
    function args(bytes calldata err) external pure returns (bytes memory) {
        return err[4:];
    }

    function _name(bytes memory err) internal view returns (string memory) {
        bytes4 selector = bytes4(err);
        if (selector == ApeBondPositionAdapter.BonusTokenShareTooLow.selector) {
            (uint256 share,, bool atMean) = abi.decode(this.args(err), (uint256, uint256, bool));
            return string.concat(
                "BonusTokenShareTooLow(",
                vm.toString(share),
                ", 4000, ",
                atMean ? "at the mean)" : "at the current price)"
            );
        }
        if (selector == ApeBondPositionAdapter.PriceOutsideTwapBounds.selector) {
            (int24 spot, int24 mean,) = abi.decode(this.args(err), (int24, int24, int24));
            return string.concat("PriceOutsideTwapBounds(", vm.toString(spot), ", ", vm.toString(mean), ", 953)");
        }
        if (selector == ApeBondPositionAdapter.FeeBelowRequired.selector) {
            (uint256 paid, uint256 asked) = abi.decode(this.args(err), (uint256, uint256));
            return string.concat("FeeBelowRequired(", vm.toString(paid), ", ", vm.toString(asked), ")");
        }
        return string.concat("another error ", vm.toString(err));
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

    function _moveTo(uint160 target) internal {
        bool sell = target > _sqrtPrice();
        (IERC20 tokenIn, IERC20 tokenOut) = sell ? (asset, usdc) : (usdc, asset);
        ISwapRouter02.ExactInputSingleParams memory m = ISwapRouter02.ExactInputSingleParams(
            address(tokenIn), address(tokenOut), 3000, market, tokenIn.balanceOf(market), 0, target
        );
        vm.prank(market);
        router.exactInputSingle(m);
        assertEq(_sqrtPrice(), target, "the price is at the target");
    }

    function _sqrtPrice() internal view returns (uint160 s) {
        (s,,,,,,) = POOL.slot0();
    }

    function _tick() internal view returns (int24 tick) {
        (, tick,,,,,) = POOL.slot0();
    }
}
