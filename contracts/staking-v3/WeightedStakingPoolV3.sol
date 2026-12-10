// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/utils/cryptography/EIP712Upgradeable.sol";

import "./interfaces/IStakingV3.sol";

/**
 * @title WeightedStakingPoolV3
 * @notice The $ASSET staking pool of Road to Mainnet Staking (the staking v3 campaign). Since the
 *         correction of 2026-12-10 it pays a USDC reward pool again, split after the end by
 *         weight, and charges a penalty for leaving early, like the earlier campaign's
 *         `WeightedStakingPool`, WITHOUT the signed multiplier: a wallet's weight is its
 *         (principal + loyalty bonus) x the seconds it stays inside the window.
 *
 *  THE RATE. A wallet's rate is `amount + bonus`: its $ASSET principal plus the loyalty bonus that
 *  belongs to the stake. The bonus $ASSET itself is reserved and paid by the `V3BonusVault` after
 *  `endEpoch`; here it only counts for the weight. It is credited in two ways:
 *    - a direct {stake} before {bonusCutoff} adds its own new-stake bonus (`STAKE_BONUS_BPS`, 5 %)
 *      to `bonus` and reserves the same amount in the vault (`reserveStake`);
 *    - the migrator's routes reserve their bonus in the vault (`reserve`), and the vault then calls
 *      {creditBonus} here. The LP part of a "join LP" bonus (`reserveLp`) is NOT credited.
 *  `totalWeightedStaked` is the sum of every wallet's rate.
 *
 *  THE WEIGHT. Weight accumulates as rate x seconds inside `[activationEpoch, endEpoch]`
 *  ({_effectiveTime} clamps the clock to that window). Every change first checkpoints the global
 *  and the wallet's accumulator (`_updateGlobal(); _updateUser(user)`), so no change counts
 *  backwards. There is no multiplier and no signed weight.
 *
 *  THE BURN DAY. A wallet that moves from Ethereum is weighted from the time of its burn: the
 *  migrator's delivery module records the burn time of the holder for the current transaction
 *  ({recordBurnTime}, transient storage, EIP-1153), and while it is set {stakeFor} and
 *  {creditBonus} add `delta x (min(now, endEpoch) - max(burnTime, activationEpoch))` (when
 *  positive) to the wallet's and to the total accumulated weight, `delta` being the amount added.
 *  A direct {stake} never reads it.
 *
 *  THE REWARD. The owner (the timelock) funds the pool in `rewardToken` (USDC) with {addRewards},
 *  in any number of parts, before or after the end, up to `rewardTarget` and never above it. The
 *  USDC is paid only once the pool holds its FULL target ({rewardsFunded}); a wallet's share is
 *  `totalRewards x walletWeight / totalEffectiveWeight`, where the effective total is the
 *  accumulated total less the forfeited weight. After the end {unstake} ALWAYS returns the whole
 *  principal; it also pays the share when the pool is funded, otherwise the wallet keeps its final
 *  weight as its claim. {claimReward} pays a kept claim once the pool is funded, whether the
 *  principal is still staked or already taken. {emergencyUnstake} after the end pays the principal
 *  only, forfeits nothing and keeps the claim for {claimReward}. A wallet is paid once (its weight
 *  is cleared, the denominator never shrinks). {setRewardTarget} (owner) moves the target until the
 *  payout starts ({payoutStarted}, the first payout, a zero one included), never to zero and never
 *  below `totalRewards`. {recoverExcessRewards} moves only what is above `totalRewards -
 *  totalRewardsClaimed`.
 *
 *  LEAVING EARLY. {withdraw} before `endEpoch`, any amount:
 *    - from `activationEpoch` on, a penalty on the withdrawn $ASSET falling in a straight line from
 *      50 % ({MAX_PENALTY_BPS}) at the activation to 5 % ({MIN_PENALTY_BPS}) at the end, sent to
 *      {penaltyReceiver} in the staking token; the wallet receives `amount - penalty`;
 *    - from `activationEpoch` on, the weight of the withdrawn principal and of the whole bonus is
 *      forfeited: `ceil(accumulatedWeight x (amount + bonus) / (principal + bonus))`, added to
 *      `totalForfeitedWeight`, so the other wallets share the reward;
 *    - always, the wallet's whole `bonus` here becomes 0 and the bonus vault is told through
 *      `onEarlyExit(user)` (fail closed), which forfeits the locked reservation of the stake. The
 *      LP part of a bonus is NOT touched (decision of 2026-12-10).
 *    Before the activation there is no penalty and no weight to forfeit.
 *
 *  THE 30-DAY BONUS RULE (2026-11-17). Every way into the campaign earns its FULL bonus rate when
 *  `block.timestamp < bonusCutoff()` and NOTHING from then on. `bonusCutoff()` is
 *  `endEpoch - (BONUS_MIN_DAYS_LEFT - 1) days` = `endEpoch - 29 days`. The migrator reads the cutoff
 *  from this pool, so {BONUS_MIN_DAYS_LEFT} is the one place the 30 is written.
 *
 *  THE BONUS VAULT LINK. While the window is open (`block.timestamp < endEpoch`) a linked bonus
 *  vault cannot be unlinked or replaced ({BonusVaultLocked}). Linking one from zero is allowed.
 *
 *  STORAGE. The ERC-7201 namespace keeps the v2-shaped layout of the Sepolia stack #6 proxy, and
 *  the reward, weight and penalty fields are written again under their old names and slots.
 *  `StakeInfo.weight` holds the loyalty bonus (old name kept, see the struct). `penaltyReceiver`,
 *  `rewardTarget` and `payoutStarted` are appended at the end. The contract is deployed on NEW
 *  proxies only: a proxy upgraded to it while holding stakes would not have them in its totals
 *  (and its exits can lock); the deploy tools refuse that upgrade.
 *
 *  ADMIN: owner (the timelock) only — upgrades, `setSigner`, `setMigrator`, `setBonusVault`,
 *  `addRewards`, `setRewardTarget`, `recoverExcessRewards`, `recoverERC20` (not the reward token; of the staking
 *  token only the surplus above {totalStaked}). Ownership is two-step and `renounceOwnership`
 *  reverts (it would freeze the upgrade path).
 */
