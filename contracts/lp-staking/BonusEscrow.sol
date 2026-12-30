// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.38;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";

import "./interfaces/IBonusEscrowHooks.sol";
import "./interfaces/IUniswapV3Pool.sol";
import "./libraries/OracleHistory.sol";
import "./libraries/PositionValue.sol";

/// @dev The three reads the escrow's constructor makes from the vault; nothing is read from it
///      afterwards. Declared locally, like the adapter's own copy, so the escrow never imports the
///      core contract.
interface IBonusEscrowVault {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function pool() external view returns (address);
}

/**
 * @title BonusEscrow
 * @notice The whole life of an ApeBond campaign bonus, and nothing else: reserve, move, scale,
 *         forfeit, pay (B.3 decision document, 2026-10-01, with the overrides of 2026-10-05).
 *
 *  WHAT A RESERVATION IS. The adapter (`ApeBondPositionAdapter`) computes a bonus when it stakes a
 *  freshly bought position for its buyer, and records it here under the position's `tokenId` —
 *  an identity the Uniswap position manager issues once and never reuses (A5). The record holds
 *  the beneficiary, the amount, the cliff (`unlockAt`) and two flags, `claimed` and `forfeited`.
 *  There is no purchase id and no number from a backend anywhere in it (D4).
 *
 *  RESERVE NOW, FUND LATER — NO CEILING (override O2, 2026-10-05). {reserve} records the bonus
 *  WHATEVER the escrow's balance is: there is no funding check, no per-purchase cap, no
 *  per-campaign cap and no total cap of any kind. The balance is checked only when the money
 *  moves: {claim} pays the whole amount, or reverts with {InsufficientFunds} and changes nothing
 *  until the company funds this contract. `totalReserved` is the sum of every amount still owed
 *  (neither claimed nor forfeited); the backend alerts when it exceeds the balance.
 *
 *  THE BONUS IS CONDITIONAL ON STAYING STAKED THROUGH THE CLIFF (D1, D8). The vault reports every
 *  `unstake` and every `rebalance` to this contract AT THE MOMENT IT HAPPENS (P5), through
 *  {IBonusEscrowHooks}. A reservation is ACTIVE while it exists, is not claimed, is not forfeited
 *  and `block.timestamp < unlockAt`:
 *    - {onUnstake} of an active reservation FORFEITS it: `totalReserved` drops by the amount, the
 *      amount becomes zero and `forfeited` is set. The record stays, so the same NFT can never
 *      carry a second bonus ({DuplicateReservation}).
 *    - {onRebalance} of an active reservation MOVES it to the new `tokenId`, under two rules:
 *
 *        1. THE SHARE. At least {MIN_SHARE_BPS} (40 %) of the new position's value must be the bonus
 *           token ($ASSET), at the pool's current price and at its mean over {VALUATION_WINDOW}.
 *           Otherwise the rebalance is refused ({BonusTokenShareTooLow}) and nothing changes.
 *           "Current" is the price the pool stood at BEFORE the trades of the current second, see
 *           WHICH CURRENT PRICE below.
 *        2. THE VALUE. The bonus is scaled by `min(1, valueNew / valueOld)` at the same two prices,
 *           the smaller result: tokens returned to the staker reduce it in proportion. It never
 *           increases. When the mean's result is lower than the current one by more than 1 % of the
 *           bonus, the rebalance is refused ({PriceNotSettled}) and nothing changes.
 *
 *      WHAT THE SHARE GUARDS. The bonus is paid for carrying the $ASSET price risk through the cliff.
 *      USDC under the price carries none, not even right under it: its holder keeps moving it down
 *      as the price falls and never buys. So $ASSET has to be in the position at EVERY move. 40 % is
 *      what the adapter itself asks for: no purchase it accepts holds less than 41 %.
 *      WHY TWO PRICES. The current one can be pushed and held over a block, the mean trails a real
 *      move. Right after a fall a range around the price may therefore have to wait, at most
 *      {VALUATION_WINDOW}; it is refused and not cut, because a cut would be final. `unstake` never
 *      waits.
 *      WHICH CURRENT PRICE (2026-12-30). The pool's tick before the trades of the current second
 *      ({OracleHistory-meanAndOpeningTick}), NOT `slot0`. The rebalance's own swap leg has just
 *      moved `slot0`, by hundreds of ticks when the position is large against the pool, and a rule
 *      that read it took that footprint for a move of the market: a re-centre was refused in a calm
 *      market, however long the holder waited. What a position holds at a price follows from its
 *      range and its liquidity alone, never from the price it was minted at, so judging the new
 *      position at the price the transaction started from is judging what it holds once the pool is
 *      back there. Nothing inside the transaction, and nothing else in the same second, moves either
 *      of the two prices; a pushed price counts only once it was left standing in the pool at the end
 *      of an earlier second.
 *      AND THE PRICE NOW (audit of 2026-12-30). The price of a second ago is blind to what the MARKET
 *      did in this second: after a real jump up, a thin range around the price before it held its
 *      share there and at the mean, and was USDC only under the price that now stands, with the whole
 *      bonus and no capital. So when `slot0` has moved away from the tick before this second's trades,
 *      the new position must hold SOME of the bonus token at `slot0` as well, or the rebalance is
 *      refused with the same error ({BonusTokenShareTooLow}, a share of zero, at the current price).
 *      Some, and not 40 %: a swap leg that fits its range leaves `slot0` inside that range, where the
 *      position holds both tokens, so the rebalance's own swap never meets this; 40 % at `slot0` was
 *      the refusal that reading the earlier tick removed.
 *    - On a reservation that is NOT active both hooks return at once and read no oracle. That one
 *      rule is D3: after the cliff nothing the vault reports can touch the bonus — a rebalance
 *      after the cliff leaves the reservation under the OLD `tokenId`, and {claim} is called with
 *      that id. It also keeps an ordinary staker's rebalance free of any oracle dependency.
 *
 *  ANYONE MAY TRIGGER A CLAIM, but only the RECORDED beneficiary is ever paid: the payout address
 *  comes from storage written at reserve time and is never an argument.
 *
 *  NO PAUSE, NO GUARDIAN, NO ADMIN FUNCTION THAT TOUCHES A RESERVATION (Q5). A reservation changes
 *  only by rule — through the adapter at {reserve}, through the vault's two notifications, and
 *  through {claim}. The owner holds exactly three things: `_authorizeUpgrade`, {setAdapter} and
 *  {recoverSurplus}, in two forms (all of the surplus, or a named amount of it), and both forms
 *  are bounded by arithmetic to `balance - totalReserved`.
 *
 *  UPGRADEABILITY. This contract is the implementation behind a UUPS (ERC-1967) proxy
 *  (`deploy/LPProxy.sol`), owned by the `LPTimelock`; ownership is two-step and
 *  `renounceOwnership` is disabled. Mutable state lives in ONE ERC-7201 namespaced struct. This is
 *  a CLEAN version-1 layout (`reservations` keyed by `uint256 tokenId`, a `forfeited` flag): the
 *  Sepolia test stack #5 escrow, which keyed by purchase id, is abandoned rather than upgraded,
 *  so nothing had to be appended around an old layout.
 *
 *  IMMUTABLES. `bonusToken`, `vault`, `bonusIsToken0` and `pool` live in the implementation's
 *  bytecode. The constructor proves the bonus token is one of the vault's two pool tokens — the
 *  value of a position can only be expressed in one of them — reads the pool from the vault, and
 *  proves the pool can serve {VALUATION_WINDOW} now and forever after. An upgrade that changed any
 *  of the four would be a different program, not a fix.
 *
 *  INVARIANTS (B.3 document §5.6, plus I8):
 *    I1 `totalReserved` = sum of `amount` over reservations neither claimed nor forfeited.
 *    I2 a reservation's `amount` never increases after {reserve}.
 *    I3 before its cliff, an active reservation sits under a `tokenId` the vault holds for its
 *       beneficiary (the vault reports every exit and every re-range).
 *    I4 no state of this contract can make `unstake` revert, given gas above the vault's floor
 *       ({onUnstake} makes no external call and is called inside the vault's `try`).
 *    I5 at {reserve}, amount <= positionValue x bonusBps / 10,000 at the TWAP (the adapter's).
 *    I6 at most one reservation is ever created for a given `tokenId`.
 *    I7 after `unlockAt`, only {claim} changes a reservation.
 *    I8 a claim pays exactly `amount` from a balance >= `amount`, or reverts and changes nothing.
 *    I9 every rebalance before the cliff leaves at least {MIN_SHARE_BPS} of the position in the
 *       bonus token, at the current price and at the mean.
 */
