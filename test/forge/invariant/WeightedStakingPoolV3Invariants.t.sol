// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";

import {StakingV3Harness} from "../utils/StakingV3Harness.sol";
import {V3BonusVault} from "../../../contracts/staking-v3/V3BonusVault.sol";
import {WeightedStakingPoolV3} from "../../../contracts/staking-v3/WeightedStakingPoolV3.sol";
import {MockERC20Permit} from "../../../contracts/lp-staking/mocks/MockERC20Permit.sol";

/**
 * @notice Bounded actor on Road to Mainnet Staking (2026-12-10): a real `WeightedStakingPoolV3`
 *         and its real `V3BonusVault`, with a stand-in migrator that delivers (an optional burn
 *         time, `stakeFor`, the route bonus through the vault's `reserve`), direct stakes behind
 *         the pool's voucher (their own 5 % bonus), early withdrawals (penalty and forfeiture),
 *         funding of the reward pool in parts up to its target, clock warps, and `unstake`,
 *         `emergencyUnstake` and `claimReward` after the end (the owner's rule of 2026-12-10: no
 *         USDC before the target is reached, every claim kept).
 */
contract WeightedStakingPoolV3Handler is Test {
    WeightedStakingPoolV3 internal immutable pool;
    V3BonusVault internal immutable book;
    MockERC20Permit internal immutable asset;
    MockERC20Permit internal immutable usdc;
    address internal immutable migrator;
    address internal immutable owner;
    uint256 internal immutable signerPk;

    address[3] public users;
    /// @dev The wallets that left after the end (`unstake` or `emergencyUnstake`).
    mapping(address => bool) public exited;
    /// @dev The weight of the wallets whose reward was paid (cleared from the wallet, kept in the total).
    uint256 public paidWeight;
    /// @dev USDC paid to a staker while the pool was below its target (must stay zero).
    uint256 public paidWhileUnfunded;
    uint256 public claims;
    uint256 public targetMoves;
    /// @dev Every reward `unstake` paid, and every reward funded.
    uint256 public paid;
    uint256 public funded;
    uint256 public withdrawals;
    uint256 public deliveries;
    uint256 public unstakes;

    constructor(
        WeightedStakingPoolV3 pool_,
        V3BonusVault book_,
        MockERC20Permit asset_,
        MockERC20Permit usdc_,
        address migrator_,
        address owner_,
        uint256 signerPk_
    ) {
        pool = pool_;
        book = book_;
        asset = asset_;
        usdc = usdc_;
        migrator = migrator_;
        owner = owner_;
        signerPk = signerPk_;
        users = [makeAddr("w0"), makeAddr("w1"), makeAddr("w2")];
    }

    function _user(uint256 seed) internal view returns (address) {
        return users[seed % 3];
    }

    function _open() internal view returns (bool) {
        return block.timestamp < pool.endEpoch();
    }

    /// @dev A direct stake with a fresh voucher; the pool adds and reserves its own 5 % before the cutoff.
    function stake(uint256 seed, uint256 amount) external {
        if (!_open()) return;
        address user = _user(seed);
        amount = bound(amount, 1, 1e24);
        vm.prank(owner);
        asset.transfer(user, amount);
        vm.prank(user);
        asset.approve(address(pool), amount);
        bytes32 domain = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("WeightedStakingPool"),
                keccak256("1"),
                block.chainid,
                address(pool)
            )
        );
        bytes32 structHash =
            keccak256(abi.encode(pool.STAKE_VOUCHER_TYPEHASH(), user, pool.nonces(user), block.timestamp));
        (uint8 v, bytes32 r, bytes32 sg) =
            vm.sign(signerPk, keccak256(abi.encodePacked("\x19\x01", domain, structHash)));
        vm.prank(user);
        pool.stake(amount, block.timestamp, abi.encodePacked(r, sg, v));
    }

    /// @dev A delivery by the migrator: maybe a burn time up to 20 days back, the stake, and a route
    ///      bonus of 0 to 10 % reserved (and so credited) through the vault, unlocked at the end.
    function deliver(uint256 seed, uint256 amount, uint256 bps, uint256 burnBack, bool withBurn) external {
        if (!_open()) return;
        address user = _user(seed);
        amount = bound(amount, 1, 1e24);
        bps = bound(bps, 0, 1000);
        burnBack = bound(burnBack, 0, 20 days);
        vm.prank(owner);
        asset.transfer(migrator, amount);
        vm.startPrank(migrator);
        asset.approve(address(pool), amount);
        if (withBurn) pool.recordBurnTime(user, block.timestamp > burnBack ? block.timestamp - burnBack : 1);
        pool.stakeFor(user, amount);
        uint256 bonus = amount * bps / 10_000;
        if (bonus > 0) book.reserve(user, bonus, uint64(pool.endEpoch()), 1);
        vm.stopPrank();
        deliveries++;
    }

    function withdraw(uint256 seed, uint256 amountSeed, bool full) external {
        if (!_open()) return;
        address user = _user(seed);
        uint256 staked = pool.stakes(user);
        if (staked == 0) return;
        uint256 amount = full ? staked : bound(amountSeed, 1, staked);
        vm.prank(user);
        pool.withdraw(amount);
        withdrawals++;
    }

    function addRewards(uint256 amount) external {
        uint256 missing = pool.rewardTarget() - pool.totalRewards();
        if (missing == 0) return;
        amount = bound(amount, 1, missing);
        vm.startPrank(owner);
        usdc.approve(address(pool), amount);
        pool.addRewards(amount);
        vm.stopPrank();
        funded += amount;
    }

    /// @dev The owner moves the target (code review of 2026-12-10): only while nothing was paid,
    ///      never below the funded total, never zero.
    function setRewardTarget(uint256 target) external {
        if (pool.totalRewardsClaimed() != 0) return;
        uint256 funded = pool.totalRewards();
        target = bound(target, funded == 0 ? 1 : funded, 150_000e6);
        vm.prank(owner);
        pool.setRewardTarget(target);
        targetMoves++;
    }

    function warp(uint256 by) external {
        vm.warp(block.timestamp + bound(by, 1, 10 days));
    }

    /// @dev Records what one exit or claim paid in USDC and whether the pool was funded then.
    function _paid(address user, uint256 usdcBefore, uint256 weightBefore, bool funded) internal {
        uint256 got = usdc.balanceOf(user) - usdcBefore;
        paid += got;
        if (!funded && got > 0) paidWhileUnfunded += got;
        if (funded && pool.getUserWeight(user) == 0) paidWeight += weightBefore;
    }

    function unstake(uint256 seed) external {
        if (_open()) return;
        address user = _user(seed);
        if (pool.stakes(user) == 0) return;
        uint256 weight = pool.getUserWeight(user);
        uint256 usdcBefore = usdc.balanceOf(user);
        bool funded = pool.rewardsFunded();
        vm.prank(user);
        pool.unstake();
        exited[user] = true;
        _paid(user, usdcBefore, weight, funded);
        unstakes++;
    }

    function emergencyUnstake(uint256 seed) external {
        if (_open()) return;
        address user = _user(seed);
        if (pool.stakes(user) == 0) return;
        uint256 usdcBefore = usdc.balanceOf(user);
        vm.prank(user);
        pool.emergencyUnstake();
        exited[user] = true;
        if (usdc.balanceOf(user) != usdcBefore) paidWhileUnfunded += 1; // emergency never pays USDC
    }

    function claimReward(uint256 seed) external {
        if (_open() || !pool.rewardsFunded()) return;
        address user = _user(seed);
        uint256 weight = pool.getUserWeight(user);
        if (weight == 0) return;
        uint256 usdcBefore = usdc.balanceOf(user);
        vm.prank(user);
        pool.claimReward();
        _paid(user, usdcBefore, weight, true);
        claims++;
    }
}

