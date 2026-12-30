// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StakingV3Harness} from "../utils/StakingV3Harness.sol";
import {V3BonusVault} from "../../../contracts/staking-v3/V3BonusVault.sol";
import {V3BonusVaultParent} from "../utils/V3BonusVaultParent.sol";
import {V3BonusVaultAt5b1174c} from "../utils/V3BonusVaultAt5b1174c.sol";
import {LPProxy} from "../../../contracts/lp-staking/deploy/LPProxy.sol";
import {IBonusEscrowHooks} from "../../../contracts/lp-staking/interfaces/IBonusEscrowHooks.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {PositionValue} from "../../../contracts/lp-staking/libraries/PositionValue.sol";
import {IWeightedStakingPoolV3Bonus} from "../../../contracts/staking-v3/interfaces/IStakingV3.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {VmSafe} from "forge-std/Vm.sol";

/**
 * @notice {V3BonusVault} as a book: every gate (who may reserve, report, fund, recover), every
 *         boundary (`now < unlockAt`, `balance >= amount`, `balance > totalReserved`) and the
 *         rebalance rule (the 40 % share, the value, the refusal), with hand-built snapshots valued at
 *         the math rung's current and mean ticks.
 *
 *  The book under test has `carol` as its migrator and `poolStub` as its pool, so both callers are
 *  plain pranks; its vault is the real math-rung vault, whose Uniswap pool the rule reads.
 *  `poolStub` carries a one-byte STOP code, so the book's `creditBonus` call to it (every
 *  {V3BonusVault-reserve}, 2026-12-10) succeeds without a pool behind it.
 */
