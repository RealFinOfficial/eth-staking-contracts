// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {StakingV3Harness} from "../utils/StakingV3Harness.sol";
import {WeightedStakingPoolV3} from "../../../contracts/staking-v3/WeightedStakingPoolV3.sol";
import {
    WeightedStakingPoolV3WeightedMock
} from "../../../contracts/lp-staking/mocks/WeightedStakingPoolV3WeightedMock.sol";
import {V3BonusVault} from "../../../contracts/staking-v3/V3BonusVault.sol";
import {LPProxy} from "../../../contracts/lp-staking/deploy/LPProxy.sol";
import {MockERC20Permit} from "../../../contracts/lp-staking/mocks/MockERC20Permit.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {WeightedStakingPoolV3At5b1174c} from "../utils/WeightedStakingPoolV3At5b1174c.sol";
import {V3BonusVaultAt5b1174c} from "../utils/V3BonusVaultAt5b1174c.sol";
import {StakingMigrator} from "../../../contracts/staking-v3/StakingMigrator.sol";

/**
 * @notice {WeightedStakingPoolV3}, Road to Mainnet Staking (correction of 2026-12-10): a direct
 *         `stake` behind the backend's `StakeVoucher`, the migrator's `stakeFor`, the bonus vault's
 *         `creditBonus`, the burn day (`recordBurnTime`), the USDC reward split by weight (rate =
 *         principal + loyalty bonus, x seconds in the window), the early-withdrawal penalty and
 *         weight forfeiture, `unstake` / `emergencyUnstake` after the end, the owner tier, and the
 *         storage pins: the namespace, every member's slot, the appended `penaltyReceiver`, and
 *         upgrades from the previous implementations.
 *
 *  `p` is a fresh pool whose activation is one day ahead (so a withdrawal both before and during
 *  the window is reachable), with `carol` as its migrator and the harness bonus vault rebuilt
 *  around it (`book`, migrator `carol`), so a forfeiture is visible end to end.
 */