contract WeightedStakingPoolV3InvariantsTest is StakingV3Harness {
    WeightedStakingPoolV3 internal pool;
    V3BonusVault internal book;
    WeightedStakingPoolV3Handler internal handler;

    function setUp() public {
        _deployStakingV3();
        address migrator_ = makeAddr("deliveryMigrator");
        pool = _deployPoolV3(address(asset), block.timestamp + 1 days, block.timestamp + 1 days + 90 days);
        book = _deployBonusVault(address(asset), migrator_, address(pool), address(0));
        pool.setMigrator(migrator_);
        pool.setBonusVault(address(book));
        handler =
            new WeightedStakingPoolV3Handler(pool, book, asset, usdcToken, migrator_, address(this), voucherSignerPk);
        targetContract(address(handler));
    }

    /// @dev P1: the sum of every wallet's rate (principal + bonus) is `totalWeightedStaked`.
    function invariant_TheRatesSumToTotalWeightedStaked() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; ++i) {
            (uint256 amount, uint256 bonus,,) = pool.stakeInfo(handler.users(i));
            sum += amount + bonus;
        }
        assertEq(pool.totalWeightedStaked(), sum);
    }

    /// @dev P2: the bonus the pool holds for a wallet is that wallet's locked reservation of the
    ///      stake in the vault (until the wallet leaves after the end, when the vault keeps it for
    ///      the claim).
    function invariant_ThePoolBonusIsTheLockedReservation() public view {
        for (uint256 i = 0; i < 3; ++i) {
            address user = handler.users(i);
            if (handler.exited(user)) continue;
            (, uint256 bonus,,) = pool.stakeInfo(user);
            (uint256 reserved,) = book.reservedOf(user);
            assertEq(bonus, reserved);
        }
    }

    /// @dev P3: the paid rewards never exceed the reward pool, and the pool counts them exactly.
    function invariant_PaidRewardsNeverExceedTheRewardPool() public view {
        assertLe(handler.paid(), pool.totalRewards());
        assertEq(pool.totalRewardsClaimed(), handler.paid());
        assertEq(pool.totalRewards(), handler.funded());
        assertEq(usdcToken.balanceOf(address(pool)), handler.funded() - handler.paid());
    }

    /// @dev P4: the wallets' weights (plus the weight of the wallets already paid) are exactly the
    ///      effective total, so the shares sum to at most the pool.
    function invariant_TheWeightsSumToTheEffectiveTotal() public view {
        uint256 sum = handler.paidWeight();
        for (uint256 i = 0; i < 3; ++i) {
            sum += pool.getUserWeight(handler.users(i));
        }
        assertEq(pool.getTotalEffectiveWeight(), sum);
    }

    /// @dev P6: no USDC leaves to a staker while the pool is below its target.
    function invariant_NoUsdcBeforeTheTarget() public view {
        assertEq(handler.paidWhileUnfunded(), 0);
        if (!pool.rewardsFunded()) assertEq(pool.totalRewardsClaimed(), 0);
    }

    /// @dev P7: once funded, what the wallets can still claim plus what was paid is the whole pool,
    ///      less at most one smallest unit per wallet of rounding.
    function invariant_ClaimableAndPaidMakeTheWholePool() public view {
        if (!pool.rewardsFunded()) return;
        uint256 total = pool.getTotalEffectiveWeight();
        if (total == 0) return;
        uint256 owed = handler.paid();
        for (uint256 i = 0; i < 3; ++i) {
            owed += pool.totalRewards() * pool.getUserWeight(handler.users(i)) / total;
        }
        assertLe(owed, pool.totalRewards());
        assertGe(owed + 3, pool.totalRewards());
    }

    /// @dev P5: the pool holds exactly the principals (the penalty leaves at once).
    function invariant_TheStakingTokenBalanceIsTheTotalStaked() public view {
        assertEq(asset.balanceOf(address(pool)), pool.totalStaked());
    }
}