contract WeightedStakingPoolV3 is
    Initializable,
    UUPSUpgradeable,
    Ownable2StepUpgradeable,
    EIP712Upgradeable,
    ReentrancyGuardTransient
{
    using SafeERC20 for IERC20;

    // ──────────────────────── Structures ────────────────────────

    struct StakeInfo {
        /// The wallet's staked principal.
        uint256 amount;
        /// THE LOYALTY BONUS that belongs to the stake: counts in the rate, paid by the bonus vault.
        /// It keeps the old member name `weight` (the db26a15 multiplier) on purpose: the upgrades
        /// validator does not read a rename annotation on a member of a struct in a mapping, so a
        /// renamed member fails the layout check of the recorded manifests. The views call it
        /// `bonus` ({stakeInfo}, {StakeUpdated}).
        uint256 weight;
        /// The wallet's weight (rate x seconds) up to `lastUpdateTime`, less what it forfeited.
        uint256 accumulatedWeight;
        /// The effective time of the wallet's last checkpoint.
        uint256 lastUpdateTime;
    }

    // ──────────────────────── Constants ────────────────────────

    bytes32 public constant STAKE_VOUCHER_TYPEHASH =
        keccak256("StakeVoucher(address user,uint256 nonce,uint256 deadline)");

    /// @notice The new-stake bonus rate of a direct {stake}, in basis points (5 %): paid in full
    ///         before {bonusCutoff}, not at all from it on ({previewStakeBonus}).
    uint16 public constant STAKE_BONUS_BPS = 500;

    /// @notice The fewest whole days left (`endEpoch - block.timestamp`, rounded up) at which an
    ///         entry still earns its bonus, for a direct stake and for every migrator route alike
    ///         (rule of 2026-11-17). The only place this number is written.
    uint256 public constant BONUS_MIN_DAYS_LEFT = 30;

    /// @notice The early-withdrawal penalty at `activationEpoch` (50 %).
    uint256 public constant MAX_PENALTY_BPS = 5000;
    /// @notice The early-withdrawal penalty just before `endEpoch` (5 %).
    uint256 public constant MIN_PENALTY_BPS = 500;
    /// @notice The basis-point denominator of every rate of this contract.
    uint256 public constant BPS_DENOMINATOR = 10000;

    /// @dev The base of the transient slots of {recordBurnTime}: the slot of a holder is
    ///      `keccak256(abi.encode(holder, BURN_TIME_SLOT))`.
    bytes32 private constant BURN_TIME_SLOT = keccak256("real.staking.transient.WeightedStakingPoolV3.burnTime");

    // ──────────────────────── Storage ──────────────────────────

    /// @custom:storage-location erc7201:real.staking.storage.WeightedStakingPoolV3
    struct PoolStorage {
        IERC20 stakingToken;
        /// The reward token (USDC).
        IERC20 rewardToken;
        uint256 activationEpoch;
        uint256 endEpoch;
        /// `endEpoch - activationEpoch`, the penalty curve's length.
        uint256 poolDuration;
        address signer;
        uint256 totalStaked;
        /// The sum of every wallet's rate (`amount + bonus`).
        uint256 totalWeightedStaked;
        /// The total weight up to `globalLastUpdateTime` (forfeited weight included).
        uint256 totalAccumulatedWeight;
        /// The weight early withdrawals forfeited.
        uint256 totalForfeitedWeight;
        /// The effective time of the last global checkpoint.
        uint256 globalLastUpdateTime;
        /// The reward pool: every {addRewards} amount.
        uint256 totalRewards;
        /// The rewards paid by {unstake}.
        uint256 totalRewardsClaimed;
        /// The staking token sent to the penalty receiver.
        uint256 totalPenalized;
        mapping(address => StakeInfo) stakes;
        /// The reward each wallet was paid.
        mapping(address => uint256) claimedRewards;
        /// Per-user `StakeVoucher` nonce: the next unused one.
        mapping(address => uint256) nonces;
        /// The only caller of {stakeFor} and {recordBurnTime}. Zero closes the path.
        address migrator;
        /// Notified by `withdraw` before `endEpoch`; the only caller of {creditBonus}.
        address bonusVault;
        /// @dev deprecated 2026-11-10, v2 leftover, never written
        bool rewardsWaived;
        /// The receiver of the early-withdrawal penalty (APPENDED 2026-12-10).
        address penaltyReceiver;
        /// The full reward pool: no reward is paid before `totalRewards` reaches it (APPENDED
        /// 2026-12-10, the owner's rule).
        uint256 rewardTarget;
        /// True from the first reward payout on, a zero one included (APPENDED 2026-12-10, the
        /// security re-check): it freezes the reward target.
        bool payoutStarted;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("real.staking.storage.WeightedStakingPoolV3")) - 1)) & ~0xff
    bytes32 private constant POOL_STORAGE = 0x2e7bda785777e966e24cba868272f146b3d9453f434083da348fd5d42a7a6e00;

    function _poolStorage() private pure returns (PoolStorage storage $) {
        assembly {
            $.slot := POOL_STORAGE
        }
    }

    // ──────────────────────── Events ───────────────────────────

    /// @notice One-time setup on a fresh proxy.
    event PoolInitialized(address indexed stakingToken, uint256 activationEpoch, uint256 endEpoch, address signer);
    /// @notice The owner moved the reward target ({setRewardTarget}).
    event RewardTargetSet(uint256 previousTarget, uint256 newTarget);
    /// @notice One-time setup of the reward and the penalty, beside {PoolInitialized}.
    event RewardTermsInitialized(
        address indexed rewardToken,
        address indexed penaltyReceiver,
        uint256 rewardTarget,
        uint256 maxPenaltyBps,
        uint256 minPenaltyBps,
        uint256 bpsDenominator
    );
    /// @notice `amount` was credited to `user` (a direct `stake` or a migrator `stakeFor`).
    event Staked(address indexed user, uint256 amount);
    /// @notice The migrator staked `amount` for `user` (emitted after {Staked}).
    event StakedFor(address indexed user, address indexed by, uint256 amount);
    /// @notice `amount` of loyalty bonus was added to `user`'s rate (a direct stake's own bonus, or
    ///         the bonus vault's {creditBonus}).
    event BonusCredited(address indexed user, uint256 amount);
    /// @notice A delivery dated `amount` of rate back to `burnTime`: `weight` was added to the
    ///         wallet's and to the total accumulated weight.
    event WeightBackdated(address indexed user, uint256 amount, uint256 burnTime, uint256 weight);
    /// @notice `user` took `amount` back before `endEpoch`: `amount - penalty` to the user, `penalty`
    ///         to the penalty receiver, `forfeitedWeight` left the wallet's weight.
    event Withdrawn(address indexed user, uint256 amount, uint256 forfeitedWeight, uint256 penalty);
    /// @notice `user` took the whole principal and `reward` back after `endEpoch`.
    event Unstaked(
        address indexed user,
        uint256 amount,
        uint256 reward,
        uint256 claimedRewards,
        uint256 userWeight,
        uint256 totalEffectiveWeight
    );
    /// @notice `user` took the whole principal back after `endEpoch`, without a reward; its claim
    ///         is kept for {claimReward}.
    event EmergencyUnstaked(address indexed user, uint256 amount);
    /// @notice `user` was paid its share of the reward pool by {claimReward}.
    event RewardClaimed(address indexed user, uint256 reward, uint256 userWeight, uint256 totalEffectiveWeight);
    /// @notice The reward pool grew by `amount` to `totalRewards`.
    event RewardsAdded(uint256 amount, uint256 totalRewards);
    /// @notice A wallet's state after a change (`bonus` = its loyalty bonus in the rate).
    event StakeUpdated(
        address indexed user, uint256 amount, uint256 bonus, uint256 accumulatedWeight, uint256 timestamp
    );
    /// @notice The global state after a change (`totalWeightedStaked` = the sum of the rates).
    event GlobalUpdated(
        uint256 totalStaked,
        uint256 totalWeightedStaked,
        uint256 totalAccumulatedWeight,
        uint256 totalForfeitedWeight,
        uint256 totalPenalized,
        uint256 totalRewardsClaimed,
        uint256 timestamp
    );
    /// @notice A `StakeVoucher` nonce was spent.
    event NonceUsed(address indexed user, uint256 nonce);
    event SignerChanged(address indexed oldSigner, address indexed newSigner);
    /// @notice The {stakeFor} caller changed. Both sides; zero closes the path.
    event MigratorSet(address previousMigrator, address newMigrator);
    /// @notice The early-exit listener changed. Both sides; zero switches it off.
    event BonusVaultSet(address previousBonusVault, address newBonusVault);

    // ──────────────────────── Errors ───────────────────────────

    /// @dev {stakeFor} or {recordBurnTime} called by someone other than the registered migrator.
    error NotMigrator(address caller, address migrator);
    /// @dev {creditBonus} called by someone other than the linked bonus vault.
    error NotBonusVault(address caller, address bonusVault);
    /// @dev `renounceOwnership` is disabled: it would freeze the upgrade path forever.
    error RenounceDisabled();
    /// @dev {setBonusVault} would unlink or replace `current` before `endEpoch`.
    error BonusVaultLocked(address current, uint256 endEpoch);
    /// @dev {recoverERC20} of the staking token above the surplus (`balance - totalStaked`).
    error SurplusExceeded(uint256 requested, uint256 available);
    /// @dev {addRewards} would take the reward pool to `newTotal`, above its `rewardTarget`.
    error RewardTargetExceeded(uint256 newTotal, uint256 rewardTarget);
    /// @dev {claimReward} while the reward pool holds `totalRewards`, less than its `rewardTarget`.
    error RewardsNotFunded(uint256 totalRewards, uint256 rewardTarget);
    /// @dev {setRewardTarget} of zero.
    error ZeroRewardTarget();
    /// @dev {setRewardTarget} below what the pool already holds.
    error RewardTargetBelowFunded(uint256 newTarget, uint256 totalRewards);
    /// @dev {setRewardTarget} after the payout started (`totalRewardsClaimed` paid so far, which may
    ///      be zero when the first rewards rounded down to zero): the shares are fixed.
    error RewardTargetFrozen(uint256 totalRewardsClaimed);

    // ──────────────────────── Constructor / initializer ────────

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /**
     * @notice One-time setup on the proxy, in its own deployment transaction.
     * @param owner_ The owner: the deployer while the deploy script wires the v3 contracts, then
     *        the `LPTimelock` (two-step handover).
     * @param stakingToken_ $ASSET.
     * @param rewardToken_ The reward token (USDC), funded by {addRewards}.
     * @param activationEpoch_ Start of the window: weight and the penalty start here.
     * @param endEpoch_ End of the window; also the bonus unlock time.
     * @param signer_ The `StakeVoucher` signer (the backend key).
     * @param penaltyReceiver_ The receiver of the early-withdrawal penalty.
     * @param rewardTarget_ The full reward pool (75,000 USDC on mainnet): no reward is paid before
     *        the pool holds exactly this.
     * @dev The migrator and the bonus vault do not exist yet when the pool is deployed; the deploy
     *      script links them afterwards with {setMigrator} and {setBonusVault}.
     */
    function initialize(
        address owner_,
        address stakingToken_,
        address rewardToken_,
        uint256 activationEpoch_,
        uint256 endEpoch_,
        address signer_,
        address penaltyReceiver_,
        uint256 rewardTarget_
    ) external initializer {
        require(stakingToken_ != address(0), "Invalid staking token");
        require(rewardToken_ != address(0), "Invalid reward token");
        require(stakingToken_ != rewardToken_, "Tokens must be different");
        require(endEpoch_ > activationEpoch_, "End must be after activation");
        require(signer_ != address(0), "Invalid signer");
        require(penaltyReceiver_ != address(0), "Invalid penalty receiver");
        require(rewardTarget_ > 0, "Invalid reward target");

        __Ownable_init(owner_);
        __Ownable2Step_init();
        __EIP712_init("WeightedStakingPool", "1");

        PoolStorage storage $ = _poolStorage();
        $.stakingToken = IERC20(stakingToken_);
        $.rewardToken = IERC20(rewardToken_);
        $.activationEpoch = activationEpoch_;
        $.endEpoch = endEpoch_;
        $.poolDuration = endEpoch_ - activationEpoch_;
        $.globalLastUpdateTime = activationEpoch_;
        $.signer = signer_;
        $.penaltyReceiver = penaltyReceiver_;
        $.rewardTarget = rewardTarget_;

        emit PoolInitialized(stakingToken_, activationEpoch_, endEpoch_, signer_);
        emit RewardTermsInitialized(
            rewardToken_, penaltyReceiver_, rewardTarget_, MAX_PENALTY_BPS, MIN_PENALTY_BPS, BPS_DENOMINATOR
        );
        emit SignerChanged(address(0), signer_);
    }

    // ──────────────────────── User functions ───────────────────

    /**
     * @notice Stake `amount` before `endEpoch`, with the backend's `StakeVoucher` for the caller.
     *         With a bonus vault linked and before {bonusCutoff}, the new-stake bonus
     *         ({previewStakeBonus}) is added to the caller's rate and reserved in the vault; the
     *         stake reverts with the vault (`NotPool`).
     * @param amount Tokens pulled from the caller.
     * @param deadline The voucher's expiry (unix seconds).
     * @param signature The signer's EIP-712 signature over (caller, the caller's next nonce, deadline).
     */
    function stake(uint256 amount, uint256 deadline, bytes calldata signature) external nonReentrant {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp < $.endEpoch, "Pool has ended");
        require(amount > 0, "Amount must be > 0");
        require(signature.length != 0, "Signature required");
        require(block.timestamp <= deadline, "Signature expired");

        uint256 nonce = $.nonces[msg.sender]++;
        bytes32 digest = _hashTypedDataV4(keccak256(abi.encode(STAKE_VOUCHER_TYPEHASH, msg.sender, nonce, deadline)));
        require(ECDSA.recover(digest, signature) == $.signer, "Invalid signature");
        emit NonceUsed(msg.sender, nonce);

        _updateGlobal();
        _updateUser(msg.sender);
        _credit(msg.sender, amount);

        // The new-stake bonus (2026-11-12): in the rate here, reserved in the vault. Fail closed: a
        // revert of the bonus vault (`NotPool`) reverts the stake.
        address bonusVault_ = $.bonusVault;
        if (bonusVault_ != address(0)) {
            uint256 bonus = _stakeBonus(amount);
            if (bonus > 0) {
                _addBonus(msg.sender, bonus);
                IV3BonusVaultStakeBonus(bonusVault_).reserveStake(msg.sender, bonus, SafeCast.toUint64($.endEpoch));
            }
        }

        _emitStakeUpdated(msg.sender);
        _emitGlobal();
    }

    /**
     * @notice Stake `amount` for `user`, pulled from the caller. Only the registered migrator. A
     *         burn time recorded for `user` in this transaction ({recordBurnTime}) dates the weight
     *         of `amount` back to the burn.
     * @param user The staker credited.
     * @param amount Tokens pulled from the migrator.
     */
    function stakeFor(address user, uint256 amount) external nonReentrant {
        PoolStorage storage $ = _poolStorage();
        address migrator_ = $.migrator;
        if (msg.sender != migrator_) revert NotMigrator(msg.sender, migrator_);
        require(user != address(0), "Invalid user");
        require(block.timestamp < $.endEpoch, "Pool has ended");
        require(amount > 0, "Amount must be > 0");

        _updateGlobal();
        _updateUser(user);
        _credit(user, amount);
        _backdate(user, amount);
        emit StakedFor(user, msg.sender, amount);

        _emitStakeUpdated(user);
        _emitGlobal();
    }

    /**
     * @notice Adds `amount` of loyalty bonus to `user`'s rate: the bonus the vault just reserved for
     *         the stake (the migrator's `reserve`). Only the linked bonus vault. A burn time recorded
     *         for `user` in this transaction dates its weight back to the burn, like {stakeFor}.
     */
    function creditBonus(address user, uint256 amount) external nonReentrant {
        PoolStorage storage $ = _poolStorage();
        address bonusVault_ = $.bonusVault;
        if (msg.sender != bonusVault_) revert NotBonusVault(msg.sender, bonusVault_);
        require(user != address(0), "Invalid user");
        require(block.timestamp < $.endEpoch, "Pool has ended");
        require(amount > 0, "Amount must be > 0");

        _updateGlobal();
        _updateUser(user);
        _addBonus(user, amount);
        _backdate(user, amount);

        _emitStakeUpdated(user);
        _emitGlobal();
    }

    /**
     * @notice Records `burnTime` as the burn time of `holder` for the current transaction only
     *         (transient storage). Only the registered migrator: its delivery module calls it with
     *         the delivery voucher's checked `burnTime` before it stakes and reserves for `holder`.
     */
    function recordBurnTime(address holder, uint256 burnTime) external {
        address migrator_ = _poolStorage().migrator;
        if (msg.sender != migrator_) revert NotMigrator(msg.sender, migrator_);
        bytes32 slot = _burnTimeSlot(holder);
        assembly {
            tstore(slot, burnTime)
        }
    }

    /**
     * @notice Withdraw before `endEpoch`, any amount. From `activationEpoch` on: the penalty on
     *         `amount` goes to {penaltyReceiver} and the weight of `amount` and of the whole bonus is
     *         forfeited. Always: the wallet's bonus becomes 0 and the bonus vault forfeits the
     *         locked reservation of the stake (`onEarlyExit`, fail closed).
     */
    function withdraw(uint256 amount) external nonReentrant {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp < $.endEpoch, "Use unstake after pool ends");
        require(amount > 0, "Amount must be > 0");

        _updateGlobal();
        _updateUser(msg.sender);

        StakeInfo storage info = $.stakes[msg.sender];
        require(info.amount > 0, "Nothing to withdraw");
        require(amount <= info.amount, "Amount exceeds stake");

        uint256 bonus = info.weight;
        uint256 leaving = amount + bonus;
        uint256 forfeitedWeight;
        uint256 penalty;
        if (block.timestamp >= $.activationEpoch) {
            forfeitedWeight = Math.mulDiv(info.accumulatedWeight, leaving, info.amount + bonus, Math.Rounding.Ceil);
            if (forfeitedWeight > info.accumulatedWeight) forfeitedWeight = info.accumulatedWeight;
            info.accumulatedWeight -= forfeitedWeight;
            $.totalForfeitedWeight += forfeitedWeight;
            penalty = _calculatePenalty(amount);
        }

        info.amount -= amount;
        info.weight = 0;
        $.totalStaked -= amount;
        $.totalWeightedStaked -= leaving;
        $.totalPenalized += penalty;

        // After every state change, before any token leaves: the bonus is forfeited (fail closed).
        address bonusVault_ = $.bonusVault;
        if (bonusVault_ != address(0)) {
            IV3BonusVaultEarlyExit(bonusVault_).onEarlyExit(msg.sender);
        }

        if (penalty > 0) $.stakingToken.safeTransfer($.penaltyReceiver, penalty);
        $.stakingToken.safeTransfer(msg.sender, amount - penalty);

        emit Withdrawn(msg.sender, amount, forfeitedWeight, penalty);
        _emitStakeUpdated(msg.sender);
        _emitGlobal();
    }

    /// @notice After `endEpoch`: the whole principal, ALWAYS. When the reward pool has reached its
    ///         target ({rewardsFunded}) also the wallet's share of it, unless already claimed. Before
    ///         that no USDC is paid and the wallet keeps its final weight as its claim for
    ///         {claimReward}.
    function unstake() external nonReentrant returns (uint256 reward) {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp >= $.endEpoch, "Pool not ended yet");

        _updateGlobal();
        _updateUser(msg.sender);

        StakeInfo storage info = $.stakes[msg.sender];
        uint256 amount = info.amount;
        require(amount > 0, "Nothing to unstake");

        uint256 userWeight = info.accumulatedWeight;
        uint256 totalEffective = _totalEffectiveWeight();

        $.totalWeightedStaked -= amount + info.weight;
        info.amount = 0;
        info.weight = 0;
        $.totalStaked -= amount;
        $.stakingToken.safeTransfer(msg.sender, amount);

        if (_rewardsFunded()) reward = _payReward(msg.sender, userWeight, totalEffective);

        emit Unstaked(msg.sender, amount, reward, $.claimedRewards[msg.sender], userWeight, totalEffective);
        _emitStakeUpdated(msg.sender);
        _emitGlobal();
    }

    /// @notice After `endEpoch`: the whole principal, no reward and no forfeiture. The wallet keeps
    ///         its final weight as its claim for {claimReward}.
    function emergencyUnstake() external nonReentrant {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp >= $.endEpoch, "Pool not ended yet");

        StakeInfo storage info = $.stakes[msg.sender];
        uint256 amount = info.amount;
        require(amount > 0, "Nothing to unstake");

        _updateGlobal();
        _updateUser(msg.sender);

        $.totalWeightedStaked -= amount + info.weight;
        info.amount = 0;
        info.weight = 0;
        $.totalStaked -= amount;

        $.stakingToken.safeTransfer(msg.sender, amount);

        emit EmergencyUnstaked(msg.sender, amount);
        _emitStakeUpdated(msg.sender);
        _emitGlobal();
    }

    /**
     * @notice After `endEpoch` and once the reward pool has reached its target: the caller's share,
     *         `totalRewards x walletWeight / totalEffectiveWeight`, whether its principal is still
     *         staked or already taken. Paid once: the wallet's weight is cleared, the denominator
     *         is not, so every wallet gets the same share in any order.
     */
    function claimReward() external nonReentrant returns (uint256 reward) {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp >= $.endEpoch, "Pool not ended yet");
        if (!_rewardsFunded()) revert RewardsNotFunded($.totalRewards, $.rewardTarget);

        _updateGlobal();
        _updateUser(msg.sender);

        uint256 userWeight = $.stakes[msg.sender].accumulatedWeight;
        require(userWeight > 0, "Nothing to claim");
        uint256 totalEffective = _totalEffectiveWeight();
        reward = _payReward(msg.sender, userWeight, totalEffective);

        emit RewardClaimed(msg.sender, reward, userWeight, totalEffective);
        _emitStakeUpdated(msg.sender);
        _emitGlobal();
    }

    // ──────────────────────── Owner functions ──────────────────

    /// @notice Change the `StakeVoucher` signer.
    function setSigner(address signer_) external onlyOwner {
        require(signer_ != address(0), "Invalid signer");
        PoolStorage storage $ = _poolStorage();
        emit SignerChanged($.signer, signer_);
        $.signer = signer_;
    }

    /// @notice Sets the only caller of {stakeFor} (the `StakingMigrator` proxy), or zero to close it.
    function setMigrator(address migrator_) external onlyOwner {
        PoolStorage storage $ = _poolStorage();
        emit MigratorSet($.migrator, migrator_);
        $.migrator = migrator_;
    }

    /// @notice Sets the bonus vault notified by an early `withdraw`. Before `endEpoch` a linked vault
    ///         can be neither unlinked (zero) nor replaced ({BonusVaultLocked}); linking one from
    ///         zero is always allowed, and after the end any change is.
    function setBonusVault(address bonusVault_) external onlyOwner {
        PoolStorage storage $ = _poolStorage();
        address current = $.bonusVault;
        if (current != address(0) && bonusVault_ != current && block.timestamp < $.endEpoch) {
            revert BonusVaultLocked(current, $.endEpoch);
        }
        emit BonusVaultSet(current, bonusVault_);
        $.bonusVault = bonusVault_;
    }

    /// @notice Fund the reward pool: `amount` of the reward token pulled from the caller (the owner).
    ///         Any number of parts, before and after `endEpoch`, up to the `rewardTarget` and never
    ///         above it ({RewardTargetExceeded}). No reward is paid before the target is reached, so
    ///         a late part cannot be split unfairly.
    function addRewards(uint256 amount) external onlyOwner {
        require(amount > 0, "Amount must be > 0");
        PoolStorage storage $ = _poolStorage();
        uint256 newTotal = $.totalRewards + amount;
        if (newTotal > $.rewardTarget) revert RewardTargetExceeded(newTotal, $.rewardTarget);
        $.rewardToken.safeTransferFrom(msg.sender, address(this), amount);
        $.totalRewards += amount;
        emit RewardsAdded(amount, $.totalRewards);
    }

    /**
     * @notice Moves the reward target, before or after `endEpoch`, as long as the payout has not
     *         started ({payoutStarted}; {RewardTargetFrozen} otherwise, also when the first rewards
     *         rounded down to zero: the shares were computed on the funded total and the wallets
     *         paid have had their weight cleared). Never zero ({ZeroRewardTarget}) and never
     *         below what the pool already holds ({RewardTargetBelowFunded}). A target equal to
     *         `totalRewards` makes the pool funded; a higher one closes the payout again. The repair
     *         of a wrong target, or of a pool the company decides to leave smaller.
     */
    function setRewardTarget(uint256 newTarget) external onlyOwner {
        PoolStorage storage $ = _poolStorage();
        if ($.payoutStarted) revert RewardTargetFrozen($.totalRewardsClaimed);
        if (newTarget == 0) revert ZeroRewardTarget();
        if (newTarget < $.totalRewards) revert RewardTargetBelowFunded(newTarget, $.totalRewards);
        emit RewardTargetSet($.rewardTarget, newTarget);
        $.rewardTarget = newTarget;
    }

    /// @notice After the end: the reward token above what is still owed (`totalRewards -
    ///         totalRewardsClaimed`, funded or not, whether the wallets still stake or not), or the
    ///         whole balance when no wallet has any weight to claim with.
    function recoverExcessRewards() external onlyOwner {
        PoolStorage storage $ = _poolStorage();
        require(block.timestamp >= $.endEpoch, "Pool not ended yet");
        uint256 balance = $.rewardToken.balanceOf(address(this));
        uint256 recoverable;
        if (_totalEffectiveWeight() == 0) {
            recoverable = balance;
        } else {
            uint256 outstanding = $.totalRewards - $.totalRewardsClaimed;
            recoverable = balance > outstanding ? balance - outstanding : 0;
        }
        require(recoverable > 0, "Nothing to recover");
        $.rewardToken.safeTransfer(owner(), recoverable);
    }

    /// @notice Recover ERC20 tokens sent here by mistake, to the owner. Never the reward token
    ///         ({recoverExcessRewards} is its only way out); of the staking token only the surplus
    ///         `balanceOf(this) - totalStaked` ({SurplusExceeded} above it).
    function recoverERC20(address token, uint256 amount) external onlyOwner {
        PoolStorage storage $ = _poolStorage();
        require(token != address($.rewardToken), "Cannot recover reward token");
        if (token == address($.stakingToken)) {
            uint256 balance = $.stakingToken.balanceOf(address(this));
            uint256 available = balance > $.totalStaked ? balance - $.totalStaked : 0;
            if (amount > available) revert SurplusExceeded(amount, available);
        }
        IERC20(token).safeTransfer(owner(), amount);
    }

    /// @dev UUPS: the owner (the timelock) is the whole authorization.
    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @notice Disabled: renouncing would freeze the upgrade path.
    function renounceOwnership() public override onlyOwner {
        revert RenounceDisabled();
    }

    // ──────────────────────── View functions ───────────────────

    function stakingToken() external view returns (address) {
        return address(_poolStorage().stakingToken);
    }

    function rewardToken() external view returns (address) {
        return address(_poolStorage().rewardToken);
    }

    /// @notice The window's start: weight and the penalty start here.
    function activationEpoch() external view returns (uint256) {
        return _poolStorage().activationEpoch;
    }

    function endEpoch() external view returns (uint256) {
        return _poolStorage().endEpoch;
    }

    function poolDuration() external view returns (uint256) {
        return _poolStorage().poolDuration;
    }

    function penaltyReceiver() external view returns (address) {
        return _poolStorage().penaltyReceiver;
    }

    /// @notice The full reward pool: no reward is paid before `totalRewards` reaches it.
    function rewardTarget() external view returns (uint256) {
        return _poolStorage().rewardTarget;
    }

    /// @notice True from the first reward payout on (a zero one included): the target is frozen.
    function payoutStarted() external view returns (bool) {
        return _poolStorage().payoutStarted;
    }

    /// @notice True once the reward pool holds its full target (`totalRewards >= rewardTarget`).
    function rewardsFunded() external view returns (bool) {
        return _rewardsFunded();
    }

    /**
     * @notice The moment from which an entry earns no bonus: `endEpoch - 29 days`
     *         (`BONUS_MIN_DAYS_LEFT - 1` whole days before the end). Zero when `endEpoch` is itself
     *         earlier than 29 days (no bonus ever). The `StakingMigrator` reads it.
     */
    function bonusCutoff() public view returns (uint256) {
        uint256 end = _poolStorage().endEpoch;
        uint256 span = (BONUS_MIN_DAYS_LEFT - 1) * 1 days;
        return end > span ? end - span : 0;
    }

    /**
     * @notice The new-stake bonus a direct {stake} of `amount` would add now: the full
     *         `amount * STAKE_BONUS_BPS / 10_000`, rounded down, before {bonusCutoff}, zero from it
     *         on and while no bonus vault is linked.
     */
    function previewStakeBonus(uint256 amount) external view returns (uint256) {
        if (_poolStorage().bonusVault == address(0)) return 0;
        return _stakeBonus(amount);
    }

    function signer() external view returns (address) {
        return _poolStorage().signer;
    }

    function migrator() external view returns (address) {
        return _poolStorage().migrator;
    }

    function bonusVault() external view returns (address) {
        return _poolStorage().bonusVault;
    }

    function totalStaked() external view returns (uint256) {
        return _poolStorage().totalStaked;
    }

    /// @notice The sum of every wallet's rate (`amount + bonus`).
    function totalWeightedStaked() external view returns (uint256) {
        return _poolStorage().totalWeightedStaked;
    }

    function totalAccumulatedWeight() external view returns (uint256) {
        return _poolStorage().totalAccumulatedWeight;
    }

    function totalForfeitedWeight() external view returns (uint256) {
        return _poolStorage().totalForfeitedWeight;
    }

    function globalLastUpdateTime() external view returns (uint256) {
        return _poolStorage().globalLastUpdateTime;
    }

    function totalRewards() external view returns (uint256) {
        return _poolStorage().totalRewards;
    }

    function totalRewardsClaimed() external view returns (uint256) {
        return _poolStorage().totalRewardsClaimed;
    }

    function totalPenalized() external view returns (uint256) {
        return _poolStorage().totalPenalized;
    }

    /// @notice The wallet's staked principal.
    function stakes(address user) external view returns (uint256 amount) {
        return _poolStorage().stakes[user].amount;
    }

    /// @notice The wallet's whole record: principal, loyalty bonus in the rate, accumulated weight
    ///         and the effective time of its last checkpoint.
    function stakeInfo(address user)
        external
        view
        returns (uint256 amount, uint256 bonus, uint256 accumulatedWeight, uint256 lastUpdateTime)
    {
        StakeInfo storage info = _poolStorage().stakes[user];
        return (info.amount, info.weight, info.accumulatedWeight, info.lastUpdateTime);
    }

    function claimedRewards(address user) external view returns (uint256) {
        return _poolStorage().claimedRewards[user];
    }

    /// @notice The wallet's next `StakeVoucher` nonce.
    function nonces(address user) external view returns (uint256) {
        return _poolStorage().nonces[user];
    }

    /// @notice The wallet's weight now (its accumulated weight plus the part since its checkpoint).
    function getUserWeight(address user) public view returns (uint256 w) {
        StakeInfo storage info = _poolStorage().stakes[user];
        uint256 t = _effectiveTime();
        w = info.accumulatedWeight;
        uint256 rate = info.amount + info.weight;
        if (rate > 0 && t > info.lastUpdateTime) w += rate * (t - info.lastUpdateTime);
    }

    /// @notice The total weight now, less the forfeited weight: the reward's denominator.
    function getTotalEffectiveWeight() external view returns (uint256) {
        return _totalEffectiveWeight();
    }

    /// @notice The wallet's share of the reward pool as it stands now.
    function getPendingReward(address user) external view returns (uint256) {
        PoolStorage storage $ = _poolStorage();
        uint256 totalEffective = _totalEffectiveWeight();
        if (totalEffective == 0 || $.totalRewards == 0) return 0;
        return Math.mulDiv($.totalRewards, getUserWeight(user), totalEffective);
    }

    /// @notice The penalty rate of a withdrawal now, in basis points (0 before the activation and
    ///         from the end on).
    function getCurrentPenaltyPct() external view returns (uint256) {
        PoolStorage storage $ = _poolStorage();
        if (block.timestamp < $.activationEpoch || block.timestamp >= $.endEpoch) return 0;
        uint256 remaining = $.endEpoch - block.timestamp;
        return MIN_PENALTY_BPS + ((MAX_PENALTY_BPS - MIN_PENALTY_BPS) * remaining) / $.poolDuration;
    }

    /// @notice The penalty a withdrawal of the wallet's whole principal would pay now.
    function getCurrentPenalty(address user) external view returns (uint256) {
        uint256 amount = _poolStorage().stakes[user].amount;
        if (amount == 0) return 0;
        return _calculatePenalty(amount);
    }

    // ──────────────────────── Internal helpers ─────────────────

    function _rewardsFunded() private view returns (bool) {
        PoolStorage storage $ = _poolStorage();
        return $.totalRewards >= $.rewardTarget;
    }

    /// @dev Pays `user` its share and clears its weight (never twice); the totals in the
    ///      denominator are not touched.
    function _payReward(address user, uint256 userWeight, uint256 totalEffective) private returns (uint256 reward) {
        PoolStorage storage $ = _poolStorage();
        if (totalEffective > 0) reward = Math.mulDiv($.totalRewards, userWeight, totalEffective);
        $.payoutStarted = true;
        $.stakes[user].accumulatedWeight = 0;
        $.totalRewardsClaimed += reward;
        $.claimedRewards[user] += reward;
        if (reward > 0) $.rewardToken.safeTransfer(user, reward);
    }

    /// @dev The clock clamped to `[activationEpoch, endEpoch]`.
    function _effectiveTime() private view returns (uint256) {
        PoolStorage storage $ = _poolStorage();
        if (block.timestamp <= $.activationEpoch) return $.activationEpoch;
        if (block.timestamp >= $.endEpoch) return $.endEpoch;
        return block.timestamp;
    }

    function _updateGlobal() private {
        PoolStorage storage $ = _poolStorage();
        uint256 t = _effectiveTime();
        if (t > $.globalLastUpdateTime && $.totalWeightedStaked > 0) {
            $.totalAccumulatedWeight += $.totalWeightedStaked * (t - $.globalLastUpdateTime);
        }
        $.globalLastUpdateTime = t;
    }

    function _updateUser(address user) private {
        StakeInfo storage info = _poolStorage().stakes[user];
        uint256 t = _effectiveTime();
        uint256 rate = info.amount + info.weight;
        if (rate > 0 && t > info.lastUpdateTime) {
            info.accumulatedWeight += rate * (t - info.lastUpdateTime);
        }
        info.lastUpdateTime = t;
    }

    function _totalEffectiveWeight() private view returns (uint256) {
        PoolStorage storage $ = _poolStorage();
        uint256 t = _effectiveTime();
        uint256 total = $.totalAccumulatedWeight;
        if ($.totalWeightedStaked > 0 && t > $.globalLastUpdateTime) {
            total += $.totalWeightedStaked * (t - $.globalLastUpdateTime);
        }
        return total - $.totalForfeitedWeight;
    }

    /// @dev 50 % at `activationEpoch` falling in a straight line to 5 % at `endEpoch`; zero
    ///      before the activation and from the end on.
    function _calculatePenalty(uint256 amount) private view returns (uint256) {
        PoolStorage storage $ = _poolStorage();
        if (block.timestamp < $.activationEpoch || block.timestamp >= $.endEpoch) return 0;
        uint256 remaining = $.endEpoch - block.timestamp;
        uint256 spread = MAX_PENALTY_BPS - MIN_PENALTY_BPS;
        return Math.mulDiv(
            amount, spread * remaining + MIN_PENALTY_BPS * $.poolDuration, $.poolDuration * BPS_DENOMINATOR
        );
    }

    /// @dev The shared tail of `stake` and `stakeFor`, after the checkpoint: pull from
    ///      `msg.sender`, credit `user`'s principal and rate.
    function _credit(address user, uint256 amount) private {
        PoolStorage storage $ = _poolStorage();
        $.stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        $.stakes[user].amount += amount;
        $.totalStaked += amount;
        $.totalWeightedStaked += amount;
        emit Staked(user, amount);
    }

    /// @dev After the checkpoint: `amount` of loyalty bonus into `user`'s rate.
    function _addBonus(address user, uint256 amount) private {
        PoolStorage storage $ = _poolStorage();
        $.stakes[user].weight += amount;
        $.totalWeightedStaked += amount;
        emit BonusCredited(user, amount);
    }

    /// @dev The burn day: with a burn time recorded for `user` in this transaction, the weight of
    ///      `amount` from `max(burnTime, activationEpoch)` to the effective time now is added to the
    ///      wallet and to the total.
    function _backdate(address user, uint256 amount) private {
        bytes32 slot = _burnTimeSlot(user);
        uint256 burnTime;
        assembly {
            burnTime := tload(slot)
        }
        if (burnTime == 0) return;
        PoolStorage storage $ = _poolStorage();
        uint256 from = Math.max(burnTime, $.activationEpoch);
        uint256 to = _effectiveTime();
        if (to <= from) return;
        uint256 weight = amount * (to - from);
        $.stakes[user].accumulatedWeight += weight;
        $.totalAccumulatedWeight += weight;
        emit WeightBackdated(user, amount, burnTime, weight);
    }

    function _burnTimeSlot(address holder) private pure returns (bytes32) {
        return keccak256(abi.encode(holder, BURN_TIME_SLOT));
    }

    /// @dev The new-stake bonus of `amount` at the current block time ({previewStakeBonus}).
    function _stakeBonus(uint256 amount) private view returns (uint256) {
        if (block.timestamp >= bonusCutoff()) return 0;
        return Math.mulDiv(amount, STAKE_BONUS_BPS, BPS_DENOMINATOR);
    }

    function _emitStakeUpdated(address user) private {
        StakeInfo storage info = _poolStorage().stakes[user];
        emit StakeUpdated(user, info.amount, info.weight, info.accumulatedWeight, _effectiveTime());
    }

    function _emitGlobal() private {
        PoolStorage storage $ = _poolStorage();
        emit GlobalUpdated(
            $.totalStaked,
            $.totalWeightedStaked,
            $.totalAccumulatedWeight,
            $.totalForfeitedWeight,
            $.totalPenalized,
            $.totalRewardsClaimed,
            _effectiveTime()
        );
    }
}
