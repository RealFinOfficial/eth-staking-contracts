// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

/**
 * @title IStakingV3
 * @notice The calls the three staking-v3 contracts make on each other. Declared once here so no
 *         contract imports another one's implementation.
 *
 *  - {IWeightedStakingPoolV3Migration}: what the migrator calls on the v3 pool.
 *  - {IV3BonusVaultReservations}: what the migrator calls on the bonus vault.
 *  - {IV3BonusVaultEarlyExit}: what the v3 pool calls on the bonus vault when a stake leaves early.
 *  - {IV3BonusVaultStakeBonus}: what the v3 pool calls on the bonus vault for a direct stake's
 *    new-stake bonus (2026-11-12).
 *  - {IWeightedStakingPoolV3Bonus}: what the bonus vault calls on the v3 pool when the migrator
 *    reserves the bonus of a stake (Road to Mainnet Staking, 2026-12-10): the bonus counts in the
 *    wallet's rate for the reward weight.
 *  - {IWeightedStakingPoolV3BurnTime}: what the migrator's delivery module calls on the v3 pool to
 *    date a delivered holder's weight from the burn (2026-12-10).
 */
interface IWeightedStakingPoolV3Migration {
    /// @notice Stakes `amount`, pulled from the caller (the registered migrator), for `user`.
    function stakeFor(address user, uint256 amount) external;

    /// @notice The end of the pool's active period; the bonus unlock time.
    function endEpoch() external view returns (uint256);

    /// @notice The moment from which an entry into v3.0 earns no bonus (`endEpoch - 29 days`, the
    ///         30-day rule of 2026-11-17). The migrator reserves its route bonuses only strictly
    ///         before it.
    function bonusCutoff() external view returns (uint256);

    /// @notice The staked token ($ASSET).
    function stakingToken() external view returns (address);
}

interface IV3BonusVaultReservations {
    /// @notice Adds `amount` to `user`'s v3 bonus reservation, unlocked at `unlockAt`.
    function reserve(address user, uint256 amount, uint64 unlockAt, uint8 route) external;

    /// @notice Records the bonus of one LP position, keyed by its tokenId.
    function reserveLp(uint256 tokenId, address user, uint256 amount, uint64 unlockAt) external;

    /// @notice The bonus token ($ASSET).
    function bonusToken() external view returns (address);
}

interface IV3BonusVaultEarlyExit {
    /// @notice `user` withdrew from the v3 pool before its end.
    function onEarlyExit(address user) external;
}

interface IV3BonusVaultStakeBonus {
    /// @notice Adds `amount` to `user`'s v3 bonus reservation for a direct stake, unlocked at
    ///         `unlockAt` (route 4). Only the registered pool may call.
    function reserveStake(address user, uint256 amount, uint64 unlockAt) external;
}

interface IWeightedStakingPoolV3Bonus {
    /// @notice Adds `amount` (the bonus the vault just reserved for the stake) to `user`'s rate in
    ///         the pool. Only the pool's linked bonus vault may call.
    function creditBonus(address user, uint256 amount) external;
}

interface IWeightedStakingPoolV3BurnTime {
    /// @notice Records, for the current transaction only, the burn time of the holder the migrator
    ///         is about to deliver for. Only the registered migrator may call.
    function recordBurnTime(address holder, uint256 burnTime) external;
}
