// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

import "../interfaces/IUniswapV3Pool.sol";

/**
 * @title OracleHistory
 * @notice The configuration-time check that a Uniswap V3 pool can serve a TWAP window, now and
 *         for as long as the window stays configured (audit L-04, the rule approved by krumbgf
 *         on 27 Oct 2026).
 *
 *  `observe([window, 0])` reverts only with `OLD`, when the stored history is shorter than the
 *  window. Three facts make that preventable when the window is SET rather than when it is read:
 *    - a pool's `observationCardinality` never decreases, and a pool has no admin;
 *    - a pool writes at most one observation per block;
 *    - blocks are at least {MIN_SECONDS_PER_SLOT} seconds apart (one second: Avalanche C-Chain
 *      blocks can follow each other within a second, and a block timestamp only grows, so two
 *      observations are at least one second apart; on Ethereum's 12 s slots this is generous).
 *
 *  So if, when a window `w` is set, (a) `observe([w, 0])` succeeds and (b) the CURRENT
 *  `observationCardinality` is at least `ceil(w / 1) + 1` = `w + 1`, then `observe(w)` cannot
 *  revert afterwards: the stored observations always span at least `w` seconds. (Until
 *  2026-11-20 the constant was 6, a 12 s Ethereum slot halved; it became 1 for the launch on
 *  Avalanche, with krumbgf's agreement of 2026-11-17.)
 *
 *  The CURRENT cardinality (slot0 field 4) is read, NOT `observationCardinalityNext`: grown
 *  slots are used only after the pool's index wraps the old buffer. Until then the old buffer
 *  keeps overwriting itself, and with a trade in every block its coverage can drop below `w`
 *  (with a block every second, 1,800 slots cover only 1,799 s, under 1,800 s).
 *
 *  It is called from every place that sets a window ({TwapGuard-_setTwapParams}, which covers
 *  `initialize` and `setTwapParams` of the vault and the zapper, and the ApeBond adapter's
 *  valuation window). The READ paths fail closed: {meanTick} has no try/catch fallback.
 *
 *  The library also holds the two things every window user shares: the window bounds
 *  ({MIN_WINDOW}, {MAX_WINDOW}; `TwapGuard.MIN_TWAP_WINDOW` / `MAX_TWAP_WINDOW` and the adapter's
 *  valuation window read them from here, because Solidity does not let one contract read another
 *  contract's constant by type name) and the one mean-tick computation ({meanTick}).
 *
 *  THE OPENING TICK ({meanAndOpeningTick}, 2026-12-30). The tick the pool stood at BEFORE the trades
 *  of the current second, read from the same `observe` call as the mean. A pool writes an
 *  observation on the first tick-changing swap (or in-range liquidity change) of a second, and it
 *  writes the tick it had BEFORE that event, accumulated up to that second. So the tick integral
 *  over the last ONE second, `tickCumulative(now) - tickCumulative(now - 1)`, is:
 *    - the spot tick, while nothing has moved the pool in the current second;
 *    - the tick before the first such event, once something has, whatever followed in that second
 *      (a second swap of the same second writes nothing).
 *  Two blocks of one chain can carry the same timestamp (Avalanche C-Chain), so the unit is the
 *  second and not the block. Unlike `slot0().tick`, this number cannot be moved inside the
 *  transaction that reads it, nor by anything else in the same second; it moves only with a price
 *  that was left standing in the pool at the end of an earlier second. A caller that judges its own
 *  transaction (a rebalance whose swap leg has just moved the pool) reads the market it started
 *  from, and not its own footprint in it.
 */
library OracleHistory {
    /// The shortest possible gap between two observations: one second, so the guarantee holds on
    /// a chain whose blocks come every second (Avalanche C-Chain).
    uint256 internal constant MIN_SECONDS_PER_SLOT = 1;

    /// Shortest window any LP contract may configure, in seconds.
    uint32 internal constant MIN_WINDOW = 300;
    /// Longest window any LP contract may configure, in seconds. One hour.
    uint32 internal constant MAX_WINDOW = 3600;

    error HistoryTooShort(uint32 window);
    error CardinalityTooLow(uint16 cardinality, uint256 needed);

    /// Reverts unless `pool` can serve `observe([window, 0])` now AND forever after.
    function requireServes(IUniswapV3Pool pool, uint32 window) internal view {
        uint256 needed = (uint256(window) + MIN_SECONDS_PER_SLOT - 1) / MIN_SECONDS_PER_SLOT + 1;
        (,,, uint16 cardinality,,,) = pool.slot0();
        if (cardinality < needed) revert CardinalityTooLow(cardinality, needed);

        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        try pool.observe(secondsAgos) returns (int56[] memory, uint160[] memory) {}
        catch {
            revert HistoryTooShort(window);
        }
    }

    /// Arithmetic-mean tick over `window` from `pool.observe([window, 0])`, rounded toward
    /// negative infinity (Uniswap's own OracleLibrary convention). Reverts with the pool's own
    /// error when the pool cannot serve the window: no fallback.
    function meanTick(IUniswapV3Pool pool, uint32 window) internal view returns (int24 tick) {
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;

        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);

        int56 tickDelta = tickCumulatives[1] - tickCumulatives[0];
        int56 windowSigned = int56(uint56(window));

        tick = int24(tickDelta / windowSigned);
        // Solidity truncates toward zero; the oracle convention floors.
        if (tickDelta < 0 && tickDelta % windowSigned != 0) {
            tick--;
        }
    }

    /// {meanTick} over `window`, and beside it the tick the pool stood at before the trades of the
    /// current second (see the library note), from ONE `pool.observe([window, 1, 0])`. A pool that
    /// serves `window` serves the one second too, so this reverts exactly when {meanTick} does.
    /// The mean is computed here again, and {meanTick} is left as it was, so the bytecode of every
    /// contract that only reads the mean (the vault, the zapper, the adapter, the migrator) is
    /// unchanged by this function's arrival.
    /// @return mean The arithmetic-mean tick over `window`, exactly as {meanTick} returns it.
    /// @return opening The tick integral over the last second, which is a tick: the spot tick while
    ///         the current second has not moved the pool, the tick before its first move otherwise.
    function meanAndOpeningTick(IUniswapV3Pool pool, uint32 window) internal view returns (int24 mean, int24 opening) {
        uint32[] memory secondsAgos = new uint32[](3);
        secondsAgos[0] = window;
        secondsAgos[1] = 1;
        secondsAgos[2] = 0;

        (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);

        int56 tickDelta = tickCumulatives[2] - tickCumulatives[0];
        int56 windowSigned = int56(uint56(window));

        mean = int24(tickDelta / windowSigned);
        // Solidity truncates toward zero; the oracle convention floors.
        if (tickDelta < 0 && tickDelta % windowSigned != 0) {
            mean--;
        }

        // One second of the integral: no division, so no rounding.
        opening = int24(tickCumulatives[2] - tickCumulatives[1]);
    }
}
