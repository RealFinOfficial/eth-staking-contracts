// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {LocalHarness} from "../utils/LocalHarness.sol";
import {LPStakingVault} from "../../../contracts/lp-staking/LPStakingVault.sol";
import {LPZapper} from "../../../contracts/lp-staking/LPZapper.sol";
import {OracleHistory} from "../../../contracts/lp-staking/libraries/OracleHistory.sol";
import {LPProxy} from "../../../contracts/lp-staking/deploy/LPProxy.sol";
import {OracleReader} from "../utils/OracleReader.sol";
import {RawTickPool} from "../utils/RawTickPool.sol";

/**
 * @notice Audit L-04: every place that SETS a TWAP window checks that the pool can serve it now
 *         and forever after ({OracleHistory-requireServes}): the CURRENT observation cardinality
 *         is at least `ceil(window / 1) + 1` = `window + 1` (one slot per second: Avalanche
 *         C-Chain blocks can be one second apart), and `observe([window, 0])` succeeds. Measured here
 *         on the vault and the zapper, at `initialize` and at `setTwapParams`, against the pool
 *         mock whose cardinality and history are settable. The real pool's `OLD` is asserted in
 *         `test/forge/fork/TwapManipulation.t.sol`. The adapter's valuation window is in
 *         `ApeBondAdapterBranches.t.sol`.
 */