contract BonusEscrow is
    Initializable,
    UUPSUpgradeable,
    Ownable2StepUpgradeable,
    ReentrancyGuard,
    IBonusEscrowHooks
{
    using SafeERC20 for IERC20;

    // ──────────────────────── Errors ───────────────────────────

    /// @dev An argument that must reference a live address was address(0).
    error ZeroAddress();

    /// @dev A zero amount was passed where a positive one is required.
    error ZeroAmount();

    /// @dev The bonus token is neither of the vault's two pool tokens.
    error BonusTokenNotInPool(address bonusToken, address token0, address token1);

    /// @dev {reserve} was called by someone other than the configured adapter — the owner
    ///      included. `adapter` is address(0) when the reserve path is closed.
    error NotAdapter(address caller, address adapter);

    /// @dev A hook was called by someone other than the vault.
    error NotVault(address caller, address vault);

    /// @dev `tokenId` already carries a reservation (active, claimed or forfeited). One per NFT.
    error DuplicateReservation(uint256 tokenId);

    /// @dev No reservation was ever recorded under `tokenId`.
    error UnknownReservation(uint256 tokenId);

    /// @dev The reservation under `tokenId` has already been paid out.
    error AlreadyClaimed(uint256 tokenId);

    /// @dev The reservation under `tokenId` was forfeited (an exit before the cliff, or a
    ///      rebalance that took out all but a trace of the value).
    error Forfeited(uint256 tokenId);

    /// @dev The cliff has not passed yet. `unlockAt` is the reservation's own.
    error CliffNotReached(uint256 unlockAt, uint256 blockTimestamp);

    /// @dev The escrow holds less of the bonus token than this claim pays. The claim succeeds
    ///      once the company funds the escrow; nothing is paid in part.
    error InsufficientFunds(uint256 needed, uint256 balance);

    /// @dev Every wei held is owed (or more is owed than is held), so there is nothing to recover.
    error NoSurplus();

    /// @dev A named recovery asked for more than the surplus, `balance - totalReserved`.
    error SurplusExceeded(uint256 requested, uint256 available);

    /// @dev The new position would hold `shareBps` of its value in the bonus token, under the
    ///      `minShareBps` a position with an active bonus needs. `atMeanPrice` false: at the current
    ///      price (the pool's, before the trades of the current second), so another range is needed.
    ///      True: the range is fine now but not yet at the pool's mean, so the price has just fallen;
    ///      the same call passes once the mean has caught up.
    ///      Also raised with `shareBps` zero and `atMeanPrice` false when a trade of the current second
    ///      has moved the pool and the new position holds NONE of the bonus token at the tick the pool
    ///      stands at now: another range is needed there too.
    error BonusTokenShareTooLow(uint256 shareBps, uint256 minShareBps, bool atMeanPrice);

    /// @dev At the pool's mean tick the value alone would leave over 1 % of the bonus less than at the
    ///      current tick: the price has moved and the mean still trails it. The rebalance is refused and
    ///      not cut; the same call passes once the mean has caught up. `currentTick` is the pool's tick
    ///      before the trades of the current second, so the rebalance's own swap never raises this.
    error PriceNotSettled(int24 currentTick, int24 meanTick);

    /// @dev `renounceOwnership` is disabled: it would freeze the upgrade path forever.
    error RenounceDisabled();

    // ──────────────────────── Constants ────────────────────────

    /// @notice The window whose mean tick prices both positions of a rebalance, in seconds. The
    ///         adapter prices the deposit over the same 30 minutes. Read from the pool directly, so
    ///         the vault's operator-tier `setTwapParams` has no say in it.
    uint32 public constant VALUATION_WINDOW = 1800;

    /// @notice The least share of its value a new position must hold in the bonus token, in basis
    ///         points: 40 %. The adapter's band check never accepts a purchase under about 41 %, so
    ///         every range like the campaign's own passes.
    uint256 public constant MIN_SHARE_BPS = 4_000;

    // ──────────────────────── Immutables ───────────────────────

    /// @notice The token every bonus is denominated and paid in ($ASSET).
    /// @dev Implementation bytecode, not proxy storage — see the contract note.
    IERC20 public immutable bonusToken;

    /// @notice The vault (the PROXY) whose notifications this escrow accepts.
    /// @dev Implementation bytecode, not proxy storage — see the contract note.
    address public immutable vault;

    /// @notice True when the bonus token is the pool's token0; positions are valued in it.
    bool public immutable bonusIsToken0;

    /// @notice The vault's Uniswap V3 pool, whose mean tick prices a rebalanced position.
    /// @dev Implementation bytecode, not proxy storage — see the contract note.
    IUniswapV3Pool public immutable pool;

    // ──────────────────────── Storage ──────────────────────────

    /**
     * @notice One bonus, as recorded at deposit time and changed only by rule afterwards.
     * @dev The first four fields share one slot; `amount` is a full `uint256` so no bonus is
     *      unrepresentable and no cast can truncate one.
     */
    struct Reservation {
        /// Sole payout address, written once at {reserve} and carried through every move.
        address beneficiary;
        /// Timestamp from which the bonus may be claimed. Before it, the reservation is active.
        uint64 unlockAt;
        /// True once paid. Set BEFORE the transfer.
        bool claimed;
        /// True once lost: an exit before the cliff, or a rebalance that left no value.
        bool forfeited;
        /// The bonus, in `bonusToken` units. Zero once forfeited.
        uint256 amount;
    }

    /// @custom:storage-location erc7201:real.lp.storage.BonusEscrow
    struct BonusEscrowStorage {
        /// The only account allowed to {reserve}. Zero closes the reserve path.
        address adapter;
        /// Sum of every amount neither claimed nor forfeited (I1).
        uint256 totalReserved;
        /// Position NFT id => its bonus.
        mapping(uint256 => Reservation) reservations;
    }

    /**
     * @dev ERC-7201 slot for {BonusEscrowStorage}, computed as
     *      `keccak256(abi.encode(uint256(keccak256("real.lp.storage.BonusEscrow")) - 1)) & ~bytes32(uint256(0xff))`.
     *      Pinned as a literal because it must never move: it IS the obligations' address.
     *      `test/forge/unit/BonusEscrowBranches.t.sol` recomputes it and fails if it drifts.
     */
    bytes32 private constant BONUS_ESCROW_STORAGE =
        0x206c24b685fdfe8aa4f7e59e2f442e89924a4d38c64044591f2a80ed05456200;

    function _escrowStorage() private pure returns (BonusEscrowStorage storage $) {
        assembly {
            $.slot := BONUS_ESCROW_STORAGE
        }
    }

    // ──────────────────────── Events ───────────────────────────

    /// @notice The reserve right moved. Carries both sides; zero means the path is closed.
    event AdapterSet(address previousAdapter, address newAdapter);

    /// @notice A bonus was recorded for a freshly staked position.
    event BonusReserved(uint256 indexed tokenId, address indexed beneficiary, uint256 amount, uint64 unlockAt);

    /// @notice A bonus was paid to its recorded beneficiary.
    event BonusClaimed(uint256 indexed tokenId, address indexed beneficiary, uint256 amount);

    /// @notice A bonus was lost: the position left the vault before the cliff. `amount` is what
    ///         was owed until this transaction.
    event BonusForfeited(uint256 indexed tokenId, address indexed beneficiary, uint256 amount);

    /// @notice A bonus followed its position to a new NFT through a rebalance before the cliff,
    ///         scaled by the share of the position's value that stayed staked.
    ///         `newAmount` is never above `previousAmount`; zero means the reservation is now
    ///         forfeited.
    event BonusMoved(
        uint256 indexed oldTokenId,
        uint256 indexed newTokenId,
        address indexed beneficiary,
        uint256 previousAmount,
        uint256 newAmount
    );

    /// @notice The unreserved balance left the escrow.
    event SurplusRecovered(address to, uint256 amount);

    // ──────────────────────── Modifiers ────────────────────────

    /// @dev The vault's two notifications, and nothing else, come through here.
    modifier onlyVault() {
        if (msg.sender != vault) revert NotVault(msg.sender, vault);
        _;
    }

    // ──────────────────────── Constructor ──────────────────────

    /**
     * @notice Deploys the IMPLEMENTATION. It holds no state of its own and is never called
     *         directly; the proxy in front of it runs {initialize}.
     * @param bonusToken_ The token every bonus is paid in. Must be one of the vault's pool tokens.
     * @param vault_ The vault PROXY whose notifications this escrow accepts.
     * @dev The pool is read from the vault, never configured, and must hold the history of
     *      {VALUATION_WINDOW} ({OracleHistory-requireServes}, the rule of audit L-04), so
     *      {onRebalance} can never revert for a lack of it. `_disableInitializers()` stops anyone
     *      from initialising the bare implementation.
     */
    constructor(IERC20 bonusToken_, address vault_) {
        if (address(bonusToken_) == address(0) || vault_ == address(0)) revert ZeroAddress();

        address token0_ = IBonusEscrowVault(vault_).token0();
        address token1_ = IBonusEscrowVault(vault_).token1();
        if (address(bonusToken_) == token0_) {
            bonusIsToken0 = true;
        } else if (address(bonusToken_) != token1_) {
            revert BonusTokenNotInPool(address(bonusToken_), token0_, token1_);
        }

        IUniswapV3Pool pool_ = IUniswapV3Pool(IBonusEscrowVault(vault_).pool());
        OracleHistory.requireServes(pool_, VALUATION_WINDOW);

        bonusToken = bonusToken_;
        vault = vault_;
        pool = pool_;

        _disableInitializers();
    }

    // ──────────────────────── Initializer ──────────────────────

    /**
     * @notice One-time setup, executed on the PROXY in its own deployment transaction.
     * @param owner_   Owner: the `TimelockController` that owns the rest of the stack.
     * @param adapter_ The adapter allowed to {reserve}. `address(0)` leaves the reserve path
     *                 closed; the deploy scripts open it in the same timelock batch that links
     *                 the vault to this escrow, so neither half goes live without the other.
     * @dev `AdapterSet(address(0), adapter_)` is emitted either way, so the adapter history is
     *      complete from block one.
     */
    function initialize(address owner_, address adapter_) external initializer {
        __Ownable_init(owner_);
        __Ownable2Step_init();

        _escrowStorage().adapter = adapter_;

        emit AdapterSet(address(0), adapter_);
    }

    // ──────────────────────── Views ────────────────────────────

    /// @notice The only account allowed to {reserve}. Zero means the reserve path is closed.
    function adapter() external view returns (address) {
        return _escrowStorage().adapter;
    }

    /// @notice Sum of every bonus still owed — neither claimed nor forfeited. May exceed the
    ///         balance: reservations are recorded whatever the balance is.
    function totalReserved() external view returns (uint256) {
        return _escrowStorage().totalReserved;
    }

    /// @notice The bonus recorded under `tokenId`. A zero `beneficiary` means "no such reservation".
    function reservationOf(uint256 tokenId)
        external
        view
        returns (address beneficiary, uint256 amount, uint64 unlockAt, bool claimed, bool forfeited)
    {
        Reservation storage r = _escrowStorage().reservations[tokenId];
        return (r.beneficiary, r.amount, r.unlockAt, r.claimed, r.forfeited);
    }

    /// @notice What {claim} would pay once the escrow holds enough: the amount when the cliff has
    ///         passed and the reservation is neither claimed nor forfeited, zero otherwise.
    /// @dev Deliberately total rather than reverting, and deliberately blind to the balance: a
    ///      keeper or the frontend compares it with `bonusToken.balanceOf(escrow)` itself.
    function claimable(uint256 tokenId) external view returns (uint256) {
        Reservation storage r = _escrowStorage().reservations[tokenId];
        if (r.beneficiary == address(0) || r.claimed || r.forfeited || block.timestamp < r.unlockAt) return 0;
        return r.amount;
    }

    /// @notice True while the reservation under `tokenId` can still be forfeited or scaled: it
    ///         exists, is neither claimed nor forfeited, and its cliff has not passed.
    function isActive(uint256 tokenId) external view returns (bool) {
        return _isActive(_escrowStorage().reservations[tokenId]);
    }

    /**
     * @notice What a rebalance of `tokenId` from `old_` to `new_` would leave of its bonus right now.
     * @param tokenId The staked position.
     * @param old_ The position as it stands (range and liquidity, from the position manager).
     * @param new_ The range the holder chose and the liquidity the mint would produce.
     * @return amount The bonus as recorded.
     * @return newAmount The bonus after the move; zero means it would be forfeited for good.
     * @dev For a site to show before the wallet signs. A rebalance does not touch a reservation
     *      that is not active, so both figures are then the recorded amount and no oracle is read.
     *      Reverts with {BonusTokenShareTooLow} or {PriceNotSettled} when the rebalance would, so a
     *      site can tell the holder before the wallet signs: pick another range, or wait. It reads
     *      the two prices {onRebalance} reads, and the rebalance's own swap moves neither: given the
     *      liquidity the mint really produces, the figure is the one the rebalance leaves, unless
     *      another trade moves the pool in between.
     */
    function previewRebalance(uint256 tokenId, Snapshot calldata old_, Snapshot calldata new_)
        external
        view
        returns (uint256 amount, uint256 newAmount)
    {
        Reservation storage r = _escrowStorage().reservations[tokenId];
        amount = r.amount;
        newAmount = _isActive(r) ? _scaled(amount, old_, new_) : amount;
    }

    // ──────────────────────── Adapter function ─────────────────

    /**
     * @notice Records a bonus for a position the adapter has just staked for `beneficiary`.
     * @param tokenId     The position NFT. One reservation per NFT, ever.
     * @param beneficiary Sole payout address.
     * @param amount      The bonus, in `bonusToken` units, as the adapter computed it.
     * @param unlockAt    Timestamp from which it may be claimed.
     * @dev Adapter tier only. NO balance check of any kind (override O2): the bonus is recorded
     *      whatever this contract holds, and {claim} reverts until it is funded.
     */
    function reserve(uint256 tokenId, address beneficiary, uint256 amount, uint64 unlockAt) external {
        BonusEscrowStorage storage $ = _escrowStorage();

        address adapter_ = $.adapter;
        if (msg.sender != adapter_) revert NotAdapter(msg.sender, adapter_);
        if (beneficiary == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();

        Reservation storage r = $.reservations[tokenId];
        if (r.beneficiary != address(0)) revert DuplicateReservation(tokenId);

        r.beneficiary = beneficiary;
        r.unlockAt = unlockAt;
        r.amount = amount;
        $.totalReserved += amount;

        emit BonusReserved(tokenId, beneficiary, amount, unlockAt);
    }

    // ──────────────────────── Vault notifications ──────────────

    /**
     * @notice The vault reports that `tokenId` left it through `unstake`.
     * @dev Vault only. An ACTIVE reservation is forfeited; anything else returns at once. No
     *      external call and no transfer, so it fits the vault's fixed gas allowance with a wide
     *      margin and has nothing that could make the exit revert (I4) — the vault calls it
     *      inside `try` anyway.
     */
    function onUnstake(uint256 tokenId) external onlyVault {
        BonusEscrowStorage storage $ = _escrowStorage();
        Reservation storage r = $.reservations[tokenId];
        if (!_isActive(r)) return;

        uint256 amount = r.amount;
        $.totalReserved -= amount;
        r.amount = 0;
        r.forfeited = true;

        emit BonusForfeited(tokenId, r.beneficiary, amount);
    }

    /**
     * @notice The vault reports that `oldTokenId` was re-ranged into `newTokenId` under the same
     *         staker. `old_` is the old position as it was before its liquidity was withdrawn;
     *         `new_` is the new position as minted.
     * @dev Vault only, called with no `try` (the rebalance fails closed). An inactive reservation
     *      returns at once and reads NO oracle. For an active one the new position must hold enough of
     *      the bonus token ({BonusTokenShareTooLow} otherwise, and the whole rebalance reverts), and
     *      the bonus is scaled by the value that stayed ({PriceNotSettled} when only the trailing mean
     *      would cut it by more than 1 %, and the whole rebalance reverts). See {_scaled}.
     *      The record moves to `newTokenId` (forfeited when the scaled amount is zero) and is
     *      deleted under `oldTokenId`, an NFT the vault burns in this same transaction.
     */
    function onRebalance(uint256 oldTokenId, uint256 newTokenId, Snapshot calldata old_, Snapshot calldata new_)
        external
        onlyVault
    {
        BonusEscrowStorage storage $ = _escrowStorage();
        Reservation storage r = $.reservations[oldTokenId];
        if (!_isActive(r)) return;

        Reservation storage moved = $.reservations[newTokenId];
        if (moved.beneficiary != address(0)) revert DuplicateReservation(newTokenId);

        uint256 amount = r.amount;
        uint256 newAmount = _scaled(amount, old_, new_);

        address beneficiary = r.beneficiary;
        moved.beneficiary = beneficiary;
        moved.unlockAt = r.unlockAt;
        moved.amount = newAmount;
        if (newAmount == 0) moved.forfeited = true;
        $.totalReserved -= amount - newAmount;

        delete $.reservations[oldTokenId];

        emit BonusMoved(oldTokenId, newTokenId, beneficiary, amount, newAmount);
    }

    // ──────────────────────── Claim ────────────────────────────

    /**
     * @notice Pays the bonus recorded under `tokenId` to its recorded beneficiary.
     * @param tokenId The reservation to pay — after a rebalance before the cliff, the NEW id;
     *        after a rebalance past the cliff, the id it had when the cliff passed.
     * @return amount The bonus paid.
     * @dev Callable by anyone, payable only to the beneficiary in storage. All or nothing: when
     *      the escrow holds less than the amount it reverts with {InsufficientFunds} and changes
     *      nothing (I8). `claimed` is set and `totalReserved` decremented BEFORE the transfer.
     */
    function claim(uint256 tokenId) external nonReentrant returns (uint256 amount) {
        BonusEscrowStorage storage $ = _escrowStorage();
        Reservation storage r = $.reservations[tokenId];

        address beneficiary = r.beneficiary;
        if (beneficiary == address(0)) revert UnknownReservation(tokenId);
        if (r.claimed) revert AlreadyClaimed(tokenId);
        if (r.forfeited) revert Forfeited(tokenId);
        if (block.timestamp < r.unlockAt) revert CliffNotReached(r.unlockAt, block.timestamp);

        amount = r.amount;
        uint256 balance = bonusToken.balanceOf(address(this));
        if (balance < amount) revert InsufficientFunds(amount, balance);

        r.claimed = true;
        $.totalReserved -= amount;

        bonusToken.safeTransfer(beneficiary, amount);

        emit BonusClaimed(tokenId, beneficiary, amount);
    }

    // ──────────────────────── Owner functions ──────────────────

    /// @notice Points the escrow at the adapter allowed to reserve, or at nothing.
    /// @param newAdapter The new adapter. `address(0)` closes the reserve path.
    /// @dev The adapter is replaceable, not upgradeable: replacing it is a new deployment, this
    ///      call and the vault's `setStakeOperator`, in one timelock batch. Reservations already
    ///      made are unaffected.
    function setAdapter(address newAdapter) external onlyOwner {
        BonusEscrowStorage storage $ = _escrowStorage();
        emit AdapterSet($.adapter, newAdapter);
        $.adapter = newAdapter;
    }

    /**
     * @notice Moves the UNRESERVED balance out: `balanceOf(this) - totalReserved`.
     * @param to Destination for the surplus.
     * @dev The amount is not an argument and cannot be, so no reservation is ever reachable.
     *      Reverts with {NoSurplus} when nothing is free — including while more is owed than held.
     *      No `nonReentrant`: the bound is derived from the live balance and nothing is written
     *      after it — the transfer and the event are the last statements — so a callback that
     *      re-entered {claim} would only pay a beneficiary out of money that was never the surplus.
     */
    function recoverSurplus(address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        _recoverSurplus(to, _surplus());
    }

    /**
     * @notice Moves a NAMED amount of the unreserved balance out, at most
     *         `balanceOf(this) - totalReserved`.
     * @param to     Destination for the amount.
     * @param amount How much of the surplus to move. Must be positive and at most the surplus.
     * @dev The bound is the same as the one-argument form's: an amount above the surplus reverts
     *      with {SurplusExceeded}, so no reservation is ever reachable. With a surplus of 2,000,
     *      a call with 1,000 pays 1,000 and leaves 1,000 recoverable; a call with 2,500 reverts
     *      `SurplusExceeded(2500, 2000)`. Reverts with {ZeroAmount} on zero and with {NoSurplus}
     *      when nothing is free — including while more is owed than held. `totalReserved` and
     *      every reservation stay untouched. No `nonReentrant`: the bound is derived from the
     *      live balance and nothing is written after it — the transfer and the event are the last
     *      statements — so a callback that re-entered {claim} would only pay a beneficiary out of
     *      money that was never the surplus.
     */
    function recoverSurplus(address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 available = _surplus();
        if (amount > available) revert SurplusExceeded(amount, available);
        _recoverSurplus(to, amount);
    }

    /// @notice UUPS upgrade hook. The owner is the timelock.
    /// @dev Empty body on purpose: `onlyOwner` is the whole authorization.
    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @notice Disabled. Renouncing would freeze `_authorizeUpgrade` forever.
    /// @dev Kept `onlyOwner` and not `view`, so it keeps the ABI of the call it overrides.
    function renounceOwnership() public override onlyOwner {
        revert RenounceDisabled();
    }

    // ──────────────────────── Internal helpers ─────────────────

    /// @dev `balanceOf(this) - totalReserved`, read live. Reverts {NoSurplus} when nothing is
    ///      free — including while more is owed than held.
    function _surplus() private view returns (uint256) {
        uint256 balance = bonusToken.balanceOf(address(this));
        uint256 reserved = _escrowStorage().totalReserved;
        if (balance <= reserved) revert NoSurplus();
        return balance - reserved;
    }

    /// @dev The one body both {recoverSurplus} forms end in: the transfer, then the event.
    function _recoverSurplus(address to, uint256 amount) private {
        bonusToken.safeTransfer(to, amount);
        emit SurplusRecovered(to, amount);
    }

    /// @dev Exists, not claimed, not forfeited, cliff not reached.
    function _isActive(Reservation storage r) private view returns (bool) {
        return r.beneficiary != address(0) && !r.claimed && !r.forfeited && block.timestamp < r.unlockAt;
    }

    /**
     * @dev The share rule and the value scaling, at the pool's current tick and at its mean tick over
     *      {VALUATION_WINDOW}; the smaller amount. The current price is checked first, so the error
     *      says "another range" before it says "wait". The OLD position counts with its value only:
     *      its mix is the market's doing and not the holder's.
     *      When the mean's result is lower than the current one by more than 1 % of `amount`, the move
     *      is refused ({PriceNotSettled}). A lower result at the current tick is never refused for that.
     *      The current tick is the pool's tick BEFORE the trades of the current second, read from the
     *      pool's oracle beside the mean, and not `slot0`, which the rebalance's own swap has just
     *      moved (the contract note, WHICH CURRENT PRICE). `slot0` is asked one thing only
     *      ({_requireHeldNow}), between the two share checks, so "another range" still comes before "wait".
     */
    function _scaled(uint256 amount, Snapshot calldata old_, Snapshot calldata new_) private view returns (uint256) {
        (int24 meanTick, int24 currentTick) = OracleHistory.meanAndOpeningTick(pool, VALUATION_WINDOW);
        uint256 atCurrent = _movedAt(amount, old_, new_, currentTick, false);
        _requireHeldNow(new_, currentTick);
        uint256 atMean = _movedAt(amount, old_, new_, meanTick, true);
        // The mean trails a move, and it alone would take more than 1 % of the bonus: wait, do not cut.
        if (atMean < atCurrent && atCurrent - atMean > amount / 100) revert PriceNotSettled(currentTick, meanTick);
        return Math.min(atCurrent, atMean);
    }

    function _movedAt(uint256 amount, Snapshot calldata old_, Snapshot calldata new_, int24 tick, bool atMeanPrice)
        private
        view
        returns (uint256 newAmount)
    {
        uint256 shareBps;
        (newAmount, shareBps) = PositionValue.moveAt(amount, old_, new_, tick, bonusIsToken0);
        if (shareBps < MIN_SHARE_BPS) revert BonusTokenShareTooLow(shareBps, MIN_SHARE_BPS, atMeanPrice);
    }

    /**
     * @dev The contract note, AND THE PRICE NOW. When the pool's tick has moved in the current second
     *      (`slot0` is no longer `currentTick`, the tick before this second's trades), the new position
     *      must hold some of the bonus token at `slot0` too; a position with none of it there is the
     *      other token only, under the price that stands, whatever it held a second ago. In a second
     *      nothing has moved the pool the two ticks are one, and the 40 % share has already said more.
     */
    function _requireHeldNow(Snapshot calldata new_, int24 currentTick) private view {
        (, int24 tickNow,,,,,) = pool.slot0();
        if (tickNow == currentTick) return;
        (, uint256 held) = PositionValue.partsAt(new_.liquidity, new_.tickLower, new_.tickUpper, tickNow, bonusIsToken0);
        if (held == 0) revert BonusTokenShareTooLow(0, MIN_SHARE_BPS, false);
    }
}