contract WeightedStakingPoolV3Test is StakingV3Harness {
    WeightedStakingPoolV3 internal p;
    V3BonusVault internal book;
    uint256 internal start;
    uint256 internal end;

    uint256 internal constant AMOUNT = 1_000e18;
    uint256 internal constant TARGET = 100e6;
    bytes32 internal constant NS = 0x2e7bda785777e966e24cba868272f146b3d9453f434083da348fd5d42a7a6e00;

    function setUp() public {
        _deployStakingV3();
        start = block.timestamp + 1 days;
        end = start + 30 days;
        // `p` and the small pools of this suite pay their reward at a target of 100 USDC; the
        // 90-day campaigns (`_campaign`) at 75,000 USDC, the mainnet figure.
        rewardTarget = TARGET;
        p = _deployPoolV3(address(asset), start, end);
        book = _deployBonusVault(address(asset), carol, address(p), address(0));
        p.setMigrator(carol);
        p.setBonusVault(address(book));

        vm.prank(alice);
        asset.approve(address(p), type(uint256).max);
        vm.prank(bob);
        asset.approve(address(p), type(uint256).max);
        vm.prank(carol);
        asset.approve(address(p), type(uint256).max);
    }

    function _stake(address user, uint256 amount) internal {
        bytes memory sig = _signStake(p, user, FAR_DEADLINE);
        vm.prank(user);
        p.stake(amount, FAR_DEADLINE, sig);
    }

    function _stakeFor(address user, uint256 amount) internal {
        vm.prank(carol);
        p.stakeFor(user, amount);
    }

    // ──────────────────────── Initialization ───────────────────

    function test_Initialize_RecordsTheConfiguration() public {
        assertEq(p.stakingToken(), address(asset));
        assertEq(p.activationEpoch(), start);
        assertEq(p.endEpoch(), end);
        assertEq(p.signer(), voucherSigner);
        assertEq(p.owner(), address(this));
        assertEq(p.migrator(), carol);
        assertEq(p.bonusVault(), address(book));
        assertEq(p.totalStaked(), 0);
        assertEq(p.STAKE_VOUCHER_TYPEHASH(), keccak256("StakeVoucher(address user,uint256 nonce,uint256 deadline)"));
        assertEq(p.rewardToken(), address(usdcToken));
        assertEq(p.penaltyReceiver(), PENALTY_RECEIVER);
        assertEq(p.poolDuration(), end - start);
        assertEq(p.globalLastUpdateTime(), start, "the global clock starts at the activation");
        assertEq(p.MAX_PENALTY_BPS(), 5000);
        assertEq(p.MIN_PENALTY_BPS(), 500);
        assertEq(p.BPS_DENOMINATOR(), 10000);
        assertEq(p.totalWeightedStaked(), 0);
        assertEq(p.totalRewards(), 0);
        assertEq(p.rewardTarget(), TARGET);
        assertFalse(p.rewardsFunded());

        WeightedStakingPoolV3 impl = new WeightedStakingPoolV3();
        vm.expectEmit();
        emit WeightedStakingPoolV3.PoolInitialized(address(asset), start, end, voucherSigner);
        vm.expectEmit();
        emit WeightedStakingPoolV3.RewardTermsInitialized(
            address(usdcToken), PENALTY_RECEIVER, TARGET, 5000, 500, 10000
        );
        vm.expectEmit();
        emit WeightedStakingPoolV3.SignerChanged(address(0), voucherSigner);
        new LPProxy(
            address(impl), _initData(address(asset), address(usdcToken), start, end, voucherSigner, PENALTY_RECEIVER)
        );
    }

    function _initData(address staking, address reward, uint256 s, uint256 e, address signer_, address receiver)
        internal
        view
        returns (bytes memory)
    {
        return _initDataTarget(staking, reward, s, e, signer_, receiver, TARGET);
    }

    function _initDataTarget(
        address staking,
        address reward,
        uint256 s,
        uint256 e,
        address signer_,
        address receiver,
        uint256 target
    ) internal view returns (bytes memory) {
        return abi.encodeCall(
            WeightedStakingPoolV3.initialize, (address(this), staking, reward, s, e, signer_, receiver, target)
        );
    }

    /// @dev The reward, weight and penalty views are back (2026-12-10); the signed multiplier is
    ///      not: no weight constants, no weight vouchers, no `updateWeight`, no `rewardsWaived`.
    function test_Abi_TheRewardSurfaceIsBackWithoutTheSignedWeight() public view {
        string[22] memory back = [
            "MAX_PENALTY_BPS()",
            "MIN_PENALTY_BPS()",
            "BPS_DENOMINATOR()",
            "rewardToken()",
            "poolDuration()",
            "penaltyReceiver()",
            "totalWeightedStaked()",
            "totalAccumulatedWeight()",
            "totalForfeitedWeight()",
            "globalLastUpdateTime()",
            "totalRewards()",
            "totalRewardsClaimed()",
            "totalPenalized()",
            "claimedRewards(address)",
            "stakeInfo(address)",
            "getUserWeight(address)",
            "getTotalEffectiveWeight()",
            "getPendingReward(address)",
            "getCurrentPenaltyPct()",
            "getCurrentPenalty(address)",
            "rewardTarget()",
            "rewardsFunded()"
        ];
        for (uint256 i = 0; i < back.length; i++) {
            (bool ok,) = address(p).staticcall(abi.encodeWithSignature(back[i], alice));
            assertTrue(ok, back[i]);
        }
        string[8] memory gone = [
            "BASE_WEIGHT()",
            "MAX_WEIGHT()",
            "STAKE_TYPEHASH()",
            "WITHDRAW_TYPEHASH()",
            "UPDATE_WEIGHT_TYPEHASH()",
            "rewardsWaived()",
            "getUserMultiplier(address)",
            "updateWeight(uint256,uint256,bytes)"
        ];
        for (uint256 i = 0; i < gone.length; i++) {
            (bool ok,) = address(p).staticcall(abi.encodeWithSignature(gone[i], alice));
            assertFalse(ok, gone[i]);
        }
        // The v2-shaped entry points with a weight are gone too.
        (bool okStake,) = address(p)
            .staticcall(abi.encodeWithSignature("stake(uint256,uint256,uint256,bytes)", AMOUNT, 1500, FAR_DEADLINE, ""));
        assertFalse(okStake);
        (bool okFor,) =
            address(p).staticcall(abi.encodeWithSignature("stakeFor(address,uint256,uint256)", alice, AMOUNT, 1500));
        assertFalse(okFor);
        (bool okWithdraw,) =
            address(p).staticcall(abi.encodeWithSignature("withdraw(uint256,uint256,uint256,bytes)", AMOUNT, 0, 0, ""));
        assertFalse(okWithdraw);
    }

    function test_Initialize_ValidatesEveryArgument() public {
        WeightedStakingPoolV3 impl = new WeightedStakingPoolV3();
        address usdc = address(usdcToken);
        _expectInitRevert(
            impl, _initData(address(0), usdc, start, end, voucherSigner, PENALTY_RECEIVER), "Invalid staking token"
        );
        _expectInitRevert(
            impl,
            _initData(address(asset), address(0), start, end, voucherSigner, PENALTY_RECEIVER),
            "Invalid reward token"
        );
        _expectInitRevert(
            impl,
            _initData(address(asset), address(asset), start, end, voucherSigner, PENALTY_RECEIVER),
            "Tokens must be different"
        );
        _expectInitRevert(
            impl,
            _initData(address(asset), usdc, end, end, voucherSigner, PENALTY_RECEIVER),
            "End must be after activation"
        );
        _expectInitRevert(
            impl, _initData(address(asset), usdc, start, end, address(0), PENALTY_RECEIVER), "Invalid signer"
        );
        _expectInitRevert(
            impl, _initData(address(asset), usdc, start, end, voucherSigner, address(0)), "Invalid penalty receiver"
        );
        _expectInitRevert(
            impl,
            _initDataTarget(address(asset), usdc, start, end, voucherSigner, PENALTY_RECEIVER, 0),
            "Invalid reward target"
        );
    }

    function _expectInitRevert(WeightedStakingPoolV3 impl, bytes memory data, bytes memory reason) internal {
        vm.expectRevert(reason);
        new LPProxy(address(impl), data);
    }

    function test_Initialize_ImplementationIsLocked() public {
        WeightedStakingPoolV3 impl = new WeightedStakingPoolV3();
        address usdc = address(usdcToken);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(this), address(asset), usdc, start, end, voucherSigner, PENALTY_RECEIVER, TARGET);
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        p.initialize(address(this), address(asset), usdc, start, end, voucherSigner, PENALTY_RECEIVER, TARGET);
    }

    // ──────────────────────── stake (the StakeVoucher) ─────────

    function test_Stake_WithAValidVoucher() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.NonceUsed(alice, 0);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.Staked(alice, AMOUNT);
        vm.prank(alice);
        p.stake(AMOUNT, FAR_DEADLINE, sig);

        assertEq(p.stakes(alice), AMOUNT);
        assertEq(p.totalStaked(), AMOUNT);
        assertEq(p.nonces(alice), 1);
        assertEq(before - asset.balanceOf(alice), AMOUNT);
        assertEq(asset.balanceOf(address(p)), AMOUNT);
    }

    function test_Stake_TheVoucherCarriesNoAmount() public {
        // One voucher per call, any amount: the second stake needs a voucher over the next nonce.
        _stake(alice, 1);
        _stake(alice, AMOUNT);
        assertEq(p.stakes(alice), AMOUNT + 1);
        assertEq(p.nonces(alice), 2);
    }

    function test_Stake_AReplayedVoucherFails() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        vm.startPrank(alice);
        p.stake(AMOUNT, FAR_DEADLINE, sig);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
        vm.stopPrank();
        assertEq(p.nonces(alice), 1, "a failed call spends no nonce");
    }

    function test_Stake_AVoucherForAFutureNonceFails() public {
        bytes memory sig = _signStakeAt(p, voucherSignerPk, alice, 1, FAR_DEADLINE);
        vm.prank(alice);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
    }

    function test_Stake_AnotherUsersVoucherFails() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        vm.prank(bob);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
    }

    function test_Stake_AStrangersSignatureFails() public {
        bytes memory sig = _signStakeAt(p, alicePk, alice, 0, FAR_DEADLINE);
        vm.prank(alice);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
    }

    function test_Stake_AnAlteredDeadlineFails() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        vm.prank(alice);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE - 1, sig);
    }

    function test_Stake_AMalformedSignatureReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureLength.selector, 2));
        p.stake(AMOUNT, FAR_DEADLINE, hex"1234");
    }

    function test_Stake_ARotatedSignerInvalidatesOldVouchers() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        p.setSigner(bob);
        vm.prank(alice);
        vm.expectRevert(bytes("Invalid signature"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
    }

    function test_Stake_Rejections() public {
        bytes memory sig = _signStake(p, alice, FAR_DEADLINE);
        vm.startPrank(alice);
        vm.expectRevert(bytes("Amount must be > 0"));
        p.stake(0, FAR_DEADLINE, sig);
        vm.expectRevert(bytes("Signature required"));
        p.stake(AMOUNT, FAR_DEADLINE, "");
        vm.stopPrank();

        bytes memory expiring = _signStake(p, alice, block.timestamp);
        vm.warp(block.timestamp + 1);
        vm.prank(alice);
        vm.expectRevert(bytes("Signature expired"));
        p.stake(AMOUNT, block.timestamp - 1, expiring);

        vm.warp(end);
        vm.prank(alice);
        vm.expectRevert(bytes("Pool has ended"));
        p.stake(AMOUNT, FAR_DEADLINE, sig);
    }

    function test_Stake_AllowedDuringTheWindow() public {
        vm.warp(start + 10 days);
        _stake(alice, AMOUNT);
        assertEq(p.stakes(alice), AMOUNT);
    }

    // ──────────────────────── stakeFor ─────────────────────────

    function test_StakeFor_OnlyTheMigratorPullsFromItAndCreditsTheUser() public {
        uint256 carolBefore = asset.balanceOf(carol);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.Staked(alice, AMOUNT);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.StakedFor(alice, carol, AMOUNT);
        _stakeFor(alice, AMOUNT);
        assertEq(asset.balanceOf(carol), carolBefore - AMOUNT, "pulled from the migrator");
        assertEq(p.stakes(alice), AMOUNT);
        assertEq(p.totalStaked(), AMOUNT);
        assertEq(p.nonces(alice), 0, "no pool nonce is spent");

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotMigrator.selector, stranger, carol));
        p.stakeFor(alice, AMOUNT);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotMigrator.selector, alice, carol));
        p.stakeFor(alice, AMOUNT);
    }

    function test_StakeFor_AddsToADirectStake() public {
        _stake(alice, AMOUNT);
        _stakeFor(alice, AMOUNT);
        assertEq(p.stakes(alice), 2 * AMOUNT);
        assertEq(p.totalStaked(), 2 * AMOUNT);
    }

    function test_StakeFor_Rejections() public {
        vm.startPrank(carol);
        vm.expectRevert(bytes("Invalid user"));
        p.stakeFor(address(0), AMOUNT);
        vm.expectRevert(bytes("Amount must be > 0"));
        p.stakeFor(alice, 0);
        vm.warp(end);
        vm.expectRevert(bytes("Pool has ended"));
        p.stakeFor(alice, AMOUNT);
        vm.stopPrank();
    }

    function test_StakeFor_ClosedWhenTheMigratorIsZero() public {
        p.setMigrator(address(0));
        vm.prank(carol);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotMigrator.selector, carol, address(0)));
        p.stakeFor(alice, AMOUNT);
    }

    // ──────────────────────── withdraw ─────────────────────────

    /// @dev Before the activation: no penalty and no weight to forfeit, but the bonus of the stake
    ///      is forfeited in the pool and in the vault.
    function test_Withdraw_BeforeActivationIsFreeButForfeitsTheBonus() public {
        _stakeFor(alice, AMOUNT);
        vm.prank(carol);
        book.reserve(alice, 50e18, uint64(end), 3);
        assertEq(p.totalWeightedStaked(), AMOUNT + 50e18);

        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(book));
        emit V3BonusVault.BonusForfeited(alice, 50e18);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.Withdrawn(alice, AMOUNT / 2, 0, 0);
        vm.prank(alice);
        p.withdraw(AMOUNT / 2);
        assertEq(asset.balanceOf(alice) - before, AMOUNT / 2, "the principal in full before the activation");
        assertEq(asset.balanceOf(PENALTY_RECEIVER), 0);
        assertEq(p.stakes(alice), AMOUNT / 2);
        (, uint256 bonus, uint256 w,) = p.stakeInfo(alice);
        assertEq(bonus, 0, "the bonus left the rate");
        assertEq(w, 0);
        assertEq(p.totalWeightedStaked(), AMOUNT / 2);
        assertEq(p.totalForfeitedWeight(), 0);
        (uint256 reserved,) = book.reservedOf(alice);
        assertEq(reserved, 0, "the whole reservation is gone");
    }

    /// @dev Halfway through `p`'s 30-day window: 5 % + 45 % x 15/30 = 27.5 % of the withdrawn
    ///      $ASSET to the penalty receiver, the whole weight forfeited, the reservation forfeited.
    function test_Withdraw_DuringTheWindowPaysThePenalty() public {
        _stakeFor(alice, AMOUNT);
        _stake(bob, AMOUNT);
        vm.prank(carol);
        book.reserve(alice, 50e18, uint64(end), 3);
        vm.warp(start + 15 days);

        uint256 before = asset.balanceOf(alice);
        uint256 weight = p.getUserWeight(alice);
        assertEq(weight, (AMOUNT + 50e18) * 15 days);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.Withdrawn(alice, AMOUNT, weight, 275e18);
        vm.prank(alice);
        p.withdraw(AMOUNT);

        assertEq(asset.balanceOf(alice) - before, 725e18, "72.5 % of the principal");
        assertEq(asset.balanceOf(PENALTY_RECEIVER), 275e18, "27.5 % to the penalty receiver");
        assertEq(p.totalPenalized(), 275e18);
        assertEq(asset.balanceOf(address(p)), AMOUNT, "only bob's principal stays");
        assertEq(p.stakes(alice), 0);
        assertEq(p.totalStaked(), AMOUNT);
        assertEq(p.getUserWeight(alice), 0, "the whole weight is forfeited");
        assertEq(p.totalForfeitedWeight(), weight);
        (uint256 reserved,) = book.reservedOf(alice);
        assertEq(reserved, 0, "the whole reservation is forfeited");
    }

    function test_Withdraw_PartialKeepsTheRest() public {
        _stake(alice, AMOUNT);
        vm.warp(start + 10 days);
        vm.prank(alice);
        p.withdraw(AMOUNT / 4);
        assertEq(p.stakes(alice), AMOUNT - AMOUNT / 4);
        assertEq(p.totalStaked(), AMOUNT - AMOUNT / 4);
    }

    /// @dev Decision of 2026-12-10: a withdrawal before the end, partial or full, forfeits the bonus
    ///      of the stake ONLY. The LP part of the user stays with its LP position.
    function _withdrawForfeitsTheStakePartOnly(uint256 amount) internal {
        _stakeFor(alice, AMOUNT);
        vm.startPrank(carol);
        book.reserve(alice, 50e18, uint64(end), 2);
        book.reserveLp(7, alice, 80e18, uint64(end));
        book.reserveLp(8, bob, 30e18, uint64(end));
        vm.stopPrank();
        vm.warp(start + 10 days);

        vm.recordLogs();
        vm.prank(alice);
        p.withdraw(amount);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        uint256 bookEvents;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(book)) continue;
            ++bookEvents;
            assertEq(logs[i].topics[0], V3BonusVault.BonusForfeited.selector, "only the stake part");
        }
        assertEq(bookEvents, 1);

        (uint256 reserved,) = book.reservedOf(alice);
        assertEq(reserved, 0);
        (, uint256 lp,,, bool forfeited) = book.lpReservation(7);
        assertEq(lp, 80e18, "the LP part is kept");
        assertFalse(forfeited);
        assertEq(book.totalReserved(), 110e18, "both LP parts are left");
        assertEq(book.totalLpReserved(), 110e18);
        (, uint256 bonus,,) = p.stakeInfo(alice);
        assertEq(bonus, 0);
    }

    function test_Withdraw_PartialForfeitsOnlyTheStakePart() public {
        _withdrawForfeitsTheStakePartOnly(AMOUNT / 4);
        assertEq(p.stakes(alice), AMOUNT - AMOUNT / 4);
    }

    function test_Withdraw_FullForfeitsOnlyTheStakePart() public {
        _withdrawForfeitsTheStakePartOnly(AMOUNT);
        assertEq(p.stakes(alice), 0);
    }

    /// @dev After the end the pool takes the principal back through `unstake`, which never calls
    ///      the hook: both parts stay owed.
    function test_Unstake_AfterTheEndKeepsTheV3AndTheLpPart() public {
        _stakeFor(alice, AMOUNT);
        vm.startPrank(carol);
        book.reserve(alice, 50e18, uint64(end), 2);
        book.reserveLp(7, alice, 80e18, uint64(end));
        vm.stopPrank();
        vm.warp(end);
        vm.recordLogs();
        vm.prank(alice);
        p.unstake();
        VmSafe.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != address(book), "the bonus vault is not called");
        }
        assertEq(book.totalReserved(), 130e18);
        assertEq(book.totalLpReserved(), 80e18);
    }

    /// @dev A pool like `p` that was never linked to a bonus vault.
    function _unlinkedPool() internal returns (WeightedStakingPoolV3 q) {
        q = _deployPoolV3(address(asset), start, end);
        vm.prank(alice);
        asset.approve(address(q), type(uint256).max);
    }

    function test_Withdraw_AFailingBonusVaultBlocksTheExit() public {
        WeightedStakingPoolV3 q = _unlinkedPool();
        // Staked while unlinked: since 2026-11-12 a linked vault without the hooks would revert the
        // direct stake itself (its new-stake bonus call), so the failing vault is linked after.
        bytes memory sig = _signStake(q, alice, FAR_DEADLINE);
        vm.prank(alice);
        q.stake(AMOUNT, FAR_DEADLINE, sig);
        q.setBonusVault(address(new MockERC20Permit("NoHook", "NH", 0, 18)));
        vm.prank(alice);
        vm.expectRevert();
        q.withdraw(AMOUNT);
        assertEq(q.stakes(alice), AMOUNT, "fail closed: nothing moved");
    }

    function test_Withdraw_WithoutABonusVaultStillWorks() public {
        WeightedStakingPoolV3 q = _unlinkedPool();
        bytes memory sig = _signStake(q, alice, FAR_DEADLINE);
        vm.prank(alice);
        q.stake(AMOUNT, FAR_DEADLINE, sig);
        vm.prank(alice);
        q.withdraw(AMOUNT);
        assertEq(q.totalStaked(), 0);
    }

    function test_Withdraw_Rejections() public {
        vm.startPrank(alice);
        vm.expectRevert(bytes("Amount must be > 0"));
        p.withdraw(0);
        vm.expectRevert(bytes("Nothing to withdraw"));
        p.withdraw(1);
        vm.stopPrank();
        _stake(alice, AMOUNT);
        vm.prank(alice);
        vm.expectRevert(bytes("Amount exceeds stake"));
        p.withdraw(AMOUNT + 1);
        vm.warp(end);
        vm.prank(alice);
        vm.expectRevert(bytes("Use unstake after pool ends"));
        p.withdraw(1);
    }

    // ──────────────────────── After the end ────────────────────

    /// @dev The owner funds the pool with `amount` USDC (the harness holds the supply).
    function _fund(WeightedStakingPoolV3 q, uint256 amount) internal {
        usdcToken.approve(address(q), amount);
        q.addRewards(amount);
    }

    function test_Unstake_AfterTheEndPaysTheWholePrincipal() public {
        _stakeFor(alice, AMOUNT);
        _stake(alice, AMOUNT);
        vm.prank(carol);
        book.reserve(alice, 50e18, uint64(end), 3);

        vm.prank(alice);
        vm.expectRevert(bytes("Pool not ended yet"));
        p.unstake();

        vm.warp(end);
        _fund(p, TARGET);

        uint256 before = asset.balanceOf(alice);
        uint256 usdcBefore = usdcToken.balanceOf(alice);
        uint256 total = p.getTotalEffectiveWeight();
        uint256 weight = p.getUserWeight(alice);
        assertEq(weight, total, "the only staker holds the whole weight");
        assertEq(weight, (2 * AMOUNT + 50e18 + FULL) * 30 days);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.Unstaked(alice, 2 * AMOUNT, 100e6, 100e6, weight, total);
        vm.prank(alice);
        assertEq(p.unstake(), 100e6);
        assertEq(usdcToken.balanceOf(alice) - usdcBefore, 100e6, "the whole reward pool");
        assertEq(asset.balanceOf(alice) - before, 2 * AMOUNT);
        assertEq(p.stakes(alice), 0);
        assertEq(p.totalStaked(), 0);
        (uint256 reserved,) = book.reservedOf(alice);
        // The route bonus of 50 plus the new-stake bonus of the direct stake before the
        // activation (5 % of 1,000, 2026-11-12).
        assertEq(reserved, 50e18 + FULL, "an exit after the end keeps the bonus");

        vm.prank(alice);
        vm.expectRevert(bytes("Nothing to unstake"));
        p.unstake();
    }

    function test_EmergencyUnstake_AfterTheEndPaysTheWholePrincipal() public {
        _stakeFor(alice, AMOUNT);
        vm.prank(alice);
        vm.expectRevert(bytes("Pool not ended yet"));
        p.emergencyUnstake();

        vm.warp(end + 1);
        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.EmergencyUnstaked(alice, AMOUNT);
        vm.prank(alice);
        p.emergencyUnstake();
        assertEq(asset.balanceOf(alice) - before, AMOUNT);
        assertEq(p.totalStaked(), 0);
        vm.prank(alice);
        vm.expectRevert(bytes("Nothing to unstake"));
        p.emergencyUnstake();
        vm.prank(alice);
        vm.expectRevert(bytes("Nothing to unstake"));
        p.unstake();
    }

    // ──────────────────────── The new-stake bonus (2026-11-12) ─

    /// @dev 5 % of 1,000 $ASSET: the full rate.
    uint256 internal constant FULL = 50e18;

    /// @dev A fresh 90-day campaign (or any window) with its own bonus vault (migrator `carol`, no
    ///      LP vault) and the approvals of alice, bob and carol.
    function _campaign(uint256 s, uint256 e) internal returns (WeightedStakingPoolV3 q, V3BonusVault b) {
        q = _deployPoolV3Target(address(asset), s, e, 75_000e6);
        b = _deployBonusVault(address(asset), carol, address(q), address(0));
        q.setMigrator(carol);
        q.setBonusVault(address(b));
        vm.prank(alice);
        asset.approve(address(q), type(uint256).max);
        vm.prank(bob);
        asset.approve(address(q), type(uint256).max);
        vm.prank(carol);
        asset.approve(address(q), type(uint256).max);
    }

    function _campaign90() internal returns (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) {
        s = block.timestamp + 1 days;
        e = s + 90 days;
        (q, b) = _campaign(s, e);
    }

    function _stakeOn(WeightedStakingPoolV3 q, address user, uint256 amount) internal {
        bytes memory sig = _signStake(q, user, FAR_DEADLINE);
        vm.prank(user);
        q.stake(amount, FAR_DEADLINE, sig);
    }

    function _v3Of(V3BonusVault b, address user) internal view returns (uint256 amount) {
        (amount,) = b.reservedOf(user);
    }

    function test_StakeBonus_TheRateConstant() public view {
        assertEq(p.STAKE_BONUS_BPS(), 500);
    }

    // ── The 30-day rule (2026-11-17): the full rate with 30 or more whole days left, else zero ──

    function test_BonusRule_TheConstantAndTheCutoff() public {
        assertEq(p.BONUS_MIN_DAYS_LEFT(), 30);
        assertEq(p.bonusCutoff(), end - 29 days, "the first second with only 29 whole days left");
        (WeightedStakingPoolV3 q,,, uint256 e) = _campaign90();
        assertEq(q.bonusCutoff(), e - 29 days);
    }

    function test_StakeBonus_TheFullRateOnTheFirstDay() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.warp(s);
        vm.expectEmit(address(b));
        emit V3BonusVault.BonusReserved(alice, FULL, uint64(e), 4);
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), FULL);
        (, uint64 unlockAt) = b.reservedOf(alice);
        assertEq(unlockAt, uint64(e), "unlocks at the pool's end");
        assertEq(q.stakes(alice), AMOUNT, "the principal is credited in full");
    }

    /// @dev 90, 31 and 30 whole days left: the full rate each time, NOT scaled by the days left.
    function test_StakeBonus_90And31And30DaysLeftEarnTheFullRate() public {
        (WeightedStakingPoolV3 q, V3BonusVault b,, uint256 e) = _campaign90();
        uint256[3] memory left = [uint256(90 days), 31 days, 30 days];
        for (uint256 i = 0; i < 3; ++i) {
            vm.warp(e - left[i]);
            assertEq(q.previewStakeBonus(AMOUNT), FULL, "the preview");
            uint256 before = _v3Of(b, alice);
            _stakeOn(q, alice, AMOUNT);
            assertEq(_v3Of(b, alice) - before, FULL, "the full 5 %");
        }
        assertEq(b.totalReserved(), 3 * FULL);
        assertEq(q.stakes(alice), 3 * AMOUNT);
    }

    /// @dev 29 days, 1 day and the last second left: no bonus and no vault call, the stake succeeds.
    function test_StakeBonus_29And1And0DaysLeftEarnNothingAndStillStake() public {
        (WeightedStakingPoolV3 q, V3BonusVault b,, uint256 e) = _campaign90();
        uint256[3] memory left = [uint256(29 days), 1 days, 1];
        vm.expectCall(address(b), abi.encodeWithSelector(V3BonusVault.reserveStake.selector), 0);
        for (uint256 i = 0; i < 3; ++i) {
            vm.warp(e - left[i]);
            assertEq(q.previewStakeBonus(AMOUNT), 0, "the preview");
            _stakeOn(q, alice, AMOUNT);
            assertEq(q.stakes(alice), (i + 1) * AMOUNT, "the stake goes through");
        }
        assertEq(_v3Of(b, alice), 0);
        assertEq(b.totalReserved(), 0);
        vm.warp(e);
        assertEq(q.previewStakeBonus(AMOUNT), 0, "zero from the end");
    }

    /// @dev The boundary second: one second before the cutoff (29 days and 1 second left, 30 whole
    ///      days rounded up) earns the full rate, the cutoff itself (exactly 29 days left) nothing.
    function test_StakeBonus_TheCutoffSecond() public {
        (WeightedStakingPoolV3 q, V3BonusVault b,,) = _campaign90();
        uint256 cutoff = q.bonusCutoff();
        vm.warp(cutoff - 1);
        assertEq(q.previewStakeBonus(AMOUNT), FULL);
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), FULL, "one second before the cutoff: full");
        vm.warp(cutoff);
        assertEq(q.previewStakeBonus(AMOUNT), 0);
        vm.expectCall(address(b), abi.encodeWithSelector(V3BonusVault.reserveStake.selector), 0);
        _stakeOn(q, bob, AMOUNT);
        assertEq(q.stakes(bob), AMOUNT, "the stake goes through");
        assertEq(_v3Of(b, bob), 0, "at the cutoff: nothing");
        assertEq(b.totalReserved(), FULL);
    }

    /// @dev A window of 29 days or less, staked into from its activation on: never a bonus.
    function test_StakeBonus_AWindowOf29DaysOrLessNeverEarnsABonus() public {
        uint256[2] memory lengths = [uint256(29 days), 20 days];
        for (uint256 k = 0; k < 2; ++k) {
            uint256 s = block.timestamp;
            uint256 e = s + lengths[k];
            (WeightedStakingPoolV3 q, V3BonusVault b) = _campaign(s, e);
            assertLe(q.bonusCutoff(), s, "the cutoff is not after the window opens");
            uint256[3] memory moments = [s, s + 10 days, e - 1];
            for (uint256 i = 0; i < 3; ++i) {
                vm.warp(moments[i]);
                assertEq(q.previewStakeBonus(AMOUNT), 0);
                _stakeOn(q, bob, AMOUNT);
            }
            assertEq(q.stakes(bob), 3 * AMOUNT);
            assertEq(b.totalReserved(), 0, "never a bonus, so the vault was never called");
        }
    }

    /// @dev A direct stake BEFORE the activation of a 20-day window that opens in 10 days (its end
    ///      30 days from now): the rule reads only the time left until the end, so the stake earns
    ///      the full rate while 30 or more whole days are left (now, and 23:59:59 later) and
    ///      nothing from the cutoff on, still before the activation and after it.
    function test_StakeBonus_BeforeTheActivationOfAShortWindowFollowsTheDaysLeft() public {
        uint256 s = block.timestamp + 10 days;
        uint256 e = s + 20 days;
        (WeightedStakingPoolV3 q, V3BonusVault b) = _campaign(s, e);
        uint256 cutoff = q.bonusCutoff();
        assertEq(cutoff, block.timestamp + 1 days, "30 - 29 = 1 day from now");
        assertLt(cutoff, s, "the cutoff falls before the activation");

        _stakeOn(q, alice, AMOUNT); // exactly 30 days left
        assertEq(_v3Of(b, alice), FULL, "30 days left, before the activation: full");
        vm.warp(cutoff - 1); // 29 days and 1 second left: 30 whole days
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), 2 * FULL, "one second before the cutoff: full");

        uint256[3] memory moments = [cutoff, s - 1, s];
        for (uint256 i = 0; i < 3; ++i) {
            vm.warp(moments[i]);
            assertEq(q.previewStakeBonus(AMOUNT), 0);
            _stakeOn(q, bob, AMOUNT);
        }
        assertEq(q.stakes(bob), 3 * AMOUNT, "every stake goes through");
        assertEq(_v3Of(b, bob), 0, "from the cutoff on, before or after the activation: nothing");
        assertEq(b.totalReserved(), 2 * FULL);
    }

    /// @dev Whole days are rounded up: a window of 29 days and 23 hours counts 30 days at its
    ///      activation, so its first 23 hours earn the full rate and the rest nothing.
    function test_StakeBonus_AWindowJustUnder30DaysEarnsOnlyInItsFirstHours() public {
        uint256 s = block.timestamp;
        uint256 e = s + 29 days + 23 hours;
        (WeightedStakingPoolV3 q, V3BonusVault b) = _campaign(s, e);
        assertEq(q.bonusCutoff(), s + 23 hours);
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), FULL, "30 whole days left, rounded up");
        vm.warp(s + 23 hours);
        _stakeOn(q, bob, AMOUNT);
        assertEq(_v3Of(b, bob), 0, "29 whole days left");
    }

    /// @dev An end earlier than 29 days after the unix epoch: the cutoff is zero (no underflow)
    ///      and no stake can ever earn the bonus.
    function test_BonusRule_TheCutoffIsZeroSafe() public {
        WeightedStakingPoolV3 q = _deployPoolV3(address(asset), 0, 28 days);
        assertEq(q.bonusCutoff(), 0);
        q.setBonusVault(address(_deployBonusVault(address(asset), carol, address(q), address(0))));
        assertEq(q.previewStakeBonus(AMOUNT), 0);
    }

    /// @dev `p` opens one day ahead: 31 days left before its activation, the full rate.
    function test_StakeBonus_BeforeTheActivationEarnsTheFullRate() public {
        assertLt(block.timestamp, start);
        assertEq(p.previewStakeBonus(AMOUNT), FULL);
        _stake(alice, AMOUNT);
        assertEq(_v3Of(book, alice), FULL);
    }

    /// @dev At 5 %, 19 wei rounds to zero: the stake goes through with no reservation and no vault
    ///      call (which would revert `ZeroAmount`); 20 wei earns 1 wei.
    function test_StakeBonus_ATinyAmountRoundsToZeroAndStillStakes() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        vm.warp(s);
        _stakeOn(q, bob, 20);
        assertEq(_v3Of(b, bob), 1);
        assertEq(q.previewStakeBonus(19), 0);
        vm.expectCall(address(b), abi.encodeWithSelector(V3BonusVault.reserveStake.selector), 0);
        _stakeOn(q, alice, 19);
        assertEq(q.stakes(alice), 19);
        assertEq(_v3Of(b, alice), 0);
        assertEq(b.totalReserved(), 1);
    }

    function test_StakeBonus_TwoStakesAtDifferentTimesAddUp() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.warp(s);
        _stakeOn(q, alice, AMOUNT);
        vm.warp(e - 47 days);
        _stakeOn(q, alice, AMOUNT);
        vm.warp(e - 10 days);
        _stakeOn(q, alice, AMOUNT);
        (uint256 amount, uint64 unlockAt) = b.reservedOf(alice);
        assertEq(amount, 2 * FULL, "two full bonuses, nothing for the stake after the cutoff");
        assertEq(unlockAt, uint64(e));
        assertEq(q.stakes(alice), 3 * AMOUNT);
    }

    function test_StakeBonus_ThePreviewIsWhatTheStakeReserves() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        vm.warp(s + 10 days + 5 hours);
        uint256 preview = q.previewStakeBonus(777e18 + 3);
        assertEq(preview, Math.mulDiv(777e18 + 3, 500, 10_000), "the full rate, 80 of 90 days left");
        _stakeOn(q, alice, 777e18 + 3);
        assertEq(_v3Of(b, alice), preview);
    }

    function test_StakeBonus_StakeForReservesNothingByItself() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        vm.warp(s);
        vm.expectCall(address(b), abi.encodeWithSelector(V3BonusVault.reserveStake.selector), 0);
        vm.prank(carol);
        q.stakeFor(alice, AMOUNT);
        assertEq(q.stakes(alice), AMOUNT);
        assertEq(_v3Of(b, alice), 0);
    }

    function test_StakeBonus_NoBonusVaultNoBonus() public {
        WeightedStakingPoolV3 q = _unlinkedPool();
        assertEq(q.previewStakeBonus(AMOUNT), 0, "nothing would be reserved");
        bytes memory sig = _signStake(q, alice, FAR_DEADLINE);
        vm.prank(alice);
        q.stake(AMOUNT, FAR_DEADLINE, sig);
        assertEq(q.stakes(alice), AMOUNT);
    }

    /// @dev A pool linked to a bonus vault whose own pool link is another address: the vault
    ///      answers `NotPool` and the direct stake reverts (fail closed). That is the same outcome
    ///      as an early `withdraw` on that pair, and the right one: a stake that cannot record its
    ///      bonus must not go through silently without it.
    function test_StakeBonus_AVaultLinkedToAnotherPoolRevertsTheStake() public {
        WeightedStakingPoolV3 q = _unlinkedPool();
        address other = makeAddr("otherPool");
        V3BonusVault b = _deployBonusVault(address(asset), carol, other, address(0));
        q.setBonusVault(address(b));
        bytes memory sig = _signStake(q, alice, FAR_DEADLINE);
        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(V3BonusVault.NotPool.selector, address(q), other));
        q.stake(AMOUNT, FAR_DEADLINE, sig);
        assertEq(q.stakes(alice), 0);
        assertEq(asset.balanceOf(alice), before);
    }

    /// @dev No cap (2026-11-12): a very large direct stake reserves its full bonus.
    function test_StakeBonus_AVeryLargeStakeIsNeverRefused() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        uint256 huge = 1e40;
        deal(address(asset), alice, huge);
        vm.warp(s);
        _stakeOn(q, alice, huge);
        assertEq(q.stakes(alice), huge);
        assertEq(_v3Of(b, alice), huge / 20, "5 % of any amount");
        assertEq(b.totalReserved(), huge / 20);
        (, uint256 bonus,,) = q.stakeInfo(alice);
        assertEq(bonus, huge / 20, "and the same in the rate");
    }

    /// @dev The new-stake bonus counts in the rate at once: 1,000 + 50 from the activation.
    function test_StakeBonus_CountsInTheRate() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.BonusCredited(alice, FULL);
        _stakeOn(q, alice, AMOUNT);
        (uint256 amount, uint256 bonus,,) = q.stakeInfo(alice);
        assertEq(amount, AMOUNT);
        assertEq(bonus, FULL);
        assertEq(bonus, _v3Of(b, alice), "the rate's bonus is the vault's reservation");
        assertEq(q.totalWeightedStaked(), AMOUNT + FULL);
        vm.warp(s + 10 days);
        assertEq(q.getUserWeight(alice), (AMOUNT + FULL) * 10 days);
        assertEq(q.getTotalEffectiveWeight(), (AMOUNT + FULL) * 10 days);
    }

    /// @dev A mover (route bonus + LP part) who also stakes directly; an early withdraw, partial or
    ///      full, forfeits the direct-stake bonus with the route bonus, and keeps the LP part
    ///      (decision of 2026-12-10).
    function _moverWithADirectStake() internal returns (WeightedStakingPoolV3 q, V3BonusVault b, uint256 e) {
        uint256 s;
        (q, b, s, e) = _campaign90();
        vm.startPrank(carol);
        q.stakeFor(alice, AMOUNT);
        b.reserve(alice, 100e18, uint64(e), 2);
        b.reserveLp(7, alice, 80e18, uint64(e));
        vm.stopPrank();
        vm.warp(s);
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), 100e18 + FULL, "a mover who stakes more gets both");
    }

    function test_StakeBonus_APartialWithdrawForfeitsItWithTheRouteButNotTheLpPart() public {
        (WeightedStakingPoolV3 q, V3BonusVault b,) = _moverWithADirectStake();
        (, uint256 bonus,,) = q.stakeInfo(alice);
        assertEq(bonus, 100e18 + FULL, "both stake bonuses count in the rate");
        vm.expectEmit(address(b));
        emit V3BonusVault.BonusForfeited(alice, 100e18 + FULL);
        vm.prank(alice);
        q.withdraw(1);
        assertEq(b.totalReserved(), 80e18, "the LP part stays");
        assertEq(b.totalLpReserved(), 80e18);
        (, bonus,,) = q.stakeInfo(alice);
        assertEq(bonus, 0);
        assertEq(q.totalWeightedStaked(), 2 * AMOUNT - 1);
    }

    function test_StakeBonus_AFullWithdrawForfeitsItWithTheRouteButNotTheLpPart() public {
        (WeightedStakingPoolV3 q, V3BonusVault b,) = _moverWithADirectStake();
        vm.prank(alice);
        q.withdraw(2 * AMOUNT);
        assertEq(_v3Of(b, alice), 0);
        assertEq(b.totalReserved(), 80e18);
        assertEq(b.totalLpReserved(), 80e18);
        assertEq(q.totalWeightedStaked(), 0);
    }

    function test_StakeBonus_PaidAfterTheEndByClaimV3AndByClaim() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.prank(carol);
        q.stakeFor(alice, AMOUNT);
        vm.prank(carol);
        b.reserve(alice, 100e18, uint64(e), 1);
        vm.warp(s);
        _stakeOn(q, alice, AMOUNT);
        vm.warp(e - 47 days);
        _stakeOn(q, bob, AMOUNT);
        asset.approve(address(b), type(uint256).max);
        b.fund(100e18 + 2 * FULL);
        vm.warp(e);
        vm.prank(alice);
        assertEq(b.claimV3(), 100e18 + FULL, "the route bonus and the stake bonus together");
        vm.prank(bob);
        assertEq(b.claim(), FULL);
        assertEq(b.totalReserved(), 0);
    }

    function test_StakeBonus_ARestakeAfterAForfeitingWithdrawEarnsOnlyTheNewBonus() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.warp(s);
        _stakeOn(q, alice, AMOUNT);
        vm.warp(e - 47 days);
        vm.prank(alice);
        q.withdraw(AMOUNT);
        assertEq(_v3Of(b, alice), 0);
        _stakeOn(q, alice, AMOUNT);
        assertEq(_v3Of(b, alice), FULL, "only the new stake, at the full rate");
        assertEq(b.totalReserved(), FULL);
    }

    /// @dev The pool and the bonus vault on the code live before the new-stake bonus (5b1174c,
    ///      verbatim copies in `test/forge/utils/`), state written, both upgraded: everything stored
    ///      reads the same and a direct stake then reserves the right bonus. The reward accounting
    ///      of 2026-12-10 is NOT carried over: a proxy upgraded with stakes in it has none of them in
    ///      its totals (and no reward token or penalty receiver), so Road to Mainnet Staking is
    ///      deployed on fresh proxies; this test pins only that the stored state survives.
    function test_StakeBonus_UpgradeFromThePreviousPoolAndVault() public {
        uint256 s = block.timestamp + 1 days;
        uint256 e = s + 90 days;
        WeightedStakingPoolV3 q = WeightedStakingPoolV3(
            address(
                new LPProxy(
                    address(new WeightedStakingPoolV3At5b1174c()),
                    abi.encodeCall(
                        WeightedStakingPoolV3At5b1174c.initialize, (address(this), address(asset), s, e, voucherSigner)
                    )
                )
            )
        );
        V3BonusVault b = V3BonusVault(
            address(
                new LPProxy(
                    address(new V3BonusVaultAt5b1174c()),
                    abi.encodeCall(
                        V3BonusVaultAt5b1174c.initialize,
                        (address(this), address(asset), carol, address(q), address(0), OLD_CODE_CAP)
                    )
                )
            )
        );
        q.setMigrator(carol);
        q.setBonusVault(address(b));
        vm.prank(alice);
        asset.approve(address(q), type(uint256).max);
        vm.prank(bob);
        asset.approve(address(q), type(uint256).max);
        vm.prank(carol);
        asset.approve(address(q), type(uint256).max);

        vm.startPrank(carol);
        q.stakeFor(alice, AMOUNT);
        b.reserve(alice, 100e18, uint64(e), 2);
        b.reserveLp(7, alice, 80e18, uint64(e));
        vm.stopPrank();
        vm.warp(s);
        _stakeOn(q, bob, AMOUNT);
        assertEq(_v3Of(b, bob), 0, "the previous pool reserves no stake bonus");

        q.upgradeToAndCall(address(new WeightedStakingPoolV3()), "");
        b.upgradeToAndCall(address(new V3BonusVault()), "");

        assertEq(q.stakes(alice), AMOUNT);
        assertEq(q.stakes(bob), AMOUNT);
        assertEq(q.totalStaked(), 2 * AMOUNT);
        assertEq(q.nonces(bob), 1);
        assertEq(q.endEpoch(), e);
        assertEq(q.bonusVault(), address(b));
        assertEq(q.migrator(), carol);
        (uint256 v3, uint64 unlockAt) = b.reservedOf(alice);
        assertEq(v3, 100e18);
        assertEq(unlockAt, uint64(e));
        (address lpUser, uint256 lp,,,) = b.lpReservation(7);
        assertEq(lpUser, alice);
        assertEq(lp, 80e18);
        assertEq(b.totalReserved(), 180e18);
        assertEq(b.totalLpReserved(), 80e18);
        assertEq(b.lpTokensOf(alice).length, 1);

        vm.warp(e - 47 days);
        _stakeOn(q, bob, AMOUNT);
        assertEq(_v3Of(b, bob), FULL, "the upgraded pair reserves the stake bonus");
        assertEq(b.totalReserved(), 180e18 + FULL);
        // The upgraded vault credits a route bonus into the upgraded pool's rate.
        vm.prank(carol);
        b.reserve(alice, 10e18, uint64(e), 2);
        (, uint256 bonus,,) = q.stakeInfo(alice);
        assertEq(bonus, 10e18);
    }

    // ──────────────────────── No cap: routes and stakes together ─

    /// @dev No cap (2026-11-12), on the real harness stack: a very large route bonus (route 3,
    ///      `claimRestake`) and a very large direct stake both reserve in full, in either order,
    ///      and `totalReserved` is their sum.
    function test_NoCap_AVeryLargeRouteBonusAndAVeryLargeDirectStakeBothReserve() public {
        uint256 huge = 1e40;
        deal(address(asset), alice, huge);
        deal(address(asset), bob, 2 * huge);
        _approveMigrator(alice);
        vm.prank(bob);
        asset.approve(address(poolV3), type(uint256).max);

        _stakeOn(poolV3, bob, huge);
        StakingMigrator.Voucher memory v = _voucher(migrator, alice, 3, huge, 0, 1);
        vm.prank(alice);
        assertEq(migrator.claimRestake(huge, FAR_DEADLINE, _noPermit(), v), huge / 20, "the route after a stake");
        _stakeOn(poolV3, bob, huge); // and a stake after the route
        assertEq(_v3Of(bonusVault, alice), huge / 20);
        assertEq(_v3Of(bonusVault, bob), huge / 10);
        assertEq(bonusVault.totalReserved(), 3 * huge / 20, "grows without a limit");
    }

    // ──────────────────────── The upgrade order guard ──────────

    /// @dev A pool on the NEW code linked to a bonus vault still on the PREVIOUS code (5b1174c):
    ///      a direct stake that earns a bonus reverts, with EMPTY revert data (the old vault has
    ///      no `reserveStake` and no fallback, so the call fails at its selector dispatch), while
    ///      `stakeFor`, `withdraw`, `unstake` and a direct stake whose bonus rounds to zero keep
    ///      working (and the old vault's route bonus never reaches the rate). Why the pool and the
    ///      bonus vault are deployed or upgraded together.
    function test_UpgradeOrder_ANewPoolOnAnOldVaultRevertsOnlyTheBonusStake() public {
        uint256 s = block.timestamp + 1 days;
        uint256 e = s + 90 days;
        WeightedStakingPoolV3 q = _deployPoolV3(address(asset), s, e);
        V3BonusVault old = V3BonusVault(
            address(
                new LPProxy(
                    address(new V3BonusVaultAt5b1174c()),
                    abi.encodeCall(
                        V3BonusVaultAt5b1174c.initialize,
                        (address(this), address(asset), carol, address(q), address(0), OLD_CODE_CAP)
                    )
                )
            )
        );
        q.setMigrator(carol);
        q.setBonusVault(address(old));
        vm.prank(alice);
        asset.approve(address(q), type(uint256).max);
        vm.prank(bob);
        asset.approve(address(q), type(uint256).max);
        vm.prank(carol);
        asset.approve(address(q), type(uint256).max);
        vm.warp(s);

        bytes memory sig = _signStake(q, alice, FAR_DEADLINE);
        vm.prank(alice);
        vm.expectRevert(bytes(""));
        q.stake(AMOUNT, FAR_DEADLINE, sig);
        assertEq(q.stakes(alice), 0, "the bonus stake reverted whole");

        // A direct stake whose bonus rounds to zero makes no vault call and goes through.
        assertEq(q.previewStakeBonus(1), 0);
        _stakeOn(q, bob, 1);
        assertEq(q.stakes(bob), 1);

        // The migrator's path, the early exit and the exit after the end are unaffected.
        vm.startPrank(carol);
        q.stakeFor(alice, AMOUNT);
        old.reserve(alice, 100e18, uint64(e), 2);
        q.stakeFor(bob, AMOUNT);
        vm.stopPrank();
        (, uint256 bonus,,) = q.stakeInfo(alice);
        assertEq(bonus, 0, "the old vault does not credit the rate");
        vm.prank(alice);
        q.withdraw(AMOUNT / 2);
        (uint256 v3,) = old.reservedOf(alice);
        assertEq(v3, 0, "the old vault still forfeits on an early exit");
        assertEq(q.stakes(alice), AMOUNT / 2);
        assertEq(asset.balanceOf(PENALTY_RECEIVER), AMOUNT / 4, "50 % at the activation");
        vm.warp(e);
        uint256 before = asset.balanceOf(bob);
        vm.prank(bob);
        q.unstake();
        assertEq(asset.balanceOf(bob) - before, AMOUNT + 1);
    }

    /// @dev The other direction: a bonus vault on the NEW code linked to a pool still on the
    ///      PREVIOUS code (5b1174c, no `creditBonus`): every route reservation reverts with empty
    ///      revert data, so no bonus is reserved without reaching the rate.
    function test_UpgradeOrder_ANewVaultOnAnOldPoolRevertsTheRouteReservation() public {
        uint256 s = block.timestamp + 1 days;
        uint256 e = s + 90 days;
        address oldPool = address(
            new LPProxy(
                address(new WeightedStakingPoolV3At5b1174c()),
                abi.encodeCall(
                    WeightedStakingPoolV3At5b1174c.initialize, (address(this), address(asset), s, e, voucherSigner)
                )
            )
        );
        V3BonusVault b = _deployBonusVault(address(asset), carol, oldPool, address(0));
        vm.prank(carol);
        vm.expectRevert(bytes(""));
        b.reserve(alice, 100e18, uint64(e), 2);
        assertEq(b.totalReserved(), 0);
        vm.prank(carol);
        b.reserveLp(7, alice, 80e18, uint64(e)); // the LP part never reaches the pool
        assertEq(b.totalLpReserved(), 80e18);
    }

    // ──────────────────────── Owner functions ──────────────────

    function test_Owner_SettersAndRecovery() public {
        vm.expectRevert(bytes("Invalid signer"));
        p.setSigner(address(0));
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.SignerChanged(voucherSigner, bob);
        p.setSigner(bob);
        assertEq(p.signer(), bob);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.MigratorSet(carol, bob);
        p.setMigrator(bob);
        MockERC20Permit stray = new MockERC20Permit("Stray", "STR", 1e24, 18);
        stray.transfer(address(p), 5e18);
        p.recoverERC20(address(stray), 5e18);
        assertEq(stray.balanceOf(address(this)), 1e24);
        // USDC is the reward token again: only `recoverExcessRewards` moves it.
        usdcToken.transfer(address(p), 3e6);
        vm.expectRevert(bytes("Cannot recover reward token"));
        p.recoverERC20(address(usdcToken), 3e6);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.SurplusExceeded.selector, 1, 0));
        p.recoverERC20(address(asset), 1);

        vm.startPrank(stranger);
        bytes memory unauthorized = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger);
        vm.expectRevert(unauthorized);
        p.setSigner(bob);
        vm.expectRevert(unauthorized);
        p.setMigrator(bob);
        vm.expectRevert(unauthorized);
        p.setBonusVault(bob);
        vm.expectRevert(unauthorized);
        p.recoverERC20(address(stray), 1);
        vm.expectRevert(unauthorized);
        p.addRewards(1);
        vm.expectRevert(unauthorized);
        p.recoverExcessRewards();
        vm.stopPrank();
    }

    // ──────────────────────── The bonus vault lock ─────────────

    function test_BonusVault_LockedWhileTheWindowIsOpen() public {
        bytes memory locked =
            abi.encodeWithSelector(WeightedStakingPoolV3.BonusVaultLocked.selector, address(book), end);
        vm.expectRevert(locked);
        p.setBonusVault(address(0));
        vm.expectRevert(locked);
        p.setBonusVault(bob);

        vm.warp(start + 10 days);
        vm.expectRevert(locked);
        p.setBonusVault(address(0));

        vm.warp(end - 1); // the last second of the window
        vm.expectRevert(locked);
        p.setBonusVault(address(0));
        vm.expectRevert(locked);
        p.setBonusVault(bob);

        // Re-setting the same vault is no change and passes.
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.BonusVaultSet(address(book), address(book));
        p.setBonusVault(address(book));
        assertEq(p.bonusVault(), address(book));
    }

    function test_BonusVault_FreeFromTheEnd() public {
        vm.warp(end); // the first second after the window
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.BonusVaultSet(address(book), bob);
        p.setBonusVault(bob);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.BonusVaultSet(bob, address(0));
        p.setBonusVault(address(0));
        assertEq(p.bonusVault(), address(0));
    }

    function test_BonusVault_LinkingFromZeroIsAlwaysAllowed() public {
        WeightedStakingPoolV3 q = _unlinkedPool();
        vm.warp(start + 1 days);
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.BonusVaultSet(address(0), address(book));
        q.setBonusVault(address(book));
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.BonusVaultLocked.selector, address(book), end));
        q.setBonusVault(address(0));
    }

    // ──────────────────────── recoverERC20 surplus ─────────────

    function test_Recover_StrayAssetUpToTheSurplusNeverBelowTotalStaked() public {
        _stake(alice, AMOUNT);
        _stakeFor(bob, 2 * AMOUNT);
        asset.transfer(address(p), 7e18); // a plain transfer, not a stake

        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.SurplusExceeded.selector, 7e18 + 1, 7e18));
        p.recoverERC20(address(asset), 7e18 + 1);

        uint256 before = asset.balanceOf(address(this));
        p.recoverERC20(address(asset), 3e18);
        p.recoverERC20(address(asset), 4e18);
        assertEq(asset.balanceOf(address(this)) - before, 7e18);
        assertEq(asset.balanceOf(address(p)), p.totalStaked(), "exactly the principals stay");

        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.SurplusExceeded.selector, 1, 0));
        p.recoverERC20(address(asset), 1);

        // Every staker still exits in full after the recovery.
        vm.warp(end);
        vm.prank(alice);
        p.unstake();
        vm.prank(bob);
        p.unstake();
        assertEq(asset.balanceOf(address(p)), 0);
    }

    function test_Recover_ZeroAssetIsAllowedWithNoSurplus() public {
        _stake(alice, AMOUNT);
        p.recoverERC20(address(asset), 0);
        assertEq(asset.balanceOf(address(p)), AMOUNT);
    }

    /// @dev A proxy that still holds a USDC balance from the v2-era reward slot (the previous
    ///      implementation refused to recover it) gives it back after the upgrade, after the end,
    ///      through `recoverExcessRewards` (no stake is left in it).
    function test_Recover_TheV2EraUsdcBalanceAfterTheUpgrade() public {
        WeightedStakingPoolV3WeightedMock oldImpl = new WeightedStakingPoolV3WeightedMock();
        WeightedStakingPoolV3WeightedMock old = WeightedStakingPoolV3WeightedMock(
            address(
                new LPProxy(
                    address(oldImpl),
                    abi.encodeCall(
                        WeightedStakingPoolV3WeightedMock.initialize,
                        (address(this), address(asset), address(usdcToken), start, end, voucherSigner, false)
                    )
                )
            )
        );
        usdcToken.approve(address(old), type(uint256).max);
        old.addRewards(250e6);
        vm.expectRevert(bytes("Cannot recover reward token"));
        old.recoverERC20(address(usdcToken), 250e6);

        old.upgradeToAndCall(address(new WeightedStakingPoolV3()), "");
        WeightedStakingPoolV3 upgraded = WeightedStakingPoolV3(address(old));
        assertEq(upgraded.rewardToken(), address(usdcToken), "the v2-era slot is the reward token again");
        vm.expectRevert(bytes("Cannot recover reward token"));
        upgraded.recoverERC20(address(usdcToken), 250e6);
        vm.expectRevert(bytes("Pool not ended yet"));
        upgraded.recoverExcessRewards();
        vm.warp(end);
        uint256 before = usdcToken.balanceOf(address(this));
        upgraded.recoverExcessRewards();
        assertEq(usdcToken.balanceOf(address(this)) - before, 250e6);
        assertEq(usdcToken.balanceOf(address(upgraded)), 0);
        vm.expectRevert(bytes("Nothing to recover"));
        upgraded.recoverExcessRewards();
    }

    function test_Owner_RenounceDisabledUpgradeOwnerOnly() public {
        vm.expectRevert(WeightedStakingPoolV3.RenounceDisabled.selector);
        p.renounceOwnership();
        WeightedStakingPoolV3 impl = new WeightedStakingPoolV3();
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        p.upgradeToAndCall(address(impl), "");
        _stake(alice, AMOUNT);
        p.upgradeToAndCall(address(impl), "");
        assertEq(p.totalStaked(), AMOUNT, "state survives");
    }

    function test_Owner_TwoStepHandover() public {
        p.transferOwnership(bob);
        assertEq(p.owner(), address(this));
        vm.prank(bob);
        p.acceptOwnership();
        assertEq(p.owner(), bob);
    }

    // ──────────────────────── Storage pins ─────────────────────

    function _slot(uint256 offset) internal pure returns (bytes32) {
        return bytes32(uint256(NS) + offset);
    }

    function _mapSlot(address key, uint256 offset) internal pure returns (bytes32) {
        return keccak256(abi.encode(key, _slot(offset)));
    }

    function test_Storage_TheNamespaceIsPinned() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("real.staking.storage.WeightedStakingPoolV3")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(slot, NS);
    }

    /// @dev The v2-shaped layout of the stack #6 proxy, member by member, now written again:
    ///      stakingToken 0, rewardToken 1, activationEpoch 2, endEpoch 3, poolDuration 4, signer 5,
    ///      totalStaked 6, totalWeightedStaked 7, totalAccumulatedWeight 8, totalForfeitedWeight 9,
    ///      globalLastUpdateTime 10, totalRewards 11, totalRewardsClaimed 12, totalPenalized 13,
    ///      stakes 14 (StakeInfo: amount +0, weight (holds the bonus) +1, accumulatedWeight +2,
    ///      lastUpdateTime +3), claimedRewards 15, nonces 16, migrator 17, bonusVault 18 (bytes
    ///      0..19) + rewardsWaived 18 (byte 20, never written), and the appended penaltyReceiver 19.
    function test_Storage_EveryMemberSitsInItsSlot() public {
        _stake(alice, AMOUNT); // before the cutoff: 5 % bonus
        _stakeFor(bob, 2 * AMOUNT);
        vm.warp(start + 15 days);
        vm.prank(bob);
        p.withdraw(AMOUNT);
        _fund(p, TARGET);
        vm.warp(end);
        vm.prank(alice);
        uint256 reward = p.unstake();

        assertEq(address(uint160(uint256(vm.load(address(p), _slot(0))))), address(asset), "stakingToken");
        assertEq(address(uint160(uint256(vm.load(address(p), _slot(1))))), address(usdcToken), "rewardToken");
        assertEq(uint256(vm.load(address(p), _slot(2))), start, "activationEpoch");
        assertEq(uint256(vm.load(address(p), _slot(3))), end, "endEpoch");
        assertEq(uint256(vm.load(address(p), _slot(4))), end - start, "poolDuration");
        assertEq(address(uint160(uint256(vm.load(address(p), _slot(5))))), voucherSigner, "signer");
        assertEq(uint256(vm.load(address(p), _slot(6))), AMOUNT, "totalStaked");
        assertEq(uint256(vm.load(address(p), _slot(7))), AMOUNT, "totalWeightedStaked");
        assertEq(uint256(vm.load(address(p), _slot(8))), p.totalAccumulatedWeight(), "totalAccumulatedWeight");
        assertGt(p.totalAccumulatedWeight(), 0);
        assertEq(uint256(vm.load(address(p), _slot(9))), p.totalForfeitedWeight(), "totalForfeitedWeight");
        assertGt(p.totalForfeitedWeight(), 0);
        assertEq(uint256(vm.load(address(p), _slot(10))), end, "globalLastUpdateTime");
        assertEq(uint256(vm.load(address(p), _slot(11))), 100e6, "totalRewards");
        assertEq(uint256(vm.load(address(p), _slot(12))), reward, "totalRewardsClaimed");
        assertEq(uint256(vm.load(address(p), _slot(13))), 275e18, "totalPenalized");
        bytes32 bobInfo = _mapSlot(bob, 14);
        assertEq(uint256(vm.load(address(p), bobInfo)), AMOUNT, "stakes[bob].amount");
        assertEq(uint256(vm.load(address(p), bytes32(uint256(bobInfo) + 2))), AMOUNT * 15 days, "accumulatedWeight");
        assertEq(uint256(vm.load(address(p), bytes32(uint256(bobInfo) + 3))), start + 15 days, "lastUpdateTime");
        assertEq(uint256(vm.load(address(p), _mapSlot(alice, 15))), reward, "claimedRewards[alice]");
        assertEq(uint256(vm.load(address(p), _mapSlot(alice, 16))), 1, "nonces[alice]");
        assertEq(address(uint160(uint256(vm.load(address(p), _slot(17))))), carol, "migrator");
        bytes32 word18 = vm.load(address(p), _slot(18));
        assertEq(address(uint160(uint256(word18))), address(book), "bonusVault");
        assertEq(uint256(word18) >> 160, 0, "rewardsWaived byte untouched");
        assertEq(address(uint160(uint256(vm.load(address(p), _slot(19))))), PENALTY_RECEIVER, "penaltyReceiver");
        assertEq(uint256(vm.load(address(p), _slot(20))), TARGET, "rewardTarget (appended after penaltyReceiver)");
        assertEq(uint256(vm.load(address(p), _slot(21))), 1, "payoutStarted (appended after rewardTarget)");
    }

    /// @dev The bonus sits in the member `StakeInfo.weight` (+1 in the record), its old name kept.
    function test_Storage_TheBonusIsTheOldWeightMember() public {
        _stake(alice, AMOUNT);
        assertEq(uint256(vm.load(address(p), bytes32(uint256(_mapSlot(alice, 14)) + 1))), FULL);
    }

    /// @dev A set `rewardsWaived` byte (a leftover of the db26a15 code) changes nothing.
    function test_Storage_ADirtyRewardsWaivedByteIsIgnored() public {
        _stake(alice, AMOUNT);
        vm.store(address(p), _slot(18), vm.load(address(p), _slot(18)) | bytes32(uint256(1) << 160));
        assertEq(p.bonusVault(), address(book));
        _fund(p, TARGET);
        vm.warp(end);
        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        assertEq(p.unstake(), TARGET, "the reward is paid");
        assertEq(asset.balanceOf(alice) - before, AMOUNT);
    }

    /// @dev UNSUPPORTED, pinned as a warning (reviews of 2026-12-10): a proxy running the db26a15
    ///      (weighted) implementation WITH STAKES IN IT, upgraded in place. The stored members read
    ///      back, but the new accounting does not hold: the penalty goes to a receiver that was never
    ///      written (address zero), so an early `withdraw` reverts, and `unstake` after the end needs
    ///      a reward this proxy never had. Road to Mainnet Staking is deployed on NEW proxies only;
    ///      `deploy-implementation.js` refuses this upgrade.
    function test_Storage_AnInPlaceUpgradeOfTheWeightedProxyWithStakesBreaksTheExits() public {
        WeightedStakingPoolV3WeightedMock oldImpl = new WeightedStakingPoolV3WeightedMock();
        WeightedStakingPoolV3WeightedMock old = WeightedStakingPoolV3WeightedMock(
            address(
                new LPProxy(
                    address(oldImpl),
                    abi.encodeCall(
                        WeightedStakingPoolV3WeightedMock.initialize,
                        (address(this), address(asset), address(usdcToken), start, end, voucherSigner, true)
                    )
                )
            )
        );
        V3BonusVault oldBook = _deployBonusVault(address(asset), carol, address(old), address(0));
        old.setMigrator(carol);
        old.setBonusVault(address(oldBook));
        vm.prank(alice);
        asset.approve(address(old), type(uint256).max);
        vm.prank(carol);
        asset.approve(address(old), type(uint256).max);

        bytes32 structHash = keccak256(abi.encode(old.STAKE_TYPEHASH(), alice, AMOUNT, uint256(1500), 0, FAR_DEADLINE));
        bytes memory sig = _signPoolDigest(WeightedStakingPoolV3(address(old)), voucherSignerPk, structHash);
        vm.prank(alice);
        old.stake(AMOUNT, 1500, FAR_DEADLINE, sig);
        vm.prank(carol);
        old.stakeFor(bob, 2 * AMOUNT, 1200);
        vm.warp(start + 5 days);

        old.upgradeToAndCall(address(new WeightedStakingPoolV3()), "");
        WeightedStakingPoolV3 upgraded = WeightedStakingPoolV3(address(old));

        assertEq(upgraded.stakingToken(), address(asset));
        assertEq(upgraded.rewardToken(), address(usdcToken));
        assertEq(upgraded.activationEpoch(), start);
        assertEq(upgraded.endEpoch(), end);
        assertEq(upgraded.poolDuration(), end - start);
        assertEq(upgraded.signer(), voucherSigner);
        assertEq(upgraded.migrator(), carol);
        assertEq(upgraded.bonusVault(), address(oldBook));
        assertEq(upgraded.owner(), address(this));
        assertEq(upgraded.stakes(alice), AMOUNT);
        assertEq(upgraded.stakes(bob), 2 * AMOUNT);
        assertEq(upgraded.totalStaked(), 3 * AMOUNT);
        assertEq(upgraded.nonces(alice), 1, "the nonce sequence continues");
        assertEq(upgraded.penaltyReceiver(), address(0), "the appended member was never written");

        // The exits are broken: the penalty transfer to address zero reverts the early withdraw,
        // and the reward target was never written, so the payout rule is void (a zero target reads
        // as funded).
        vm.prank(alice);
        vm.expectRevert();
        upgraded.withdraw(AMOUNT / 2);
        assertEq(upgraded.stakes(alice), AMOUNT, "the stake is still locked in");
        assertEq(upgraded.rewardTarget(), 0, "the appended target was never written");
        assertTrue(upgraded.rewardsFunded(), "a zero target makes the payout rule meaningless");
    }

    /// @dev UNSUPPORTED, pinned as a warning: a proxy running the MINIMAL pool (5b1174c, the code
    ///      live on the stack #6 and Fuji sets) with a stake in it, upgraded in place. Its reward
    ///      fields were never written: `totalWeightedStaked` and `poolDuration` are zero and the
    ///      reward token is address zero, so `withdraw` (before and in the window), `unstake` and
    ///      `emergencyUnstake` all revert and the principal is locked. New proxies only.
    function test_Storage_AnInPlaceUpgradeOfTheMinimalProxyWithAStakeLocksItsExits() public {
        WeightedStakingPoolV3 q = WeightedStakingPoolV3(
            address(
                new LPProxy(
                    address(new WeightedStakingPoolV3At5b1174c()),
                    abi.encodeCall(
                        WeightedStakingPoolV3At5b1174c.initialize,
                        (address(this), address(asset), start, end, voucherSigner)
                    )
                )
            )
        );
        q.setMigrator(carol);
        vm.prank(carol);
        asset.approve(address(q), type(uint256).max);
        vm.prank(carol);
        q.stakeFor(alice, AMOUNT);

        q.upgradeToAndCall(address(new WeightedStakingPoolV3()), "");
        assertEq(q.rewardToken(), address(0), "never written by the minimal pool");
        assertEq(q.totalWeightedStaked(), 0);
        assertEq(q.poolDuration(), 0);

        vm.prank(alice);
        vm.expectRevert(); // totalWeightedStaked underflows
        q.withdraw(AMOUNT);
        vm.warp(start + 1 days);
        vm.prank(alice);
        vm.expectRevert(); // division by a zero poolDuration, or the underflow
        q.withdraw(AMOUNT);
        vm.warp(end);
        vm.prank(alice);
        vm.expectRevert(); // totalWeightedStaked underflows
        q.unstake();
        vm.prank(alice);
        vm.expectRevert(); // totalWeightedStaked underflows
        q.emergencyUnstake();
        assertEq(q.stakes(alice), AMOUNT, "the principal is locked");
    }

    // ──────────────────────── Reward, weight and penalty (2026-12-10) ─

    uint256 internal constant DAY = 1 days;

    /// @dev Worked example 1 of the brief: a wallet with 100 principal + 10 bonus withdraws 50 on
    ///      day 45 of a 90-day window. Built-up weight 110 x 45 = 4,950 (day units); forfeited
    ///      4,950 x 60 / 110 = 2,700; it keeps 2,250 (= 50 x 45) and continues at rate 50. Penalty
    ///      5 % + 45 % x 45/90 = 27.5 %: it receives 36.25, 13.75 go to the penalty receiver. At the
    ///      end it holds 2,250 + 50 x 45 = 4,500.
    function test_Example_AWithdrawalOfHalfOnDay45() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.warp(s);
        vm.startPrank(carol);
        q.stakeFor(alice, 100e18);
        b.reserve(alice, 10e18, uint64(e), 1);
        vm.stopPrank();
        assertEq(q.totalWeightedStaked(), 110e18);

        vm.warp(s + 45 * DAY);
        assertEq(q.getUserWeight(alice), 4_950e18 * DAY);
        assertEq(q.getCurrentPenaltyPct(), 2750);
        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.Withdrawn(alice, 50e18, 2_700e18 * DAY, 13.75e18);
        vm.prank(alice);
        q.withdraw(50e18);

        assertEq(asset.balanceOf(alice) - before, 36.25e18, "36.25 to the wallet");
        assertEq(asset.balanceOf(PENALTY_RECEIVER), 13.75e18, "13.75 to the penalty receiver");
        (uint256 amount, uint256 bonus, uint256 w,) = q.stakeInfo(alice);
        assertEq(amount, 50e18);
        assertEq(bonus, 0, "the whole bonus is forfeited");
        assertEq(w, 2_250e18 * DAY, "it keeps 50 x 45");
        assertEq(q.totalWeightedStaked(), 50e18, "it continues at rate 50");
        assertEq(q.totalForfeitedWeight(), 2_700e18 * DAY);
        assertEq(_v3Of(b, alice), 0);

        vm.warp(e);
        assertEq(q.getUserWeight(alice), 4_500e18 * DAY);
        assertEq(q.getTotalEffectiveWeight(), 4_500e18 * DAY);
    }

    /// @dev Worked example 2 of the brief (75,000 USDC, 90 days): X moves 100 with a 10 % option
    ///      on day 0 (rate 110), Y stakes 100 directly on day 0 (5 %, rate 105), Z stakes 100 on
    ///      day 61 (the cutoff: no bonus, 29 days). Weights 9,900 / 9,450 / 2,900, total 22,250.
    ///      Rewards X 33,370.79, Y 31,853.93, Z 9,775.28 USDC (rounded down to the micro-USDC).
    function test_Example_ThreeWalletsShare75000Usdc() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        address x = alice;
        address y = bob;
        address z = stranger;
        vm.prank(z);
        asset.approve(address(q), type(uint256).max);
        vm.warp(s);
        vm.startPrank(carol);
        q.stakeFor(x, 100e18);
        b.reserve(x, 10e18, uint64(e), 1);
        vm.stopPrank();
        _stakeOn(q, y, 100e18);
        vm.warp(s + 61 * DAY);
        assertEq(q.previewStakeBonus(100e18), 0, "day 61 is the cutoff");
        _stakeOn(q, z, 100e18);
        _fund(q, 75_000e6);

        vm.warp(e);
        assertEq(q.getUserWeight(x), 9_900e18 * DAY);
        assertEq(q.getUserWeight(y), 9_450e18 * DAY);
        assertEq(q.getUserWeight(z), 2_900e18 * DAY);
        assertEq(q.getTotalEffectiveWeight(), 22_250e18 * DAY);
        assertEq(q.getPendingReward(x), 33_370_786_516);

        uint256[3] memory expected = [uint256(33_370_786_516), 31_853_932_584, 9_775_280_898];
        address[3] memory who = [x, y, z];
        uint256 paid;
        for (uint256 i = 0; i < 3; ++i) {
            uint256 before = usdcToken.balanceOf(who[i]);
            vm.prank(who[i]);
            assertEq(q.unstake(), expected[i]);
            assertEq(usdcToken.balanceOf(who[i]) - before, expected[i]);
            assertEq(q.claimedRewards(who[i]), expected[i]);
            paid += expected[i];
        }
        assertEq(q.totalRewardsClaimed(), paid);
        assertEq(75_000e6 - paid, 2, "two micro-USDC of rounding stay in the pool");
        assertEq(usdcToken.balanceOf(address(q)), 2);
        vm.expectRevert(bytes("Nothing to recover"));
        q.recoverExcessRewards(); // still counted as owed
    }

    /// @dev The curve: 50 % at the activation (day 0), 27.5 % on day 45, 5 % (rounded down) one
    ///      second before the end, zero before the activation and from the end on.
    function test_Penalty_TheCurveAtDay0Day45AndJustBeforeTheEnd() public {
        (WeightedStakingPoolV3 q,, uint256 s, uint256 e) = _campaign90();
        _stakeOn(q, alice, 100e18);
        assertEq(q.getCurrentPenaltyPct(), 0, "before the activation");
        assertEq(q.getCurrentPenalty(alice), 0);
        vm.warp(s);
        assertEq(q.getCurrentPenaltyPct(), 5000);
        assertEq(q.getCurrentPenalty(alice), 50e18);
        vm.warp(s + 45 * DAY);
        assertEq(q.getCurrentPenaltyPct(), 2750);
        assertEq(q.getCurrentPenalty(alice), 27.5e18);
        vm.warp(e - 1);
        assertEq(q.getCurrentPenaltyPct(), 500, "5 % and 45 % x 1 / 7,776,000 s, rounded down");
        uint256 lastSecond = Math.mulDiv(100e18, 4500 * 1 + 500 * 90 * DAY, 90 * DAY * 10000);
        assertEq(q.getCurrentPenalty(alice), lastSecond);
        assertGt(lastSecond, 5e18, "a hair above 5 %");

        uint256 before = asset.balanceOf(alice);
        vm.prank(alice);
        q.withdraw(100e18);
        assertEq(asset.balanceOf(alice) - before, 100e18 - lastSecond);
        assertEq(asset.balanceOf(PENALTY_RECEIVER), lastSecond);
        vm.warp(e);
        assertEq(q.getCurrentPenaltyPct(), 0, "from the end on");
    }

    function test_Penalty_AtTheActivationSecondIsFiftyPercent() public {
        (WeightedStakingPoolV3 q,, uint256 s,) = _campaign90();
        _stakeOn(q, alice, 100e18);
        vm.warp(s);
        vm.prank(alice);
        q.withdraw(100e18);
        assertEq(asset.balanceOf(PENALTY_RECEIVER), 50e18);
        assertEq(q.totalPenalized(), 50e18);
    }

    /// @dev Before the activation: the principal in full, no forfeited weight, bonus to zero.
    function test_Withdraw_BeforeTheActivationNoPenaltyNoForfeiture() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s,) = _campaign90();
        _stakeOn(q, alice, 100e18);
        vm.warp(s - 1);
        uint256 before = asset.balanceOf(alice);
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.Withdrawn(alice, 40e18, 0, 0);
        vm.prank(alice);
        q.withdraw(40e18);
        assertEq(asset.balanceOf(alice) - before, 40e18);
        assertEq(q.totalForfeitedWeight(), 0);
        assertEq(q.totalPenalized(), 0);
        assertEq(q.totalWeightedStaked(), 60e18, "the bonus left the rate");
        assertEq(_v3Of(b, alice), 0);
    }

    /// @dev Partial withdrawal keeps the weight of what stays and its rate continues; a later stake
    ///      in the window earns a new bonus at the full rate.
    function test_Withdraw_PartialKeepsTheRemainingWeightAndRate() public {
        (WeightedStakingPoolV3 q,, uint256 s, uint256 e) = _campaign90();
        vm.warp(s);
        vm.prank(carol);
        q.stakeFor(alice, 400e18);
        vm.prank(carol);
        q.stakeFor(bob, 100e18);
        vm.warp(s + 30 * DAY);
        vm.prank(alice);
        q.withdraw(100e18);
        (uint256 amount,, uint256 w,) = q.stakeInfo(alice);
        assertEq(amount, 300e18);
        assertEq(w, 300e18 * 30 * DAY, "three quarters of 400 x 30 days");
        assertEq(q.totalForfeitedWeight(), 100e18 * 30 * DAY);
        vm.warp(e);
        assertEq(q.getUserWeight(alice), 300e18 * 90 * DAY);
        assertEq(q.getTotalEffectiveWeight(), 300e18 * 90 * DAY + 100e18 * 90 * DAY);
    }

    /// @dev The forfeiture rounds UP: 1 wei of principal out of a rate of 3 with weight 10
    ///      forfeits ceil(10 / 3) = 4 (not 3), and the wallet keeps 6.
    function test_Withdraw_TheForfeitureRoundsUp() public {
        (WeightedStakingPoolV3 q,, uint256 s,) = _campaign90();
        vm.warp(s);
        vm.prank(carol);
        q.stakeFor(alice, 2);
        vm.warp(s + 5); // weight 2 x 5 = 10
        vm.prank(carol);
        q.stakeFor(alice, 1); // rate 3
        vm.prank(alice);
        q.withdraw(1);
        assertEq(q.totalForfeitedWeight(), 4);
        (,, uint256 w,) = q.stakeInfo(alice);
        assertEq(w, 6);
        assertEq(q.getTotalEffectiveWeight(), 6);
    }

    // ── The burn day ──

    /// @dev A delivery on day 10 for a burn on day 3: 107 x 7 days of weight are added at once
    ///      (principal 100 by `stakeFor`, bonus 7 by `creditBonus` through the vault's `reserve`).
    function test_BurnTime_DatesTheStakeAndTheBonusBackToTheBurn() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.warp(s + 10 * DAY);
        vm.startPrank(carol);
        q.recordBurnTime(alice, s + 3 * DAY);
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.WeightBackdated(alice, 100e18, s + 3 * DAY, 100e18 * 7 * DAY);
        q.stakeFor(alice, 100e18);
        b.reserve(alice, 7e18, uint64(e), 1);
        vm.stopPrank();
        assertEq(q.getUserWeight(alice), 107e18 * 7 * DAY);
        assertEq(q.getTotalEffectiveWeight(), 107e18 * 7 * DAY);
        assertEq(q.totalAccumulatedWeight(), 107e18 * 7 * DAY, "added to the total once");
        vm.warp(e);
        assertEq(q.getUserWeight(alice), 107e18 * 87 * DAY);
        assertEq(q.getTotalEffectiveWeight(), 107e18 * 87 * DAY);
    }

    /// @dev Clamped to the window: a burn before the activation counts from the activation; a
    ///      delivery before the activation adds nothing; a burn in the future adds nothing.
    function test_BurnTime_ClampedToTheWindow() public {
        (WeightedStakingPoolV3 q,, uint256 s,) = _campaign90();
        vm.startPrank(carol);
        q.recordBurnTime(alice, 1); // long before the activation
        q.stakeFor(alice, 100e18); // before the activation
        assertEq(q.totalAccumulatedWeight(), 0, "nothing before the activation");
        vm.warp(s + 4 * DAY);
        q.stakeFor(alice, 100e18); // the burn was before the activation: from the activation
        assertEq(q.getUserWeight(alice), 100e18 * 4 * DAY + 100e18 * 4 * DAY);
        q.recordBurnTime(bob, block.timestamp + 1);
        q.stakeFor(bob, 100e18);
        assertEq(q.getUserWeight(bob), 0, "a burn after now adds nothing");
        vm.stopPrank();
        assertEq(q.getTotalEffectiveWeight(), q.getUserWeight(alice) + q.getUserWeight(bob));
    }

    /// @dev A direct `stake` never reads a burn time, even one recorded for the same wallet in the
    ///      same transaction; and a burn time recorded for one wallet dates no other wallet.
    function test_BurnTime_ADirectStakeHasNoneAndItIsPerHolder() public {
        (WeightedStakingPoolV3 q,, uint256 s,) = _campaign90();
        vm.warp(s + 10 * DAY);
        vm.prank(carol);
        q.recordBurnTime(alice, s);
        _stakeOn(q, alice, 100e18);
        assertEq(q.getUserWeight(alice), 0, "the direct stake counts from now");
        vm.prank(carol);
        q.stakeFor(bob, 100e18);
        assertEq(q.getUserWeight(bob), 0, "alice's burn time is not bob's");
        assertEq(q.totalAccumulatedWeight(), 0);
    }

    function test_BurnTime_OnlyTheMigrator() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotMigrator.selector, stranger, carol));
        p.recordBurnTime(alice, 1);
        vm.prank(address(book));
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotMigrator.selector, address(book), carol));
        p.recordBurnTime(alice, 1);
    }

    // ── creditBonus ──

    function test_CreditBonus_OnlyTheLinkedBonusVault() public {
        bytes memory byCarol =
            abi.encodeWithSelector(WeightedStakingPoolV3.NotBonusVault.selector, carol, address(book));
        vm.prank(carol); // the migrator may not credit directly
        vm.expectRevert(byCarol);
        p.creditBonus(alice, 1);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotBonusVault.selector, stranger, address(book)));
        p.creditBonus(alice, 1);

        WeightedStakingPoolV3 q = _unlinkedPool();
        vm.prank(address(book));
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.NotBonusVault.selector, address(book), address(0)));
        q.creditBonus(alice, 1);
    }

    function test_CreditBonus_Rejections() public {
        vm.startPrank(address(book));
        vm.expectRevert(bytes("Invalid user"));
        p.creditBonus(address(0), 1);
        vm.expectRevert(bytes("Amount must be > 0"));
        p.creditBonus(alice, 0);
        vm.warp(end);
        vm.expectRevert(bytes("Pool has ended"));
        p.creditBonus(alice, 1);
        vm.stopPrank();
    }

    /// @dev The vault's `reserve` (the migrator's route) credits the rate; `reserveLp` does not.
    function test_CreditBonus_ThroughTheVaultReserveButNotReserveLp() public {
        _stakeFor(alice, AMOUNT);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.BonusCredited(alice, 100e18);
        vm.startPrank(carol);
        book.reserve(alice, 100e18, uint64(end), 1);
        book.reserveLp(9, alice, 70e18, uint64(end));
        vm.stopPrank();
        (, uint256 bonus,,) = p.stakeInfo(alice);
        assertEq(bonus, 100e18);
        assertEq(p.totalWeightedStaked(), AMOUNT + 100e18);
    }

    /// @dev A credit mid-window counts from the credit on, never backwards (the checkpoint).
    function test_CreditBonus_CountsFromNowOn() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        vm.warp(start + 10 days);
        vm.prank(carol);
        book.reserve(alice, 100e18, uint64(end), 1);
        vm.warp(start + 20 days);
        assertEq(p.getUserWeight(alice), AMOUNT * 20 days + 100e18 * 10 days);
    }

    // ── Rewards ──

    /// @dev The owner's rule of 2026-12-10: the reward pool is filled up to its target, in any
    ///      number of parts, before and after the end; never above it, never zero.
    function test_AddRewards_UpToTheTargetInPartsBeforeAndAfterTheEnd() public {
        vm.expectRevert(bytes("Amount must be > 0"));
        p.addRewards(0);
        usdcToken.approve(address(p), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetExceeded.selector, TARGET + 1, TARGET));
        p.addRewards(TARGET + 1);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.RewardsAdded(40e6, 40e6);
        p.addRewards(40e6);
        assertFalse(p.rewardsFunded());
        vm.warp(end + 3 days);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetExceeded.selector, TARGET + 1, TARGET));
        p.addRewards(60e6 + 1);
        p.addRewards(59e6);
        assertFalse(p.rewardsFunded(), "99 of 100");
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.RewardsAdded(1e6, TARGET);
        p.addRewards(1e6);
        assertTrue(p.rewardsFunded());
        assertEq(p.totalRewards(), TARGET);
        assertEq(usdcToken.balanceOf(address(p)), TARGET);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetExceeded.selector, TARGET + 1, TARGET));
        p.addRewards(1);
    }

    // ── setRewardTarget (code review of 2026-12-10) ──

    function test_SetRewardTarget_Refusals() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        p.setRewardTarget(50e6);
        vm.expectRevert(WeightedStakingPoolV3.ZeroRewardTarget.selector);
        p.setRewardTarget(0);
        _fund(p, 60e6);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetBelowFunded.selector, 59e6, 60e6));
        p.setRewardTarget(59e6);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.RewardTargetSet(TARGET, 80e6);
        p.setRewardTarget(80e6);
        assertEq(p.rewardTarget(), 80e6);
    }

    /// @dev Lowering the target to the funded total after the end opens the payout with the shares
    ///      of the funded total; raising it again before any payment closes it; after the first
    ///      payment the target is frozen.
    function test_SetRewardTarget_LowerOpensRaiseClosesFrozenAfterAPayment() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _stakeFor(bob, 3 * AMOUNT);
        _fund(p, 40e6);
        vm.warp(end + 1 days);
        assertFalse(p.rewardsFunded());
        p.setRewardTarget(40e6);
        assertTrue(p.rewardsFunded(), "a target equal to the funded total funds the pool");
        p.setRewardTarget(90e6);
        assertFalse(p.rewardsFunded(), "raised again before any payment: closed");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardsNotFunded.selector, 40e6, 90e6));
        p.claimReward();
        vm.prank(alice);
        assertEq(p.unstake(), 0, "the principal only while closed");

        p.setRewardTarget(40e6);
        vm.prank(alice);
        assertEq(p.claimReward(), 10e6, "a quarter of 40");
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetFrozen.selector, 10e6));
        p.setRewardTarget(90e6);
        vm.prank(bob);
        assertEq(p.unstake(), 30e6, "three quarters of 40, principal and reward together");
        assertEq(usdcToken.balanceOf(address(p)), 0);
    }

    /// @dev Security re-check of 2026-12-10 (the reviewer's sequence): a payout whose reward rounds
    ///      to zero still starts the payout (`payoutStarted()`), so the target is frozen from then
    ///      on and the small wallet's share can never be taken from it by a raised target.
    function test_SetRewardTarget_AZeroPaymentFreezesTheTarget() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _stakeFor(bob, 1e9); // tiny next to alice
        _fund(p, 1); // one base unit
        vm.warp(end);
        p.setRewardTarget(1);
        assertTrue(p.rewardsFunded());
        assertFalse(p.payoutStarted());
        vm.prank(bob);
        assertEq(p.unstake(), 0, "bob's share of 1 unit rounds to 0");
        assertEq(p.totalRewardsClaimed(), 0, "nothing counted as paid");
        assertTrue(p.payoutStarted(), "but the payout has started");
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardTargetFrozen.selector, 0));
        p.setRewardTarget(TARGET);
        assertEq(p.rewardTarget(), 1);
    }

    /// @dev The owner's three cases on the worked example (75,000 USDC target, 90 days): with 1 USDC
    ///      and with 74,999 USDC in the pool `unstake` returns the principal and pays no USDC, and
    ///      `claimReward` reverts. Once the pool reaches 75,000 a wallet that already took its
    ///      principal claims its exact share, a wallet still staked gets both from `unstake`, and the
    ///      shares are those of a pool funded in full from the start.
    function test_RewardTarget_TheOwnersThreeCases() public {
        (WeightedStakingPoolV3 q, V3BonusVault b, uint256 s, uint256 e) = _campaign90();
        vm.prank(stranger);
        asset.approve(address(q), type(uint256).max);
        vm.warp(s);
        vm.startPrank(carol);
        q.stakeFor(alice, 100e18);
        b.reserve(alice, 10e18, uint64(e), 1);
        vm.stopPrank();
        _stakeOn(q, bob, 100e18);
        vm.warp(s + 61 * DAY);
        _stakeOn(q, stranger, 100e18);

        _fund(q, 1e6);
        vm.warp(e);
        bytes memory notFunded = abi.encodeWithSelector(WeightedStakingPoolV3.RewardsNotFunded.selector, 1e6, 75_000e6);
        vm.prank(alice);
        vm.expectRevert(notFunded);
        q.claimReward();
        uint256 aliceAsset = asset.balanceOf(alice);
        uint256 aliceUsdc = usdcToken.balanceOf(alice);
        uint256 aliceWeight = q.getUserWeight(alice);
        uint256 total = q.getTotalEffectiveWeight();
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.Unstaked(alice, 100e18, 0, 0, aliceWeight, total);
        vm.prank(alice);
        assertEq(q.unstake(), 0, "1 USDC: the principal only");
        assertEq(asset.balanceOf(alice) - aliceAsset, 100e18);
        assertEq(usdcToken.balanceOf(alice), aliceUsdc, "no USDC");
        assertEq(q.getUserWeight(alice), aliceWeight, "the claim is kept");

        _fund(q, 74_998e6);
        assertEq(q.totalRewards(), 74_999e6);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(WeightedStakingPoolV3.RewardsNotFunded.selector, 74_999e6, 75_000e6));
        q.claimReward();
        vm.prank(bob);
        assertEq(q.unstake(), 0, "74,999 USDC: the principal only");
        assertEq(usdcToken.balanceOf(address(q)), 74_999e6, "the USDC is locked, not lost");

        _fund(q, 1e6);
        assertTrue(q.rewardsFunded());
        assertEq(q.getTotalEffectiveWeight(), total, "the denominator never moved");
        vm.expectEmit(address(q));
        emit WeightedStakingPoolV3.RewardClaimed(alice, 33_370_786_516, aliceWeight, total);
        vm.prank(alice);
        assertEq(q.claimReward(), 33_370_786_516, "X: the share of a pool funded from the start");
        vm.prank(bob);
        assertEq(q.claimReward(), 31_853_932_584, "Y");
        uint256 zUsdc = usdcToken.balanceOf(stranger);
        vm.prank(stranger);
        assertEq(q.unstake(), 9_775_280_898, "Z, still staked: principal and reward in one call");
        assertEq(usdcToken.balanceOf(stranger) - zUsdc, 9_775_280_898);
        assertEq(q.totalRewardsClaimed(), 33_370_786_516 + 31_853_932_584 + 9_775_280_898);

        vm.prank(alice);
        vm.expectRevert(bytes("Nothing to claim"));
        q.claimReward();
        vm.prank(stranger);
        vm.expectRevert(bytes("Nothing to claim"));
        q.claimReward();
    }

    /// @dev No double payment in any order: claim then unstake, unstake then claim, emergency then
    ///      claim, and each second call pays nothing.
    function test_RewardTarget_NoDoublePaymentInAnyOrder() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _stakeFor(bob, AMOUNT);
        _stakeFor(stranger, 2 * AMOUNT);
        _fund(p, TARGET);
        vm.warp(end);
        // alice: claim first (still staked), then unstake: the principal and no second reward.
        vm.prank(alice);
        assertEq(p.claimReward(), 25e6);
        assertEq(p.stakes(alice), AMOUNT, "claimReward leaves the principal");
        uint256 aliceUsdc = usdcToken.balanceOf(alice);
        vm.prank(alice);
        assertEq(p.unstake(), 0, "no second reward");
        assertEq(usdcToken.balanceOf(alice), aliceUsdc);
        // bob: unstake (funded: principal and reward), then claim: nothing.
        vm.prank(bob);
        assertEq(p.unstake(), 25e6);
        vm.prank(bob);
        vm.expectRevert(bytes("Nothing to claim"));
        p.claimReward();
        // stranger: emergency (principal only, claim kept), then claim once.
        uint256 sUsdc = usdcToken.balanceOf(stranger);
        vm.prank(stranger);
        p.emergencyUnstake();
        assertEq(usdcToken.balanceOf(stranger), sUsdc, "emergency pays no USDC");
        vm.prank(stranger);
        assertEq(p.claimReward(), 50e6, "the emergency leaver keeps its claim");
        vm.prank(stranger);
        vm.expectRevert(bytes("Nothing to claim"));
        p.claimReward();
        assertEq(p.totalRewardsClaimed(), TARGET);
        assertEq(usdcToken.balanceOf(address(p)), 0);
    }

    function test_ClaimReward_Rejections() public {
        _stakeFor(alice, AMOUNT);
        _fund(p, TARGET);
        vm.prank(alice);
        vm.expectRevert(bytes("Pool not ended yet"));
        p.claimReward();
        vm.warp(end);
        vm.prank(stranger);
        vm.expectRevert(bytes("Nothing to claim"));
        p.claimReward();
    }

    /// @dev Three equal weights share 100 USDC: 33.333333 each, rounded down; one unit stays
    ///      locked for good (it is still counted as owed: `totalRewards - totalRewardsClaimed`).
    function test_Unstake_RewardRoundsDown() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _stakeFor(bob, AMOUNT);
        _stakeFor(stranger, AMOUNT);
        _fund(p, TARGET);
        vm.warp(end);
        assertEq(p.getPendingReward(alice), 33_333_333);
        vm.prank(alice);
        assertEq(p.unstake(), 33_333_333);
        vm.prank(bob);
        assertEq(p.unstake(), 33_333_333);
        vm.prank(stranger);
        assertEq(p.unstake(), 33_333_333);
        assertEq(p.totalRewardsClaimed(), 99_999_999);
        assertEq(usdcToken.balanceOf(address(p)), 1);
        vm.expectRevert(bytes("Nothing to recover"));
        p.recoverExcessRewards();
    }

    /// @dev `emergencyUnstake` pays the principal only and forfeits nothing: the wallet keeps its
    ///      claim, the other wallet gets its own share, nothing is left over.
    function test_EmergencyUnstake_KeepsItsClaim() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _stakeFor(bob, AMOUNT);
        _fund(p, TARGET);
        vm.warp(end);
        uint256 total = p.getTotalEffectiveWeight();
        uint256 weight = p.getUserWeight(alice);
        uint256 usdcBefore = usdcToken.balanceOf(alice);
        vm.prank(alice);
        p.emergencyUnstake();
        assertEq(usdcToken.balanceOf(alice), usdcBefore, "no reward");
        assertEq(p.getTotalEffectiveWeight(), total, "nothing forfeited");
        assertEq(p.totalForfeitedWeight(), 0);
        assertEq(p.getUserWeight(alice), weight, "the claim is kept");
        vm.expectRevert(bytes("Nothing to recover"));
        p.recoverExcessRewards();
        vm.prank(bob);
        assertEq(p.unstake(), 50e6, "half");
        vm.prank(alice);
        assertEq(p.claimReward(), 50e6, "half");
        assertEq(usdcToken.balanceOf(address(p)), 0);
    }

    /// @dev After the end only the balance above what is still owed (`totalRewards -
    ///      totalRewardsClaimed`) can be recovered, funded or not, staked or already left.
    function test_RecoverExcessRewards_OnlyAboveTheOutstanding() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _fund(p, TARGET);
        vm.expectRevert(bytes("Pool not ended yet"));
        p.recoverExcessRewards();
        vm.warp(end);
        usdcToken.transfer(address(p), 7e6); // a plain transfer on top of the pool
        p.recoverExcessRewards();
        assertEq(usdcToken.balanceOf(address(p)), TARGET);
        vm.prank(alice);
        assertEq(p.unstake(), TARGET);
        vm.expectRevert(bytes("Nothing to recover"));
        p.recoverExcessRewards();
    }

    /// @dev Before the target, a wallet that took its principal still has the whole locked pool
    ///      owed to it: nothing of it is recoverable.
    function test_RecoverExcessRewards_ProtectsALockedPoolAfterTheWalletsLeft() public {
        vm.warp(start);
        _stakeFor(alice, AMOUNT);
        _fund(p, 60e6);
        vm.warp(end);
        vm.prank(alice);
        assertEq(p.unstake(), 0);
        assertEq(p.totalStaked(), 0);
        vm.expectRevert(bytes("Nothing to recover"));
        p.recoverExcessRewards();
        _fund(p, 40e6);
        vm.prank(alice);
        assertEq(p.claimReward(), TARGET);
    }

    /// @dev The views mid-window: weight, total, pending reward.
    function test_Views_MidWindow() public {
        vm.warp(start);
        _stakeFor(alice, 300e18);
        _stakeFor(bob, 100e18);
        _fund(p, TARGET);
        vm.warp(start + 10 days);
        assertEq(p.getUserWeight(alice), 300e18 * 10 days);
        assertEq(p.getTotalEffectiveWeight(), 400e18 * 10 days);
        assertEq(p.getPendingReward(alice), 75e6);
        assertEq(p.getPendingReward(bob), 25e6);
        assertEq(p.getPendingReward(stranger), 0);
        assertEq(p.getCurrentPenalty(stranger), 0);
    }

    /// @dev Every change emits the wallet's and the global state.
    function test_Events_StakeUpdatedAndGlobalUpdated() public {
        vm.warp(start);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.StakeUpdated(alice, AMOUNT, 0, 0, start);
        vm.expectEmit(address(p));
        emit WeightedStakingPoolV3.GlobalUpdated(AMOUNT, AMOUNT, 0, 0, 0, 0, start);
        _stakeFor(alice, AMOUNT);
    }
}