contract OracleHistoryTest is LocalHarness {
    OracleReader internal reader;

    function setUp() public {
        _deployLocalStack();
        reader = new OracleReader();
    }

    // ──────────────────────── The rule ─────────────────────────

    /// @dev 301 slots serve a 300 s window and no more; 1800 s needs 1801; 3600 s needs 3601.
    function test_Rule_300sNeeds301And1800sNeeds1801() public {
        poolMock.setObservationCardinality(301);
        vault.setTwapParams(300, 500);
        assertEq(vault.twapWindow(), 300, "301 slots serve 300 s");

        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(301), uint256(1801)));
        vault.setTwapParams(1800, 500);

        poolMock.setObservationCardinality(1800);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(1800), uint256(1801)));
        vault.setTwapParams(1800, 500);

        poolMock.setObservationCardinality(1801);
        vault.setTwapParams(1800, 500);
        assertEq(vault.twapWindow(), 1800, "1801 slots serve 1800 s");

        poolMock.setObservationCardinality(3600);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(3600), uint256(3601)));
        vault.setTwapParams(3600, 500);
    }

    /// @dev The boundary of the rule: 300 / 1 + 1 = 301, so 300 is refused and 301 accepted;
    ///      every extra second of window needs one extra slot (301 s needs 302).
    function test_Rule_TheBoundaryIsWindowPlusOne() public {
        poolMock.setObservationCardinality(300);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(300), uint256(301)));
        vault.setTwapParams(300, 500);

        poolMock.setObservationCardinality(301);
        vault.setTwapParams(300, 500);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(301), uint256(302)));
        vault.setTwapParams(301, 500);
    }

    /// @dev The constant itself: one second per slot.
    function test_Rule_OneSecondPerSlot() public pure {
        assertEq(OracleHistory.MIN_SECONDS_PER_SLOT, 1);
    }

    /// @dev It reads the CURRENT cardinality, never `observationCardinalityNext`: grown slots
    ///      count only after the pool's index wraps.
    function test_Rule_GrowingNextDoesNotCount() public {
        poolMock.setObservationCardinality(2);
        poolMock.increaseObservationCardinalityNext(1000);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(2), uint256(301)));
        vault.setTwapParams(300, 500);
    }

    /// @dev Enough slots, too little history: the pool's `OLD` becomes `HistoryTooShort`.
    function test_Rule_ShortHistoryRevertsHistoryTooShort() public {
        poolMock.setHistorySeconds(599);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(600)));
        vault.setTwapParams(600, 500);

        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(600)));
        zapper.setTwapParams(600, 500);

        poolMock.setHistorySeconds(600);
        vault.setTwapParams(600, 500);
        zapper.setTwapParams(600, 500);
        assertEq(vault.twapWindow(), 600, "the vault takes a window the history covers");
        assertEq(zapper.twapWindow(), 600, "and so does the zapper");
    }

    /// @dev A refused window leaves the stored parameters untouched.
    function test_Rule_ARefusedWindowChangesNothing() public {
        uint32 windowBefore = vault.twapWindow();
        uint24 ticksBefore = vault.maxTwapDeviationTicks();
        poolMock.setObservationCardinality(10);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(10), uint256(301)));
        vault.setTwapParams(300, 777);
        assertEq(vault.twapWindow(), windowBefore, "window unchanged");
        assertEq(vault.maxTwapDeviationTicks(), ticksBefore, "ceiling unchanged");
    }

    // ──────────────────────── At initialize ────────────────────

    /// @dev The check runs inside `initialize`, so neither proxy can be born on a pool that
    ///      cannot serve its window.
    function test_Initialize_TheVaultAndTheZapperRefuseAPoolThatCannotServe() public {
        LPStakingVault vaultImpl =
            new LPStakingVault(address(npmMock), address(poolMock), token0, token1, FEE, address(routerMock));
        bytes memory vaultInit = abi.encodeCall(
            LPStakingVault.initialize,
            (address(this), address(this), address(this), address(0), 300, 500, 400_000, 1_000_000)
        );
        LPZapper zapperImpl = new LPZapper(
            address(vault),
            address(npmMock),
            address(poolMock),
            token0,
            token1,
            FEE,
            address(routerMock),
            address(usdcToken),
            address(asset)
        );
        bytes memory zapperInit = abi.encodeCall(LPZapper.initialize, (address(this), address(this), 300, 500));

        poolMock.setObservationCardinality(1);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(1), uint256(301)));
        new LPProxy(address(vaultImpl), vaultInit);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.CardinalityTooLow.selector, uint16(1), uint256(301)));
        new LPProxy(address(zapperImpl), zapperInit);

        poolMock.setObservationCardinality(301);
        poolMock.setHistorySeconds(299);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(300)));
        new LPProxy(address(vaultImpl), vaultInit);
        vm.expectRevert(abi.encodeWithSelector(OracleHistory.HistoryTooShort.selector, uint32(300)));
        new LPProxy(address(zapperImpl), zapperInit);

        poolMock.setHistorySeconds(300);
        LPStakingVault born = LPStakingVault(address(new LPProxy(address(vaultImpl), vaultInit)));
        assertEq(born.twapWindow(), 300, "a pool that serves the window takes the vault");
        LPZapper bornZapper = LPZapper(address(new LPProxy(address(zapperImpl), zapperInit)));
        assertEq(bornZapper.twapWindow(), 300, "and the zapper");
    }

    // ──────────────────────── The opening tick ─────────────────

    /// @dev One `observe([window, 1, 0])`. The pool sat at 250 for 1,799 s and at -400 for the last
    ///      second: the mean floors 249.6 to 249, and the last second of the integral is -400, exactly.
    function test_OpeningTick_IsTheLastSecondOfTheIntegral() public {
        RawTickPool raw = _raw(5_000, 250 * 1799, -400);
        (int24 mean, int24 opening) = reader.meanAndOpeningTick(address(raw), 1800);
        assertEq(mean, 249, "(250 x 1799 - 400) / 1800, floored");
        assertEq(opening, -400, "the tick of the last second, no rounding");
    }

    /// @dev The mean floors toward negative infinity like {meanTick}: -249.6 is -250, never -249.
    function test_OpeningTick_TheMeanFloorsANegativeRemainder() public {
        RawTickPool raw = _raw(-7, -250 * 1799, 400);
        (int24 mean, int24 opening) = reader.meanAndOpeningTick(address(raw), 1800);
        assertEq(mean, -250, "(-250 x 1799 + 400) / 1800 = -249.6, floored");
        assertEq(opening, 400);

        raw = _raw(-7, -250 * 1799, -250);
        (mean, opening) = reader.meanAndOpeningTick(address(raw), 1800);
        assertEq(mean, -250, "an exact negative mean is not lowered");
        assertEq(opening, -250);
    }

    /// @dev Any history: the mean is {meanTick}'s own, and the opening tick is the last second's.
    function testFuzz_OpeningTick_TheMeanIsMeanTicksAndTheLastSecondIsExact(
        int256 baseSeed,
        int256 earlierSeed,
        int256 openingSeed,
        uint256 windowSeed
    ) public {
        uint32 window = uint32(bound(windowSeed, OracleHistory.MIN_WINDOW, OracleHistory.MAX_WINDOW));
        int56 earlier =
            int56(bound(earlierSeed, -887_272 * int256(uint256(window - 1)), 887_272 * int256(uint256(window - 1))));
        int56 opening = int56(bound(openingSeed, -887_272, 887_272));
        int56 base = int56(bound(baseSeed, -1e15, 1e15));

        int56[] memory two = new int56[](2);
        (two[0], two[1]) = (base, base + earlier + opening);
        RawTickPool plain = new RawTickPool(token0, token1, FEE);
        plain.setTickCumulatives(two);

        (int24 mean, int24 last) = reader.meanAndOpeningTick(address(_raw(base, earlier, opening)), window);
        assertEq(mean, reader.meanTick(address(plain), window), "the mean of meanTick, to the tick");
        assertEq(last, opening, "the last second of the integral");
    }

    /// @dev The pool mock: the last second reads the spot tick, until a trade of this second detaches
    ///      it; the mean is untouched either way.
    function test_OpeningTick_ThePoolMockFollowsSpotUntilATradeOfThisSecond() public {
        poolMock.setTicks(700, 100);
        (int24 mean, int24 opening) = reader.meanAndOpeningTick(address(poolMock), 1800);
        assertEq(mean, 100, "the mean");
        assertEq(opening, 700, "a quiet second: the spot tick");

        poolMock.setOpeningTick(-50);
        (mean, opening) = reader.meanAndOpeningTick(address(poolMock), 1800);
        assertEq(mean, 100, "the mean is the same");
        assertEq(opening, -50, "the tick before this second's trade, whatever slot0 says");
        assertEq(reader.meanTick(address(poolMock), 1800), 100, "and meanTick never sees the last second");

        poolMock.followSpot();
        (, opening) = reader.meanAndOpeningTick(address(poolMock), 1800);
        assertEq(opening, 700, "the next second: the price that was left");
    }

    /// @dev No fallback: a pool that cannot serve the window reverts its own `OLD`.
    function test_OpeningTick_FailsClosedWithThePoolsOwnError() public {
        poolMock.setHistorySeconds(1799);
        vm.expectRevert(bytes("OLD"));
        reader.meanAndOpeningTick(address(poolMock), 1800);
    }

    /// @dev A pool whose cumulatives are `base` at the start of the window, `earlier` more one second
    ///      ago, and `opening` more now.
    function _raw(int56 base, int56 earlier, int56 opening) private returns (RawTickPool raw) {
        int56[] memory three = new int56[](3);
        (three[0], three[1], three[2]) = (base, base + earlier, base + earlier + opening);
        raw = new RawTickPool(token0, token1, FEE);
        raw.setTickCumulatives(three);
    }

    // ──────────────────────── Read paths fail closed ───────────

    /// @dev No fallback on any read path: a pool whose history shrinks below the stored window
    ///      (a mock can, a real pool cannot) makes the read revert the pool's own `OLD`.
    function test_ReadPath_StaysFailClosed() public {
        poolMock.setHistorySeconds(299);
        vm.expectRevert(bytes("OLD"));
        vault.previewTwap();
        vm.expectRevert(bytes("OLD"));
        zapper.previewTwap();
    }
}