contract V3BonusVaultTest is StakingV3Harness {
    V3BonusVault internal book;
    address internal poolStub;

    uint256 internal constant BONUS = 100e18;
    uint64 internal constant UNLOCK = 1_000_000;
    uint256 internal constant ID1 = 101;
    uint256 internal constant ID2 = 102;
    uint256 internal constant ID3 = 103;
    uint128 internal constant L = 1e20;

    function setUp() public {
        _deployStakingV3();
        poolStub = makeAddr("poolStub");
        book = _deployBonusVault(address(asset), carol, poolStub, address(mathVault));
        vm.etch(poolStub, hex"00");
        vm.warp(1);
        asset.approve(address(book), type(uint256).max);
    }

    function _snap(uint128 liquidity) internal view returns (IBonusEscrowHooks.Snapshot memory) {
        (int24 lower, int24 upper) = _band(START_LOWER, START_UPPER);
        return IBonusEscrowHooks.Snapshot({tickLower: lower, tickUpper: upper, liquidity: liquidity});
    }

    function _value(uint128 liquidity) internal view returns (uint256) {
        (int24 lower, int24 upper) = _band(START_LOWER, START_UPPER);
        return PositionValue.valueAt(liquidity, lower, upper, _tk(PRICE_TICK), _assetIsToken0());
    }

    // Ranges and ticks below are written relative to PRICE_TICK, for $ASSET as token0.

    function _at(int24 lower, int24 upper, uint128 liquidity)
        internal
        view
        returns (IBonusEscrowHooks.Snapshot memory s)
    {
        (s.tickLower, s.tickUpper) = _band(PRICE_TICK + lower, PRICE_TICK + upper);
        s.liquidity = liquidity;
    }

    function _setPrices(int24 current, int24 mean) internal {
        mathPool.setTicks(_tk(PRICE_TICK + current), _tk(PRICE_TICK + mean));
    }

    /// @dev A trade of the current second has moved `slot0`: the pool stood at `opening` before it.
    function _setOpening(int24 opening) internal {
        mathPool.setOpeningTick(_tk(PRICE_TICK + opening));
    }

    function _shareAt(IBonusEscrowHooks.Snapshot memory s, int24 at) internal view returns (uint256) {
        (uint256 value, uint256 held) =
            PositionValue.partsAt(s.liquidity, s.tickLower, s.tickUpper, _tk(PRICE_TICK + at), _assetIsToken0());
        return value == 0 ? 0 : held * 10_000 / value;
    }

    /// @dev What the value leaves of `amount` on a move from `_snap(L)` to `newer`, at one price.
    function _byValue(uint256 amount, IBonusEscrowHooks.Snapshot memory newer, int24 at)
        internal
        view
        returns (uint256)
    {
        IBonusEscrowHooks.Snapshot memory older = _snap(L);
        int24 tick = _tk(PRICE_TICK + at);
        uint256 vo = PositionValue.valueAt(older.liquidity, older.tickLower, older.tickUpper, tick, _assetIsToken0());
        uint256 vn = PositionValue.valueAt(newer.liquidity, newer.tickLower, newer.tickUpper, tick, _assetIsToken0());
        return vn >= vo ? amount : Math.mulDiv(amount, vn, vo);
    }

    function _tooLow(uint256 share, bool atMean) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(V3BonusVault.BonusTokenShareTooLow.selector, share, 4_000, atMean);
    }

    function _notSettled(int24 current, int24 mean) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            V3BonusVault.PriceNotSettled.selector, _tk(PRICE_TICK + current), _tk(PRICE_TICK + mean)
        );
    }

    /// @dev The move of ID1 from `_snap(L)` and its preview are both refused with `reason`, and the
    ///      record, both totals and the user's list stay as they were.
    function _assertRefused(IBonusEscrowHooks.Snapshot memory newer, bytes memory reason) internal {
        bytes32 before = _bookState();
        vm.expectRevert(reason);
        book.previewLpRebalance(ID1, _snap(L), newer);
        vm.prank(address(mathVault));
        vm.expectRevert(reason);
        book.onRebalance(ID1, ID2, _snap(L), newer);
        assertEq(_bookState(), before, "nothing changed");
    }

    /// @dev Moves ID1 to ID2: the preview answers exactly what the hook then does.
    function _assertMoves(IBonusEscrowHooks.Snapshot memory older, IBonusEscrowHooks.Snapshot memory newer)
        internal
        returns (uint256 moved)
    {
        (, uint256 recorded,,,) = book.lpReservation(ID1);
        (uint256 amount, uint256 newAmount) = book.previewLpRebalance(ID1, older, newer);
        assertEq(amount, recorded, "the recorded amount");
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, older, newer);
        (, moved,,,) = book.lpReservation(ID2);
        assertEq(moved, newAmount, "exactly the previewed amount");
        assertEq(book.totalLpReserved(), moved, "and that is what is owed");
    }

    function _assertPreview(uint256 id, IBonusEscrowHooks.Snapshot memory newer, uint256 amount, uint256 newAmount)
        internal
        view
    {
        (uint256 a, uint256 n) = book.previewLpRebalance(id, _snap(L), newer);
        assertEq(a, amount, "the recorded amount");
        assertEq(n, newAmount, "what a rebalance would leave");
    }

    function _bookState() internal view returns (bytes32) {
        return keccak256(
            abi.encode(_record(ID1), _record(ID2), book.totalReserved(), book.totalLpReserved(), book.lpTokensOf(alice))
        );
    }

    function _record(uint256 id) internal view returns (bytes32) {
        (address user, uint256 amount, uint64 unlockAt, bool claimed, bool forfeited) = book.lpReservation(id);
        return keccak256(abi.encode(user, amount, unlockAt, claimed, forfeited, book.lpSettled(id)));
    }

    function _reserveLp(uint256 id, address user, uint256 amount) internal {
        vm.prank(carol);
        book.reserveLp(id, user, amount, UNLOCK);
    }

    /// @dev The math vault reports `user` as the staker of `id` (the book's LP records pay only
    ///      while the vault holds the position for their user, or once settled).
    function _holdFor(uint256 id, address user) internal {
        vm.mockCall(address(mathVault), abi.encodeCall(mathVault.stakerOf, (id)), abi.encode(user));
    }

    /// @dev The math vault reports that its fail-open `onUnstake` to the listener was first missed
    ///      for `id` at `at` (`listenerMissedAt`, review closure 2026-11-10).
    function _missedAt(uint256 id, uint64 at) internal {
        vm.mockCall(address(mathVault), abi.encodeCall(mathVault.listenerMissedAt, (id)), abi.encode(at));
    }

    function _reserve(address user, uint256 amount) internal {
        vm.prank(carol);
        book.reserve(user, amount, UNLOCK, 3);
    }

    // ──────────────────────── Initialization ───────────────────

    function test_Initialize_RecordsEverythingAndAnnouncesIt() public view {
        assertEq(book.bonusToken(), address(asset));
        assertEq(book.migrator(), carol);
        assertEq(book.pool(), poolStub);
        assertEq(book.vault(), address(mathVault));
        assertEq(book.owner(), address(this));
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
    }

    /// @dev No cap since 2026-11-12: the initializer takes none and announces none (the retired
    ///      `MaxTotalReservedSet` is never emitted), and the cap's getter and setter are gone.
    function test_Initialize_HasNoCapAndTheCapSurfaceIsGone() public {
        V3BonusVault impl = new V3BonusVault();
        vm.recordLogs();
        V3BonusVault b = V3BonusVault(
            address(
                new LPProxy(
                    address(impl),
                    abi.encodeCall(
                        V3BonusVault.initialize, (address(this), address(asset), carol, poolStub, address(0))
                    )
                )
            )
        );
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != V3BonusVault.MaxTotalReservedSet.selector, "no cap is announced");
        }
        (bool okGet,) = address(b).staticcall(abi.encodeWithSignature("maxTotalReserved()"));
        assertFalse(okGet, "maxTotalReserved() is gone");
        (bool okSet,) = address(b).call(abi.encodeWithSignature("setMaxTotalReserved(uint256)", 1));
        assertFalse(okSet, "setMaxTotalReserved is gone");
        (bool okOldInit,) = address(new V3BonusVault())
            .call(
                abi.encodeWithSignature(
                    "initialize(address,address,address,address,address,uint256)",
                    address(this),
                    address(asset),
                    carol,
                    poolStub,
                    address(0),
                    1
                )
            );
        assertFalse(okOldInit, "the six-argument initializer is gone");
    }

    function test_Initialize_RejectsZeroTokenOrPool() public {
        V3BonusVault impl = new V3BonusVault();
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        new LPProxy(
            address(impl),
            abi.encodeCall(V3BonusVault.initialize, (address(this), address(0), carol, poolStub, address(0)))
        );
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        new LPProxy(
            address(impl),
            abi.encodeCall(V3BonusVault.initialize, (address(this), address(asset), carol, address(0), address(0)))
        );
    }

    function test_Initialize_ImplementationIsLocked() public {
        V3BonusVault impl = new V3BonusVault();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(this), address(asset), carol, poolStub, address(0));
    }

    function test_SetVault_RejectsAVaultWithoutTheBonusToken() public {
        V3BonusVault other = _deployBonusVault(address(overture), carol, poolStub, address(0));
        vm.expectRevert(
            abi.encodeWithSelector(V3BonusVault.BonusTokenNotInPool.selector, address(overture), token0, token1)
        );
        other.setVault(address(mathVault));
    }

    /// @dev The LP vault's Uniswap pool must serve the 30-minute mean now and forever, each half of
    ///      {OracleHistory-requireServes} at its boundary.
    function test_SetVault_RejectsAPoolThatCannotServeTheWindow() public {
        V3BonusVault other = _deployBonusVault(address(asset), carol, poolStub, address(0));
        mathPool.setObservationCardinality(1800);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(1800), 1801));
        other.setVault(address(mathVault));

        mathPool.setObservationCardinality(1801);
        mathPool.setHistorySeconds(1799);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(1800)));
        other.setVault(address(mathVault));

        mathPool.setHistorySeconds(1800);
        other.setVault(address(mathVault));
        assertEq(other.vault(), address(mathVault));
    }

    function test_SetVault_OrientsTheValuation() public {
        _deployFlippedRung();
        V3BonusVault flipped = _deployBonusVault(address(flippedAsset), carol, poolStub, address(0));
        vm.expectEmit(address(flipped));
        emit V3BonusVault.VaultSet(address(0), address(flippedVault));
        flipped.setVault(address(flippedVault));
        assertEq(flipped.vault(), address(flippedVault));
        // The flipped rung is the other token order: a rebalance to a smaller position scales down by
        // the valuation on the $ASSET side of THAT order (token1 by default, token0 under usdc-first).
        vm.prank(carol);
        flipped.reserveLp(ID1, alice, BONUS, UNLOCK);
        (int24 ml, int24 mu) = _band(START_LOWER, START_UPPER);
        (int24 fl, int24 fu) = (-mu, -ml);
        IBonusEscrowHooks.Snapshot memory o = IBonusEscrowHooks.Snapshot({tickLower: fl, tickUpper: fu, liquidity: L});
        IBonusEscrowHooks.Snapshot memory n =
            IBonusEscrowHooks.Snapshot({tickLower: fl, tickUpper: fu, liquidity: L / 4});
        vm.prank(address(flippedVault));
        flipped.onRebalance(ID1, ID2, o, n);
        (, uint256 amount,,,) = flipped.lpReservation(ID2);
        uint256 vo = PositionValue.valueAt(L, fl, fu, -_tk(PRICE_TICK), !_assetIsToken0());
        uint256 vn = PositionValue.valueAt(L / 4, fl, fu, -_tk(PRICE_TICK), !_assetIsToken0());
        assertEq(amount, Math.mulDiv(BONUS, vn, vo));
    }

    function test_Setters_AreOwnerOnlyAndAnnounced() public {
        vm.expectEmit(address(book));
        emit V3BonusVault.MigratorSet(carol, bob);
        book.setMigrator(bob);
        vm.expectEmit(address(book));
        emit V3BonusVault.PoolSet(poolStub, bob);
        book.setPool(bob);
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        book.setPool(address(0));
        book.setVault(address(0));
        assertEq(book.vault(), address(0));

        vm.startPrank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        book.setMigrator(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        book.setPool(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        book.setVault(stranger);
        vm.stopPrank();
    }

    function test_Owner_RenounceDisabledUpgradeOwnerOnly() public {
        vm.expectRevert(V3BonusVault.RenounceDisabled.selector);
        book.renounceOwnership();
        V3BonusVault impl = new V3BonusVault();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        book.upgradeToAndCall(address(impl), "");
        _reserve(alice, BONUS);
        book.upgradeToAndCall(address(impl), "");
        (uint256 amount,) = book.reservedOf(alice);
        assertEq(amount, BONUS, "reservations survive the upgrade");
    }

    // ──────────────────────── reserve / reserveLp ──────────────

    function test_Reserve_OnlyTheMigrator() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotMigrator.selector, stranger, carol));
        book.reserve(alice, BONUS, UNLOCK, 1);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotMigrator.selector, stranger, carol));
        book.reserveLp(ID1, alice, BONUS, UNLOCK);
    }

    function test_Reserve_RejectsZeroUserOrAmount() public {
        vm.startPrank(carol);
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        book.reserve(address(0), BONUS, UNLOCK, 1);
        vm.expectRevert(V3BonusVault.ZeroAmount.selector);
        book.reserve(alice, 0, UNLOCK, 1);
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        book.reserveLp(ID1, address(0), BONUS, UNLOCK);
        vm.expectRevert(V3BonusVault.ZeroAmount.selector);
        book.reserveLp(ID1, alice, 0, UNLOCK);
        vm.stopPrank();
    }

    function test_Reserve_AccumulatesAndTheUnlockOnlyMovesLater() public {
        vm.startPrank(carol);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusReserved(alice, BONUS, UNLOCK, 1);
        book.reserve(alice, BONUS, UNLOCK, 1);
        book.reserve(alice, BONUS, UNLOCK - 10, 3);
        (uint256 amount, uint64 unlockAt) = book.reservedOf(alice);
        assertEq(amount, 2 * BONUS);
        assertEq(unlockAt, UNLOCK, "an earlier unlock never shortens it");
        book.reserve(alice, BONUS, UNLOCK + 10, 2);
        (, unlockAt) = book.reservedOf(alice);
        assertEq(unlockAt, UNLOCK + 10);
        vm.stopPrank();
        assertEq(book.totalReserved(), 3 * BONUS);
    }

    /// @dev Road to Mainnet Staking (2026-12-10): a route reservation is credited into the staking
    ///      pool's rate in the same call (`creditBonus(user, amount)`), fail closed; the LP part
    ///      (`reserveLp`) is never credited.
    function test_Reserve_CreditsTheStakingPool() public {
        vm.expectCall(poolStub, abi.encodeCall(IWeightedStakingPoolV3Bonus.creditBonus, (alice, BONUS)), 1);
        _reserve(alice, BONUS);
        vm.expectCall(poolStub, abi.encodeWithSelector(IWeightedStakingPoolV3Bonus.creditBonus.selector), 0);
        _reserveLp(ID1, alice, BONUS);
    }

    function test_Reserve_ARevertingPoolRevertsTheReservation() public {
        vm.mockCallRevert(
            poolStub, abi.encodeWithSelector(IWeightedStakingPoolV3Bonus.creditBonus.selector), bytes("no credit")
        );
        vm.prank(carol);
        vm.expectRevert(bytes("no credit"));
        book.reserve(alice, BONUS, UNLOCK, 1);
        assertEq(book.totalReserved(), 0);
    }

    function test_ReserveLp_OnePerTokenId() public {
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusReserved(ID1, alice, BONUS, UNLOCK);
        _reserveLp(ID1, alice, BONUS);
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.DuplicateReservation.selector, ID1));
        book.reserveLp(ID1, bob, BONUS, UNLOCK);
        assertEq(book.totalReserved(), BONUS);
    }

    // ──────────────────────── reserveStake (the pool, route 4) ─

    function test_ReserveStake_OnlyThePool() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotPool.selector, stranger, poolStub));
        book.reserveStake(alice, BONUS, UNLOCK);
        vm.prank(carol); // the migrator may not use the pool's path either
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotPool.selector, carol, poolStub));
        book.reserveStake(alice, BONUS, UNLOCK);
        vm.prank(poolStub); // nor may the pool use the migrator's
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotMigrator.selector, poolStub, carol));
        book.reserve(alice, BONUS, UNLOCK, 4);
    }

    function test_ReserveStake_HasTheSemanticsOfReserve() public {
        assertEq(book.ROUTE_STAKE(), 4);
        // The pool credits a direct stake's bonus itself: `reserveStake` never calls back.
        vm.expectCall(poolStub, abi.encodeCall(IWeightedStakingPoolV3Bonus.creditBonus, (alice, BONUS)), 1);
        vm.startPrank(poolStub);
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        book.reserveStake(address(0), BONUS, UNLOCK);
        vm.expectRevert(V3BonusVault.ZeroAmount.selector);
        book.reserveStake(alice, 0, UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusReserved(alice, BONUS, UNLOCK, 4);
        book.reserveStake(alice, BONUS, UNLOCK);
        book.reserveStake(alice, BONUS, UNLOCK - 10);
        vm.stopPrank();
        _reserve(alice, BONUS); // a route bonus adds to the same running amount
        (uint256 amount, uint64 unlockAt) = book.reservedOf(alice);
        assertEq(amount, 3 * BONUS);
        assertEq(unlockAt, UNLOCK, "an earlier unlock never shortens it");
        vm.prank(poolStub);
        book.reserveStake(alice, BONUS, UNLOCK + 10);
        (, unlockAt) = book.reservedOf(alice);
        assertEq(unlockAt, UNLOCK + 10);
        assertEq(book.totalReserved(), 4 * BONUS);
        assertEq(book.totalLpReserved(), 0, "not LP");
    }

    /// @dev No cap (2026-11-12): route bonuses, LP bonuses and new-stake bonuses of any size are
    ///      all recorded, and `totalReserved` grows without a limit.
    function test_NoCap_ReservationsOfAnySizeAreRecorded() public {
        uint256 huge = 1e60;
        vm.prank(carol);
        book.reserve(alice, huge, UNLOCK, 1);
        vm.prank(carol);
        book.reserveLp(ID1, alice, huge, UNLOCK);
        vm.prank(poolStub);
        book.reserveStake(bob, huge, UNLOCK);
        vm.prank(poolStub);
        book.reserveStake(bob, huge, UNLOCK);
        assertEq(book.totalReserved(), 4 * huge);
        assertEq(book.totalLpReserved(), huge);
        (uint256 v3Bob,) = book.reservedOf(bob);
        assertEq(v3Bob, 2 * huge);
    }

    function test_ReserveStake_IsForfeitedByAnEarlyExitAndPaidAtTheEnd() public {
        vm.prank(poolStub);
        book.reserveStake(alice, BONUS, UNLOCK);
        vm.prank(poolStub);
        book.reserveStake(bob, 2 * BONUS, UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusForfeited(alice, BONUS);
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        book.fund(2 * BONUS);
        vm.warp(UNLOCK);
        vm.prank(bob);
        assertEq(book.claimV3(), 2 * BONUS);
    }

    // ──────────────────────── onEarlyExit ──────────────────────

    function test_EarlyExit_OnlyThePool() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotPool.selector, stranger, poolStub));
        book.onEarlyExit(alice);
    }

    /// @dev Decision of 2026-12-10 (replaces the rule of 2026-11-12): leaving the staking pool
    ///      early forfeits the WHOLE v3 reservation (the bonus of the stake) and NO LP reservation:
    ///      the LP part stays with its LP position.
    function test_EarlyExit_ForfeitsTheWholeV3ReservationAndNoLpOne() public {
        _reserve(alice, BONUS);
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, 3 * BONUS);
        _reserveLp(ID3, bob, 5 * BONUS);
        vm.recordLogs();
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].topics[0], V3BonusVault.BonusForfeited.selector);
        (uint256 amount,) = book.reservedOf(alice);
        assertEq(amount, 0);
        (, uint256 lp1,,, bool forfeited1) = book.lpReservation(ID1);
        (, uint256 lp2,,, bool forfeited2) = book.lpReservation(ID2);
        assertEq(lp1, BONUS, "the LP part is kept");
        assertEq(lp2, 3 * BONUS);
        assertFalse(forfeited1);
        assertFalse(forfeited2);
        assertEq(book.totalReserved(), 9 * BONUS, "every LP reservation is left");
        assertEq(book.totalLpReserved(), 9 * BONUS);
    }

    function test_EarlyExit_OnlyAV3PartIsForfeitedAsBefore() public {
        _reserve(alice, BONUS);
        vm.recordLogs();
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one event");
        assertEq(logs[0].topics[0], V3BonusVault.BonusForfeited.selector);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
    }

    function test_EarlyExit_LeavesTheLpPartWithoutAV3Part() public {
        _reserveLp(ID1, alice, BONUS);
        vm.recordLogs();
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        assertEq(vm.getRecordedLogs().length, 0, "nothing to forfeit");
        (,,,, bool forfeited) = book.lpReservation(ID1);
        assertFalse(forfeited);
        assertEq(book.totalReserved(), BONUS);
        assertEq(book.totalLpReserved(), BONUS);
    }

    function test_EarlyExit_IsANoOpWithoutReservationOrAfterTheUnlock() public {
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        vm.warp(UNLOCK);
        vm.recordLogs();
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        assertEq(vm.getRecordedLogs().length, 0, "nothing forfeited at the unlock");
        (uint256 amount,) = book.reservedOf(alice);
        assertEq(amount, BONUS, "at the unlock it is no longer forfeitable");
        (, uint256 lp,,, bool forfeited) = book.lpReservation(ID1);
        assertEq(lp, 2 * BONUS, "nor is the LP part");
        assertFalse(forfeited);
        assertEq(book.totalReserved(), 3 * BONUS);
        assertEq(book.totalLpReserved(), 2 * BONUS);
    }

    /// @dev After an early exit from the staking pool the LP record keeps following its position:
    ///      a re-range moves it, and after the unlock it is paid while the vault holds it.
    function test_EarlyExit_TheLpRecordKeepsFollowingItsPosition() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        assertEq(book.totalReserved(), 2 * BONUS);

        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusMoved(ID1, ID3, alice, 2 * BONUS, 2 * BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID3, _snap(L), _snap(L));
        (address moved, uint256 lp,,,) = book.lpReservation(ID3);
        assertEq(moved, alice);
        assertEq(lp, 2 * BONUS);

        _holdFor(ID3, alice);
        book.fund(2 * BONUS);
        vm.warp(UNLOCK);
        assertEq(book.claimable(alice), 2 * BONUS, "only the LP part: the v3 part was forfeited");
        vm.prank(alice);
        assertEq(book.claim(), 2 * BONUS);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
    }

    /// @dev The reverse stays as it was: an LP unstake before the end forfeits only that LP part,
    ///      and the v3 part still pays at the end.
    function test_LpUnstakeBeforeTheEndForfeitsOnlyTheLpPart() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        vm.recordLogs();
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], V3BonusVault.LpBonusForfeited.selector);
        (uint256 amount,) = book.reservedOf(alice);
        assertEq(amount, BONUS, "the v3 part is kept");
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.prank(alice);
        assertEq(book.claim(), BONUS);
        assertEq(book.totalReserved(), 0);
    }

    // ──────────────────────── onUnstake ────────────────────────

    function test_OnUnstake_OnlyTheVault() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotVault.selector, stranger, address(mathVault)));
        book.onUnstake(ID1);
    }

    function test_OnUnstake_ForfeitsAnActiveReservation() public {
        _reserveLp(ID1, alice, BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        (address user, uint256 amount,,, bool forfeited) = book.lpReservation(ID1);
        assertEq(user, alice);
        assertEq(amount, 0);
        assertTrue(forfeited);
        assertEq(book.totalReserved(), 0);
        // A second report changes nothing.
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        assertEq(book.totalReserved(), 0);
    }

    function test_OnUnstake_UnknownIsANoOpMaturedSettles() public {
        vm.recordLogs();
        vm.prank(address(mathVault));
        book.onUnstake(ID3);
        assertEq(vm.getRecordedLogs().length, 0, "unknown: nothing");
        assertFalse(book.lpSettled(ID3));
        _reserveLp(ID1, alice, BONUS);
        vm.warp(UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusSettled(ID1, alice);
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        assertTrue(book.lpSettled(ID1));
        assertEq(book.totalLpReserved(), BONUS, "a settlement moves no total");
        assertEq(book.claimable(alice), BONUS, "after the unlock an unstake settles it: claimable");
        // A second report does not settle twice.
        vm.recordLogs();
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        assertEq(vm.getRecordedLogs().length, 0, "settled once");
    }

    function test_OnUnstake_AClaimedOrForfeitedRecordIsNeverSettled() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, BONUS);
        vm.prank(address(mathVault));
        book.onUnstake(ID2); // forfeited before the unlock
        _holdFor(ID1, alice);
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.prank(alice);
        book.claim();
        vm.recordLogs();
        vm.startPrank(address(mathVault));
        book.onUnstake(ID1);
        book.onUnstake(ID2);
        book.onRebalance(ID1, ID3, _snap(L), _snap(L));
        vm.stopPrank();
        assertEq(vm.getRecordedLogs().length, 0);
        assertFalse(book.lpSettled(ID1));
        assertFalse(book.lpSettled(ID2));
    }

    // ──────────────────────── onRebalance ──────────────────────

    function test_OnRebalance_OnlyTheVault() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotVault.selector, stranger, address(mathVault)));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L));
    }

    function test_OnRebalance_MovesAndScalesDown() public {
        _reserveLp(ID1, alice, BONUS);
        uint256 expected = Math.mulDiv(BONUS, _value(L / 3), _value(L));
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusMoved(ID1, ID2, alice, BONUS, expected);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L / 3));

        (address oldUser,,,,) = book.lpReservation(ID1);
        assertEq(oldUser, address(0), "the old id is gone");
        (address user, uint256 amount, uint64 unlockAt,, bool forfeited) = book.lpReservation(ID2);
        assertEq(user, alice);
        assertEq(amount, expected);
        assertEq(unlockAt, UNLOCK);
        assertFalse(forfeited);
        assertEq(book.totalReserved(), expected);
        uint256[] memory ids = book.lpTokensOf(alice);
        assertEq(ids.length, 1);
        assertEq(ids[0], ID2, "the list entry is rewritten in place");
    }

    function test_OnRebalance_NeverScalesAboveTheOriginal() public {
        _reserveLp(ID1, alice, BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L * 5));
        (, uint256 amount,,,) = book.lpReservation(ID2);
        assertEq(amount, BONUS);
    }

    function test_OnRebalance_AWorthlessOldPositionForfeits() public {
        _reserveLp(ID1, alice, BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(0), _snap(L));
        (, uint256 amount,,, bool forfeited) = book.lpReservation(ID2);
        assertEq(amount, 0);
        assertTrue(forfeited);
        assertEq(book.totalReserved(), 0);
    }

    function test_OnRebalance_RefusesToOverwriteAReservation() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, bob, BONUS);
        vm.prank(address(mathVault));
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.DuplicateReservation.selector, ID2));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L));
    }

    function test_OnRebalance_UnknownIsANoOpMaturedSettlesUnderTheOldId() public {
        vm.prank(address(mathVault));
        book.onRebalance(ID3, ID2, _snap(L), _snap(L));
        assertFalse(book.lpSettled(ID3));
        _reserveLp(ID1, alice, BONUS);
        vm.warp(UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusSettled(ID1, alice);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(L), _snap(1));
        (, uint256 amount,,,) = book.lpReservation(ID1);
        assertEq(amount, BONUS, "a post-unlock rebalance leaves it under the old id, unscaled");
        (address moved,,,,) = book.lpReservation(ID2);
        assertEq(moved, address(0));
        assertTrue(book.lpSettled(ID1));
        assertEq(book.claimable(alice), BONUS, "settled: pays without the vault");
    }

    // ──────────────────────── onRebalance: the share, 40 % in ASSET ─

    /// @dev USDC only, far under the price or right under it: refused at the current price, by the hook
    ///      and by the preview alike, and nothing changes.
    function test_OnRebalance_UsdcOnlyIsRefusedAndNothingIsLost() public {
        assertEq(book.MIN_SHARE_BPS(), 4_000, "40 %");
        assertEq(book.VALUATION_WINDOW(), 1800, "30 minutes");
        _reserveLp(ID1, alice, BONUS);
        _assertRefused(_at(-24_000, -12_000, L * 10), _tooLow(0, false));
        _assertRefused(_at(-700, -513, L * 10), _tooLow(0, false));
        _assertRefused(_at(-120, -1, L * 10), _tooLow(0, false));
        _assertRefused(_snap(0), _tooLow(0, false)); // a new position worth nothing has no share
    }

    /// @dev The edge at the current price: just over 40 % keeps the whole bonus, just under is refused.
    function test_OnRebalance_TheEdgeOfTheShare() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory enough = _at(-1_200, 830, L * 10);
        IBonusEscrowHooks.Snapshot memory short = _at(-1_200, 770, L * 10);
        assertGe(_shareAt(enough, 0), 4_000, "just over 40 %");
        assertLt(_shareAt(short, 0), 4_000, "just under");
        _assertRefused(short, _tooLow(_shareAt(short, 0), false));
        assertEq(_assertMoves(_snap(L), enough), BONUS, "kept in full");
    }

    /// @dev Right after a fall a range around the price holds under 40 % only at the mean: refused with
    ///      `atMeanPrice` true, and once the mean is there the same move keeps everything.
    function test_OnRebalance_UnderTheShareOnlyAtTheMeanWaits() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory around = _at(-1_420, -580, L * 10);
        _setPrices(-1_000, 0);
        assertGe(_shareAt(around, -1_000), 4_000, "enough at the current price");
        _assertRefused(around, _tooLow(_shareAt(around, 0), true));

        _setPrices(-1_000, -1_000);
        assertEq(_assertMoves(_snap(L), around), BONUS, "kept in full");
    }

    /// @dev After a rise, USDC right under the price is all ASSET at the mean: the current price refuses.
    function test_OnRebalance_AfterARiseTheCurrentPriceRefuses() public {
        _reserveLp(ID1, alice, BONUS);
        _setPrices(400, 0);
        IBonusEscrowHooks.Snapshot memory under = _at(100, 380, L * 10);
        assertEq(_shareAt(under, 0), 10_000, "at the mean alone it would pass");
        _assertRefused(under, _tooLow(0, false));
    }

    // ──────────────────────── onRebalance: the mean trails, wait ─

    /// @dev At the mean the move would leave 1.17 % of the bonus less than at the current price: refused
    ///      with both ticks, nothing changes, and once the mean is there the same move goes through.
    function test_OnRebalance_AMeanThatTakesOverOnePercentMoreIsRefusedAndNothingIsLost() public {
        _reserveLp(ID1, alice, BONUS);
        _setPrices(800, 0);
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        uint256 atCurrent = _byValue(BONUS, newer, 800);
        assertGt(atCurrent - _byValue(BONUS, newer, 0), BONUS / 100, "over 1 % of the bonus apart");
        _assertRefused(newer, _notSettled(800, 0));

        _setPrices(800, 800);
        assertEq(_assertMoves(_snap(L), newer), atCurrent, "the wait cost nothing");
    }

    /// @dev The edge, to the wei, on a bonus of 10,000 wei: a difference of exactly 1 % passes with the
    ///      smaller result, one wei more is refused.
    function test_OnRebalance_TheEdgeOfThePriceDifference() public {
        _reserveLp(ID1, alice, 10_000);
        _setPrices(800, 0);
        IBonusEscrowHooks.Snapshot memory exact = _at(-1_000, 5_000, L * 286 / 1_000);
        IBonusEscrowHooks.Snapshot memory over = _at(-1_000, 5_000, L * 289 / 1_000);
        uint256 atMean = _byValue(10_000, exact, 0);
        assertEq(_byValue(10_000, exact, 800) - atMean, 100, "exactly 1 %");
        assertEq(_byValue(10_000, over, 800) - _byValue(10_000, over, 0), 101, "one wei more");
        _assertRefused(over, _notSettled(800, 0));
        assertEq(_assertMoves(_snap(L), exact), atMean, "the smaller of the two");
    }

    /// @dev Less than 1 % apart: no wait, the smaller result, here the mean's.
    function test_OnRebalance_AMeanThatTakesUnderOnePercentMoreCutsToTheSmallerResult() public {
        _reserveLp(ID1, alice, BONUS);
        _setPrices(400, 0);
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        uint256 atMean = _byValue(BONUS, newer, 0);
        assertLt(atMean, _byValue(BONUS, newer, 400), "lower at the mean");
        assertEq(_assertMoves(_snap(L), newer), atMean, "the smaller of the two");
    }

    /// @dev The other way round the current price gives the lower result: the same 1.17 % is no refusal.
    function test_OnRebalance_ALowerResultAtTheCurrentPriceNeverWaits() public {
        _reserveLp(ID1, alice, BONUS);
        _setPrices(0, 800);
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        uint256 atCurrent = _byValue(BONUS, newer, 0);
        assertGt(_byValue(BONUS, newer, 800) - atCurrent, BONUS / 100, "over 1 % apart, the current price lower");
        assertEq(_assertMoves(_snap(L), newer), atCurrent, "the smaller of the two");
    }

    // ──────────────────────── onRebalance: which current price ──

    /// @dev The rebalance's own swap leg moves `slot0` and nothing else: the market stands at its mean.
    ///      Read at `slot0` this move was refused with {PriceNotSettled}, however long the holder
    ///      waited; read at the price the transaction started from it goes through, as previewed.
    function test_OnRebalance_TheRebalancesOwnSwapIsNoMoveOfTheMarket() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        _setPrices(800, 0);
        assertGt(_byValue(BONUS, newer, 800) - _byValue(BONUS, newer, 0), BONUS / 100, "read at slot0: refused");
        _setOpening(0);
        assertEq(_assertMoves(_snap(L), newer), _byValue(BONUS, newer, 0), "the value result at the market");
    }

    /// @dev The share is read there too: a narrow range holds about half in ASSET at the market, and
    ///      under 40 % where the swap leg that bought that half has left `slot0`.
    function test_OnRebalance_TheShareIsReadBeforeTheOwnSwapToo() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory narrow = _at(-420, 420, L * 100);
        _setPrices(360, 0);
        assertLt(_shareAt(narrow, 360), 4_000, "at slot0, after the swap leg, under 40 %");
        assertGe(_shareAt(narrow, 0), 4_000, "at the market it was made for, about half");
        _setOpening(0);
        assertEq(_assertMoves(_snap(L), narrow), BONUS, "kept in full");
    }

    /// @dev The other side: the price rose and stands there, and trades of THIS second (a push, or the
    ///      rebalance's own swap leg) bring `slot0` back onto the mean. The rule still reads the risen price.
    function test_OnRebalance_APushInsideTheSameSecondDoesNotMoveTheCurrentPrice() public {
        _reserveLp(ID1, alice, BONUS);
        _setPrices(0, 0);

        _setOpening(400);
        IBonusEscrowHooks.Snapshot memory under = _at(100, 380, L * 10);
        assertEq(_shareAt(under, 0), 10_000, "at slot0 and at the mean alike it is all ASSET");
        _assertRefused(under, _tooLow(0, false));

        _setOpening(800);
        _assertRefused(_at(-1_000, 5_000, L / 3), _notSettled(800, 0));
    }

    /// @dev A price that is LEFT in the pool is the current price from the next second on.
    function test_OnRebalance_APriceLeftStandingCountsFromTheNextSecond() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        _setPrices(800, 0);
        _setOpening(0);
        _assertPreview(ID1, newer, BONUS, _byValue(BONUS, newer, 0));

        mathPool.followSpot();
        _assertRefused(newer, _notSettled(800, 0));
    }

    // ──────────────────────── onRebalance: and the price now ───

    /// @dev The audit's case (2026-12-30). A real buy lifts the price by 5 % in this second: a thin range
    ///      around the old price holds its share at the tick of a second ago and at the mean, and is
    ///      USDC only under the price that stands now. Refused with a share of zero at the current price;
    ///      the same range in a quiet second keeps everything.
    function test_OnRebalance_AfterAJumpOfThisSecondARangeLeftUnderThePriceIsRefused() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory thin = _at(-60, 60, L * 1_000);
        assertGe(_shareAt(thin, 0), 4_000, "its share at the price of a second ago, and at the mean");
        assertEq(_shareAt(thin, 500), 0, "no ASSET at the price that stands now");
        _setPrices(500, 0);
        _setOpening(0);
        _assertRefused(thin, _tooLow(0, false));

        _setPrices(0, 0);
        mathPool.followSpot();
        assertEq(_assertMoves(_snap(L), thin), BONUS, "a quiet second: kept in full");
    }

    /// @dev Some, and not 40 %: a range that reaches the price now passes with whatever it holds there,
    ///      which keeps a swap leg that fits its range out of this check. The edge is one tick.
    function test_OnRebalance_AfterAJumpARangeThatReachesThePriceNowPasses() public {
        _reserveLp(ID1, alice, BONUS);
        IBonusEscrowHooks.Snapshot memory reaching = _at(-720, 540, L * 100);
        assertGe(_shareAt(reaching, 0), 4_000, "its share at the price of a second ago");
        _setOpening(0);

        _setPrices(540, 0);
        _assertRefused(reaching, _tooLow(0, false));

        _setPrices(539, 0);
        _assertPreview(ID1, reaching, BONUS, BONUS);

        _setPrices(500, 0);
        assertLt(_shareAt(reaching, 500), 4_000, "under 40 % at the price now, and that is enough");
        assertEq(_assertMoves(_snap(L), reaching), BONUS, "kept in full");
    }

    /// @dev `slot0` counts for that one thing only. Wherever it stands, the answer is the one of a quiet
    ///      second at the same opening tick and the same mean, unless the range passes the share at the
    ///      opening tick and holds no ASSET at `slot0`: then it is refused with a share of zero.
    function testFuzz_OnRebalance_Slot0CountsForOneThingOnly(
        int256 slot0Seed,
        int256 openingSeed,
        int256 meanSeed,
        int256 lowerSeed,
        uint256 widthSeed,
        uint128 liquiditySeed
    ) public {
        int24 mean = int24(bound(meanSeed, -3_000, 3_000));
        int24 opening = int24(bound(openingSeed, -3_000, 3_000));
        int24 slot0 = int24(bound(slot0Seed, -30_000, 30_000));
        int24 lower = int24(bound(lowerSeed, -20_000, 20_000));
        IBonusEscrowHooks.Snapshot memory newer =
            _at(lower, lower + int24(int256(bound(widthSeed, 1, 30_000))), uint128(bound(liquiditySeed, 0, 1e30)));
        _reserveLp(ID1, alice, BONUS);
        bytes memory call_ = abi.encodeCall(book.previewLpRebalance, (ID1, _snap(L), newer));

        _setPrices(opening, mean);
        (bool quietOk, bytes memory quiet) = address(book).staticcall(call_);

        _setPrices(slot0, mean);
        _setOpening(opening);
        (bool ok, bytes memory answer) = address(book).staticcall(call_);
        (, uint256 heldNow) = PositionValue.partsAt(
            newer.liquidity, newer.tickLower, newer.tickUpper, _tk(PRICE_TICK + slot0), _assetIsToken0()
        );
        if (slot0 != opening && _shareAt(newer, opening) >= 4_000 && heldNow == 0) {
            assertFalse(ok, "no ASSET where the pool stands");
            assertEq(answer, _tooLow(0, false));
        } else {
            assertEq(ok, quietOk, "passes or is refused alike");
            assertEq(answer, quiet, "with the same amount, or the same error");
        }
    }

    /// @dev The window is the bonus vault's own 30 minutes: the LP vault's operator cannot shorten it.
    function test_OnRebalance_IgnoresTheLpVaultsTwapParameters() public {
        _reserveLp(ID1, alice, BONUS);
        mathPool.setRecentTick(_tk(PRICE_TICK - 1_200), 300); // the 30-minute mean is 200 ticks down
        IBonusEscrowHooks.Snapshot memory newer = _at(-1_000, 5_000, L / 3);
        uint256 atMean = _byValue(BONUS, newer, -200);
        (, uint256 atDefault) = book.previewLpRebalance(ID1, _snap(L), newer);
        assertEq(atDefault, Math.min(atMean, _byValue(BONUS, newer, 0)), "the mean over 1,800 seconds");
        mathVault.setTwapParams(3600, 953);
        (, uint256 atLong) = book.previewLpRebalance(ID1, _snap(L), newer);
        assertEq(atLong, atDefault, "an hour in the LP vault changes nothing");
    }

    /// @dev An active record needs the oracle, so the move fails closed without it.
    function test_OnRebalance_AnActiveRecordFailsClosedWithTheOracleDown() public {
        _reserveLp(ID1, alice, BONUS);
        mathPool.setObserveReverts(true);
        _assertRefused(_snap(L), abi.encodeWithSignature("Error(string)", "OLD"));
    }

    // ──────────────────────── previewLpRebalance ───────────────

    /// @dev Value returned to the wallet reduces the bonus in proportion, more value never raises it, an
    ///      old position worth nothing leaves zero: the preview says each before the hook does it.
    function test_PreviewLpRebalance_IsWhatTheRebalanceDoes() public {
        _reserveLp(ID1, alice, BONUS);
        uint256 snapshot = vm.snapshotState();
        assertEq(_assertMoves(_snap(L), _snap(L / 3)), Math.mulDiv(BONUS, _value(L / 3), _value(L)), "in proportion");
        vm.revertToState(snapshot);
        assertEq(_assertMoves(_snap(L), _snap(L * 5)), BONUS, "never more");
        vm.revertToState(snapshot);
        assertEq(_assertMoves(_snap(0), _snap(L)), 0, "nothing to carry");
        vm.revertToState(snapshot);
        book.previewLpRebalance(ID1, _snap(L), _snap(L / 3));
        assertEq(book.totalLpReserved(), BONUS, "a view");
    }

    /// @dev Every record a rebalance would not scale is answered without the oracle: unknown, forfeited,
    ///      matured, settled and claimed unchanged; dead zero, before and after the unlock.
    function test_PreviewLpRebalance_OutsideTheRuleReadsNoOracle() public {
        _reserveLp(ID1, alice, BONUS); // matures
        _reserveLp(ID2, alice, BONUS); // dead
        _reserveLp(ID3, alice, BONUS); // forfeited
        _missedAt(ID2, 1);
        vm.prank(address(mathVault));
        book.onUnstake(ID3);
        mathPool.setObserveReverts(true);
        IBonusEscrowHooks.Snapshot memory usdcOnly = _at(-700, -513, L);

        _assertPreview(999, usdcOnly, 0, 0);
        _assertPreview(ID3, usdcOnly, 0, 0);
        _assertPreview(ID2, usdcOnly, BONUS, 0);
        vm.warp(UNLOCK);
        _assertPreview(ID1, usdcOnly, BONUS, BONUS);
        _assertPreview(ID2, usdcOnly, BONUS, 0);

        vm.startPrank(address(mathVault));
        book.onRebalance(ID1, 201, _snap(L), usdcOnly);
        book.onRebalance(ID2, 202, _snap(L), usdcOnly);
        vm.stopPrank();
        assertTrue(book.lpSettled(ID1), "settled, as previewed: untouched");
        (, uint256 dead,,, bool forfeited) = book.lpReservation(ID2);
        assertEq(dead, 0, "forfeited, as previewed: zero");
        assertTrue(forfeited);
        _assertPreview(ID1, usdcOnly, BONUS, BONUS); // settled

        book.fund(BONUS);
        vm.prank(alice);
        book.claimLp(ID1);
        _assertPreview(ID1, usdcOnly, BONUS, BONUS); // claimed: the record keeps its paid amount
    }

    /// @dev With no LP vault linked no rebalance can be reported, so the preview changes nothing.
    function test_PreviewLpRebalance_WithNoVaultLinkedIsUnchanged() public {
        V3BonusVault unlinked = _deployBonusVault(address(asset), carol, poolStub, address(0));
        vm.prank(carol);
        unlinked.reserveLp(ID1, alice, BONUS, UNLOCK);
        (uint256 amount, uint256 newAmount) = unlinked.previewLpRebalance(ID1, _snap(L), _snap(0));
        assertEq(amount, BONUS);
        assertEq(newAmount, BONUS);
    }

    function test_OnRebalance_KeepsTheOtherEntriesOfTheList() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID3, _snap(L), _snap(L));
        uint256[] memory ids = book.lpTokensOf(alice);
        assertEq(ids.length, 2);
        assertEq(ids[0], ID3);
        assertEq(ids[1], ID2);
    }

    // ──────────────────────── fund / claim ─────────────────────

    function test_Fund_AnyoneAndAnnounced() public {
        vm.expectRevert(V3BonusVault.ZeroAmount.selector);
        book.fund(0);
        vm.expectEmit(address(book));
        emit V3BonusVault.Funded(address(this), BONUS, BONUS);
        book.fund(BONUS);
        assertEq(asset.balanceOf(address(book)), BONUS);
    }

    function test_Claim_PaysV3AndLpOnceUnlocked() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        _reserveLp(ID2, alice, 3 * BONUS);
        vm.prank(address(mathVault));
        book.onUnstake(ID2); // forfeited before the unlock
        _holdFor(ID1, alice);
        book.fund(10 * BONUS);

        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
        assertEq(book.claimable(alice), 0);

        vm.warp(UNLOCK);
        assertEq(book.claimable(alice), 3 * BONUS);
        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusClaimed(alice, 3 * BONUS);
        vm.prank(alice);
        assertEq(book.claim(), 3 * BONUS);
        assertEq(asset.balanceOf(alice) - before, 3 * BONUS);
        assertEq(book.totalReserved(), 0);
        (,,, bool claimed,) = book.lpReservation(ID1);
        assertTrue(claimed);

        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
        assertEq(book.claimable(alice), 0);
    }

    function test_Claim_RevertsAllOrNothingWhenShort() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, BONUS);
        _holdFor(ID1, alice);
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, 2 * BONUS, BONUS));
        book.claim();
        (uint256 amount,) = book.reservedOf(alice);
        assertEq(amount, BONUS, "nothing changed");
        book.fund(BONUS);
        vm.prank(alice);
        book.claim();
    }

    function test_Claim_AStaleLpRecordPaysNothing() public {
        // ID1 is not staked in the math vault (stakerOf == 0) and was never settled: stale.
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        _reserveLp(ID2, alice, 3 * BONUS);
        _holdFor(ID2, bob); // held, but for someone else: stale too
        book.fund(10 * BONUS);
        vm.warp(UNLOCK);
        assertEq(book.claimable(alice), BONUS, "only the v3 part");
        vm.prank(alice);
        assertEq(book.claim(), BONUS);
        (,,, bool claimed1,) = book.lpReservation(ID1);
        (,,, bool claimed2,) = book.lpReservation(ID2);
        assertFalse(claimed1);
        assertFalse(claimed2);
        assertEq(book.totalLpReserved(), 5 * BONUS, "left for reconcileLp");
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
    }

    function test_Claim_AnUnlinkedBookPaysOnlySettledRecords() public {
        V3BonusVault unlinked = _deployBonusVault(address(asset), carol, poolStub, address(0));
        vm.prank(carol);
        unlinked.reserveLp(ID1, alice, BONUS, UNLOCK);
        vm.warp(UNLOCK);
        assertEq(unlinked.claimable(alice), 0, "no vault to say who holds it");
    }

    function test_Claim_OnlyTheCallersReservations() public {
        _reserve(alice, BONUS);
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.prank(bob);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
    }

    // ──────────────────────── claimV3 / claimLp / claim, part by part ─

    /// @dev alice: a v3 part of BONUS, an LP part of 2 BONUS under ID1 and 4 BONUS under ID2, both
    ///      held by the vault for her; the vault is funded with `funding`; the clock at the unlock.
    function _twoPartsUnlocked(uint256 funding) internal {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        _reserveLp(ID2, alice, 4 * BONUS);
        _holdFor(ID1, alice);
        _holdFor(ID2, alice);
        if (funding > 0) book.fund(funding);
        vm.warp(UNLOCK);
    }

    function test_ClaimV3_ThenClaimLp_ThenClaimHasNothingLeft() public {
        _twoPartsUnlocked(10 * BONUS);
        uint256 before = asset.balanceOf(alice);

        vm.expectEmit(address(book));
        emit V3BonusVault.V3BonusClaimed(alice, BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusClaimed(alice, BONUS);
        vm.prank(alice);
        assertEq(book.claimV3(), BONUS);
        assertEq(asset.balanceOf(alice) - before, BONUS);
        assertEq(book.totalReserved(), 6 * BONUS);
        assertEq(book.totalLpReserved(), 6 * BONUS, "a v3 claim moves no LP total");
        (uint256 v3Left,) = book.reservedOf(alice);
        assertEq(v3Left, 0);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimV3();

        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusClaimed(ID1, alice, 2 * BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusClaimed(alice, 2 * BONUS);
        vm.prank(alice);
        assertEq(book.claimLp(ID1), 2 * BONUS);
        assertEq(book.totalReserved(), 4 * BONUS);
        assertEq(book.totalLpReserved(), 4 * BONUS);
        (,,, bool claimed1,) = book.lpReservation(ID1);
        assertTrue(claimed1);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimLp(ID1);

        vm.prank(alice);
        assertEq(book.claimLp(ID2), 4 * BONUS);
        assertEq(asset.balanceOf(alice) - before, 7 * BONUS);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
        assertEq(book.claimable(alice), 0);
    }

    function test_ClaimLp_ThenClaimPaysOnlyTheRest() public {
        _twoPartsUnlocked(10 * BONUS);
        vm.prank(alice);
        book.claimLp(ID2);
        assertEq(book.claimable(alice), 3 * BONUS);

        vm.recordLogs();
        vm.prank(alice);
        assertEq(book.claim(), 3 * BONUS);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        // Transfer, then the three claim events: the v3 part, the LP part, the total.
        bytes32[] memory sigs = new bytes32[](3);
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(book)) continue;
            sigs[n++] = logs[i].topics[0];
        }
        assertEq(n, 3, "three events from the book");
        assertEq(sigs[0], V3BonusVault.V3BonusClaimed.selector);
        assertEq(sigs[1], V3BonusVault.LpBonusClaimed.selector);
        assertEq(sigs[2], V3BonusVault.BonusClaimed.selector);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
        (,,, bool claimed2,) = book.lpReservation(ID2);
        assertTrue(claimed2);
    }

    function test_Claim_EmitsEachPartAndTheTotal() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        _holdFor(ID1, alice);
        book.fund(3 * BONUS);
        vm.warp(UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.V3BonusClaimed(alice, BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusClaimed(ID1, alice, 2 * BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusClaimed(alice, 3 * BONUS);
        vm.prank(alice);
        assertEq(book.claim(), 3 * BONUS);
    }

    function test_Claim_AfterBothPartsWereClaimedSinglyHasNothing() public {
        _twoPartsUnlocked(10 * BONUS);
        vm.startPrank(alice);
        book.claimLp(ID1);
        book.claimV3();
        book.claimLp(ID2);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
        vm.stopPrank();
        assertEq(asset.balanceOf(address(book)), 3 * BONUS, "paid exactly 7 BONUS");
    }

    function test_ClaimLp_AnotherWalletsTokenIdReverts() public {
        _twoPartsUnlocked(10 * BONUS);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotLpReservationUser.selector, ID1, bob, alice));
        book.claimLp(ID1);
        // An unknown tokenId has no user: nothing to claim.
        vm.prank(bob);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimLp(ID3);
    }

    function test_ClaimLp_NothingForAForfeitedLockedDeadOrStaleRecord() public {
        uint256 id4 = 104;
        uint256 id5 = 105;
        _reserveLp(ID1, alice, BONUS); // forfeited
        _reserveLp(ID2, alice, BONUS); // dead
        _reserveLp(ID3, alice, BONUS); // stale: the vault holds it for nobody
        _reserveLp(id4, alice, BONUS); // stale: held for bob
        vm.prank(carol);
        book.reserveLp(id5, alice, BONUS, UNLOCK + 100); // not yet unlocked
        _holdFor(id5, alice);
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        _holdFor(ID2, alice);
        _missedAt(ID2, UNLOCK - 1);
        _holdFor(id4, bob);
        book.fund(10 * BONUS);
        vm.warp(UNLOCK);

        uint256[5] memory ids = [ID1, ID2, ID3, id4, id5];
        for (uint256 i = 0; i < ids.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(V3BonusVault.NothingToClaim.selector);
            book.claimLp(ids[i]);
        }
        assertEq(book.totalLpReserved(), 4 * BONUS, "nothing moved");
        vm.warp(UNLOCK + 100);
        vm.prank(alice);
        assertEq(book.claimLp(id5), BONUS, "pays once unlocked");
    }

    function test_ClaimV3_NothingBeforeTheUnlockOrWithoutAReservation() public {
        _reserve(alice, BONUS);
        book.fund(BONUS);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimV3();
        vm.warp(UNLOCK);
        vm.prank(bob);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimV3();
    }

    function test_InsufficientFunds_OnEachClaimThenASuccessAfterFund() public {
        _twoPartsUnlocked(BONUS / 2);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, BONUS, BONUS / 2));
        book.claimV3();
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, 2 * BONUS, BONUS / 2));
        book.claimLp(ID1);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, 7 * BONUS, BONUS / 2));
        book.claim();
        vm.stopPrank();
        assertEq(book.totalReserved(), 7 * BONUS, "nothing changed");
        assertEq(book.totalLpReserved(), 6 * BONUS);
        (uint256 v3,) = book.reservedOf(alice);
        assertEq(v3, BONUS);
        (,,, bool claimed1,) = book.lpReservation(ID1);
        assertFalse(claimed1);

        book.fund(BONUS / 2);
        vm.prank(alice);
        assertEq(book.claimV3(), BONUS);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, 2 * BONUS, 0));
        book.claimLp(ID1);
        book.fund(2 * BONUS);
        vm.prank(alice);
        assertEq(book.claimLp(ID1), 2 * BONUS);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.InsufficientFunds.selector, 4 * BONUS, 0));
        book.claim();
        book.fund(4 * BONUS);
        vm.prank(alice);
        assertEq(book.claim(), 4 * BONUS);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
        assertEq(asset.balanceOf(address(book)), 0);
    }

    function test_ClaimLp_PaysASettledRecordTheVaultNoLongerHolds() public {
        _reserveLp(ID1, alice, BONUS);
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.prank(address(mathVault));
        book.onUnstake(ID1); // settled after the unlock
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusClaimed(ID1, alice, BONUS);
        vm.prank(alice);
        assertEq(book.claimLp(ID1), BONUS);
        assertEq(book.totalLpReserved(), 0);
    }

    // ──────────────────────── claimLp on a tokenId with no record ─

    /// @dev The OLD tokenId of a rebalance before the unlock: its record was moved to the new id
    ///      and deleted. `claimLp(oldId)` pays nothing and moves no total; the new id pays once.
    function test_ClaimLp_TheOldIdOfARebalanceHasNoRecord() public {
        _reserveLp(ID1, alice, BONUS);
        uint256 moved = Math.mulDiv(BONUS, _value(L / 2), _value(L));
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L / 2));
        _holdFor(ID2, alice);
        book.fund(10 * BONUS);
        vm.warp(UNLOCK);
        (address oldUser,,,,) = book.lpReservation(ID1);
        assertEq(oldUser, address(0), "deleted under the old id");

        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimLp(ID1);
        vm.prank(bob);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimLp(ID1);
        assertEq(asset.balanceOf(alice), before);
        assertEq(book.totalReserved(), moved);
        assertEq(book.totalLpReserved(), moved);

        vm.prank(alice);
        assertEq(book.claimLp(ID2), moved);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claimLp(ID2);
        assertEq(asset.balanceOf(alice) - before, moved, "paid once");
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
    }

    /// @dev A tokenId that never had a record while the vault reports a missed notification for
    ///      it: `_lpClaimable` takes the MISSED-AFTER branch (`missedAt >= unlockAt == 0`) and
    ///      returns the empty record's amount, zero. Only `claimLp` reaches it: a user's list holds
    ///      only recorded ids (`reserveLp` appends, a rebalance rewrites to the moved id), so the
    ///      `claimable(user)` path cannot carry such an id.
    function test_ClaimLp_ANeverRecordedIdWithAMissedNotificationPaysNothing() public {
        _reserve(alice, BONUS);
        _reserveLp(ID1, alice, 2 * BONUS);
        _holdFor(ID1, alice);
        _missedAt(ID3, 1);
        _holdFor(ID3, alice);
        book.fund(10 * BONUS);
        vm.warp(UNLOCK);
        uint256 before = asset.balanceOf(alice);
        uint256 claimableBefore = book.claimable(alice);
        for (uint256 i = 0; i < 2; ++i) {
            address caller = i == 0 ? alice : bob;
            vm.prank(caller);
            vm.expectRevert(V3BonusVault.NothingToClaim.selector);
            book.claimLp(ID3);
        }
        assertEq(asset.balanceOf(alice), before);
        assertEq(book.totalReserved(), 3 * BONUS);
        assertEq(book.totalLpReserved(), 2 * BONUS);
        assertEq(book.claimable(alice), claimableBefore, "the list path is unchanged");
        assertEq(claimableBefore, 3 * BONUS);
        uint256[] memory ids = book.lpTokensOf(alice);
        assertEq(ids.length, 1);
        assertEq(ids[0], ID1, "the empty id is in no user's list");
    }

    // ──────────────────────── Upgrade from the parent implementation ─

    /// @dev State written on a proxy running the PARENT implementation (42c7ccf, a verbatim copy in
    ///      `test/forge/utils/V3BonusVaultParent.sol`) reads the same after the upgrade; the new
    ///      early-exit rule and the part claims then work on it.
    function test_Upgrade_FromTheParentImplementationKeepsTheReservations() public {
        V3BonusVaultParent parentImpl = new V3BonusVaultParent();
        V3BonusVault b = V3BonusVault(
            address(
                new LPProxy(
                    address(parentImpl),
                    abi.encodeCall(
                        V3BonusVaultParent.initialize,
                        (address(this), address(asset), carol, poolStub, address(mathVault), OLD_CODE_CAP)
                    )
                )
            )
        );
        vm.startPrank(carol);
        b.reserve(alice, BONUS, UNLOCK, 2);
        b.reserveLp(ID1, alice, 2 * BONUS, UNLOCK);
        b.reserve(bob, 3 * BONUS, UNLOCK, 2);
        b.reserveLp(ID2, bob, 4 * BONUS, UNLOCK);
        vm.stopPrank();
        (bool hadClaimV3,) = address(b).call(abi.encodeCall(V3BonusVault.claimV3, ()));
        assertFalse(hadClaimV3, "the parent has no claimV3");

        b.upgradeToAndCall(address(new V3BonusVault()), "");

        (uint256 v3a, uint64 ua) = b.reservedOf(alice);
        assertEq(v3a, BONUS);
        assertEq(ua, UNLOCK);
        (address u1, uint256 lp1, uint64 un1, bool c1, bool f1) = b.lpReservation(ID1);
        assertEq(u1, alice);
        assertEq(lp1, 2 * BONUS);
        assertEq(un1, UNLOCK);
        assertFalse(c1);
        assertFalse(f1);
        assertEq(b.totalReserved(), 10 * BONUS);
        assertEq(b.totalLpReserved(), 6 * BONUS);
        uint256[] memory ids = b.lpTokensOf(bob);
        assertEq(ids.length, 1);
        assertEq(ids[0], ID2);

        // The new rule on old state: alice's early exit forfeits the v3 part only.
        vm.recordLogs();
        vm.prank(poolStub);
        b.onEarlyExit(alice);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], V3BonusVault.BonusForfeited.selector);
        assertEq(b.totalReserved(), 9 * BONUS);
        assertEq(b.totalLpReserved(), 6 * BONUS);

        // The part claims on old state: bob's two parts and alice's LP part pay after the unlock.
        _holdFor(ID2, bob);
        _holdFor(ID1, alice);
        asset.approve(address(b), type(uint256).max);
        b.fund(9 * BONUS);
        vm.warp(UNLOCK);
        vm.prank(bob);
        assertEq(b.claimV3(), 3 * BONUS);
        vm.prank(bob);
        assertEq(b.claimLp(ID2), 4 * BONUS);
        vm.prank(alice);
        assertEq(b.claim(), 2 * BONUS);
        assertEq(b.totalReserved(), 0);
        assertEq(b.totalLpReserved(), 0);
    }

    // ──────────────────────── recoverSurplus ───────────────────

    function test_RecoverSurplus_OnlyTheSurplus() public {
        _reserve(alice, BONUS);
        vm.expectRevert(V3BonusVault.NoSurplus.selector);
        book.recoverSurplus(bob, 1);
        book.fund(3 * BONUS);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.SurplusExceeded.selector, 2 * BONUS + 1, 2 * BONUS));
        book.recoverSurplus(bob, 2 * BONUS + 1);
        vm.expectRevert(V3BonusVault.ZeroAddress.selector);
        book.recoverSurplus(address(0), 1);
        vm.expectRevert(V3BonusVault.ZeroAmount.selector);
        book.recoverSurplus(bob, 0);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        book.recoverSurplus(bob, 1);

        vm.expectEmit(address(book));
        emit V3BonusVault.SurplusRecovered(bob, 2 * BONUS);
        book.recoverSurplus(bob, 2 * BONUS);
        assertEq(asset.balanceOf(bob), USER_ASSET + 2 * BONUS);
        vm.expectRevert(V3BonusVault.NoSurplus.selector);
        book.recoverSurplus(bob, 1);
    }

    function test_RecoverSurplus_AForfeitureBecomesSurplus() public {
        _reserve(alice, BONUS);
        book.fund(BONUS);
        vm.prank(poolStub);
        book.onEarlyExit(alice);
        book.recoverSurplus(bob, BONUS);
        assertEq(asset.balanceOf(address(book)), 0);
    }

    // ──────────────────────── No cap (2026-11-12) ──────────────

    /// @dev A proxy on the code before 2026-11-12 (5b1174c, verbatim copy) with a small cap and its
    ///      reservations at the cap: the old code refuses one more wei; after the upgrade the same
    ///      reservation, and one far above the old cap, are recorded. The retired cap stays in its
    ///      storage slot (namespace slot 8), unread.
    function test_NoCap_AnUpgradeFromTheCappedCodeAcceptsReservationsAboveTheOldCap() public {
        V3BonusVault b = V3BonusVault(
            address(
                new LPProxy(
                    address(new V3BonusVaultAt5b1174c()),
                    abi.encodeCall(
                        V3BonusVaultAt5b1174c.initialize,
                        (address(this), address(asset), carol, poolStub, address(mathVault), 2 * BONUS)
                    )
                )
            )
        );
        vm.startPrank(carol);
        b.reserve(alice, BONUS, UNLOCK, 1);
        b.reserveLp(ID1, alice, BONUS, UNLOCK);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVaultAt5b1174c.BudgetExceeded.selector, 1, 0));
        b.reserve(bob, 1, UNLOCK, 3);
        vm.stopPrank();
        assertEq(b.totalReserved(), 2 * BONUS, "at the old cap");

        b.upgradeToAndCall(address(new V3BonusVault()), "");

        vm.prank(carol);
        b.reserve(bob, 1, UNLOCK, 3);
        vm.prank(carol);
        b.reserve(bob, 1_000_000 * BONUS, UNLOCK, 1);
        vm.prank(poolStub);
        b.reserveStake(bob, 1_000_000 * BONUS, UNLOCK);
        assertEq(b.totalReserved(), 2 * BONUS + 1 + 2_000_000 * BONUS, "far above the old cap");
        (uint256 v3Alice,) = b.reservedOf(alice);
        assertEq(v3Alice, BONUS, "the old reservations read the same");
        assertEq(b.totalLpReserved(), BONUS);
        bytes32 base = 0x7ee3db96cd3f5364376de98c276fd460a05b617c20412712666abb0adcc73b00;
        assertEq(uint256(vm.load(address(b), bytes32(uint256(base) + 8))), 2 * BONUS, "slot 8 keeps the retired cap");
    }

    /// @dev A fresh proxy never writes the retired field (namespace slot 8 stays zero).
    function test_NoCap_TheRetiredFieldIsNeverWritten() public {
        _reserve(alice, BONUS);
        vm.prank(poolStub);
        book.reserveStake(alice, BONUS, UNLOCK);
        bytes32 base = 0x7ee3db96cd3f5364376de98c276fd460a05b617c20412712666abb0adcc73b00;
        assertEq(uint256(vm.load(address(book), bytes32(uint256(base) + 8))), 0);
    }

    // ──────────────────────── totalLpReserved ──────────────────

    function test_TotalLpReserved_FollowsEveryLpWriteAndOnlyThose() public {
        _reserve(alice, BONUS);
        assertEq(book.totalLpReserved(), 0, "a v3 reservation is not LP");
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, bob, BONUS);
        assertEq(book.totalLpReserved(), 2 * BONUS);

        uint256 scaled = Math.mulDiv(BONUS, _value(L / 2), _value(L));
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID3, _snap(L), _snap(L / 2));
        assertEq(book.totalLpReserved(), BONUS + scaled, "a down-scaling lowers it");
        _holdFor(ID3, alice);

        vm.prank(address(mathVault));
        book.onUnstake(ID2);
        assertEq(book.totalLpReserved(), scaled, "a forfeiture lowers it");

        book.fund(10 * BONUS);
        vm.warp(UNLOCK);
        vm.prank(alice);
        book.claim();
        assertEq(book.totalLpReserved(), 0, "a claim lowers it by the LP part only");
        assertEq(book.totalReserved(), 0);
    }

    // ──────────────────────── setVault while LP is owed ────────

    function test_SetVault_RefusedWhileAnLpReservationIsOutstanding() public {
        _reserveLp(ID1, alice, BONUS);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.LpReservationsOutstanding.selector, BONUS));
        book.setVault(address(0));
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.LpReservationsOutstanding.selector, BONUS));
        book.setVault(address(mathVault));

        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        book.setVault(address(0));
        assertEq(book.vault(), address(0));
    }

    function test_SetVault_AV3ReservationDoesNotHoldIt() public {
        _reserve(alice, BONUS);
        book.setVault(address(0));
        assertEq(book.vault(), address(0));
    }

    // ──────────────────────── reconcileLp ──────────────────────

    function test_ReconcileLp_ForfeitsAReservationTheVaultNoLongerHolds() public {
        // ID1 is not staked in the math vault: stakerOf(ID1) == 0 != alice.
        _reserveLp(ID1, alice, BONUS);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        vm.prank(stranger);
        assertTrue(book.reconcileLp(ID1), "anyone may call");
        (, uint256 amount,,, bool forfeited) = book.lpReservation(ID1);
        assertEq(amount, 0);
        assertTrue(forfeited);
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
        assertFalse(book.reconcileLp(ID1), "a second call is a no-op");
    }

    function test_ReconcileLp_NoOpForUnknownHeldSettledOrUnlinked() public {
        assertFalse(book.reconcileLp(ID3), "no reservation");
        _reserveLp(ID1, alice, BONUS);
        _holdFor(ID1, alice);
        assertFalse(book.reconcileLp(ID1), "held before the unlock");
        vm.warp(UNLOCK);
        assertFalse(book.reconcileLp(ID1), "held after the unlock");
        assertEq(book.totalLpReserved(), BONUS);

        _reserveLp(ID2, alice, BONUS);
        vm.prank(address(mathVault));
        book.onUnstake(ID2); // after the unlock: settled
        assertFalse(book.reconcileLp(ID2), "a settled record is never touched");
        assertEq(book.totalLpReserved(), 2 * BONUS);

        V3BonusVault unlinked = _deployBonusVault(address(asset), carol, poolStub, address(0));
        vm.prank(carol);
        unlinked.reserveLp(ID2, alice, BONUS, UNLOCK + 1);
        assertFalse(unlinked.reconcileLp(ID2), "no vault to ask");
        assertEq(unlinked.totalLpReserved(), BONUS);
    }

    function test_ReconcileLp_AfterTheUnlockForfeitsAStaleRecord() public {
        _reserveLp(ID1, alice, BONUS);
        book.fund(BONUS);
        vm.warp(UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        vm.prank(stranger);
        assertTrue(book.reconcileLp(ID1));
        assertEq(book.totalReserved(), 0);
        assertEq(book.totalLpReserved(), 0);
        assertEq(asset.balanceOf(address(book)), BONUS, "the tokens stay, as surplus");
        assertFalse(book.reconcileLp(ID1));
        assertFalse(book.lpSettled(ID1));
    }

    // ──────────────────────── listenerMissedAt: dead / missed-after ─

    /// @dev DEAD (missed before the unlock): never pays, even while the vault holds the NFT for
    ///      the user again; MISSED-AFTER (missed at or after the unlock): pays without the vault.
    function test_MissedAt_DeadNeverPaysMissedAfterPays() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, BONUS);
        _holdFor(ID1, alice); // re-staked by the same user
        _missedAt(ID1, UNLOCK - 1);
        _missedAt(ID2, UNLOCK); // the boundary counts as "after"
        book.fund(2 * BONUS);
        vm.warp(UNLOCK);
        assertEq(book.claimable(alice), BONUS, "only the missed-after record");
        vm.prank(alice);
        assertEq(book.claim(), BONUS);
        (,,, bool claimed1,) = book.lpReservation(ID1);
        (,,, bool claimed2,) = book.lpReservation(ID2);
        assertFalse(claimed1, "the dead record is skipped");
        assertTrue(claimed2);
    }

    function test_MissedAt_AnAfterUnlockNotificationForfeitsADeadRecord() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, BONUS);
        _missedAt(ID1, UNLOCK - 1);
        _missedAt(ID2, UNLOCK - 1);
        vm.warp(UNLOCK);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID2, alice, BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID2, ID3, _snap(L), _snap(L));
        assertFalse(book.lpSettled(ID1), "never settled");
        assertFalse(book.lpSettled(ID2));
        assertEq(book.totalLpReserved(), 0);
        assertEq(book.claimable(alice), 0);
    }

    function test_MissedAt_ARebalanceBeforeTheUnlockForfeitsADeadRecordInsteadOfMovingIt() public {
        _reserveLp(ID1, alice, BONUS);
        _missedAt(ID1, 1);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        vm.prank(address(mathVault));
        book.onRebalance(ID1, ID2, _snap(L), _snap(L));
        (address moved,,,,) = book.lpReservation(ID2);
        assertEq(moved, address(0), "nothing moved to the new id");
        (, uint256 amount,,, bool forfeited) = book.lpReservation(ID1);
        assertEq(amount, 0);
        assertTrue(forfeited);
        assertEq(book.totalReserved(), 0);
    }

    function test_ReconcileLp_BeforeTheUnlockForfeitsADeadRecordEvenWhileHeld() public {
        _reserveLp(ID1, alice, BONUS);
        _holdFor(ID1, alice);
        _missedAt(ID1, 1);
        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusForfeited(ID1, alice, BONUS);
        assertTrue(book.reconcileLp(ID1));
        assertEq(book.totalLpReserved(), 0);
    }

    function test_ReconcileLp_AfterTheUnlockForfeitsDeadSettlesMissedAfter() public {
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, BONUS);
        _holdFor(ID1, alice);
        _missedAt(ID1, UNLOCK - 1);
        _missedAt(ID2, UNLOCK + 5);
        vm.warp(UNLOCK + 10);

        assertTrue(book.reconcileLp(ID1), "dead: forfeited whoever holds the NFT");

        vm.expectEmit(address(book));
        emit V3BonusVault.LpBonusSettled(ID2, alice);
        vm.prank(stranger);
        assertFalse(book.reconcileLp(ID2), "missed-after: settled, not forfeited");
        assertTrue(book.lpSettled(ID2));
        vm.recordLogs();
        assertFalse(book.reconcileLp(ID2));
        assertEq(vm.getRecordedLogs().length, 0, "settled once, then never touched");

        book.fund(BONUS);
        vm.prank(alice);
        assertEq(book.claim(), BONUS);
        vm.prank(alice);
        vm.expectRevert(V3BonusVault.NothingToClaim.selector);
        book.claim();
    }

    // ──────────────────────── Storage ──────────────────────────

    function test_Storage_TheNamespaceIsPinned() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("real.staking.storage.V3BonusVault")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(slot, 0x7ee3db96cd3f5364376de98c276fd460a05b617c20412712666abb0adcc73b00);
        assertEq(address(uint160(uint256(vm.load(address(book), slot)))), address(asset), "field 0 is the token");
    }

    /// @dev `lpSettled` is APPENDED in slot 10 of the namespace, after `totalLpReserved` in slot 9
    ///      (`vault` and `bonusIsToken0` share slot 3): the mapping's entry for `tokenId` lives at
    ///      keccak256(tokenId . (base + 10)).
    function test_Storage_LpSettledIsAppendedLast() public {
        bytes32 base = 0x7ee3db96cd3f5364376de98c276fd460a05b617c20412712666abb0adcc73b00;
        _reserveLp(ID1, alice, BONUS);
        _reserveLp(ID2, alice, 2 * BONUS);
        assertEq(uint256(vm.load(address(book), bytes32(uint256(base) + 9))), 3 * BONUS, "slot 9 = totalLpReserved");
        vm.warp(UNLOCK);
        vm.prank(address(mathVault));
        book.onUnstake(ID1);
        bytes32 entry = keccak256(abi.encode(ID1, uint256(base) + 10));
        assertEq(uint256(vm.load(address(book), entry)), 1, "slot 10 = lpSettled");
    }
}
