# REAL Finance — ERC20 Delegators Staking Contract

## Overview

Staking pool contracts for REAL Finance. Users stake ASSET tokens on Ethereum (or EVM chain). The contract tracks each staker's time-weighted share and distributes USDC rewards proportionally. Forfeited rewards from early leavers are redistributed to remaining participants.

Two pool contracts live side by side:

- **`StakingPool.sol`** — the original pool. Weight is `amount × seconds`. No signatures.
- **`WeightedStakingPool.sol`** — the current deployment target. Weight is `amount × multiplier × seconds`, where the multiplier is attested off-chain via an EIP-712 signature. Same lifecycle, penalty and forfeiture model as `StakingPool`.

### Lifecycle

1. **Deploy** with `activationEpoch` and `endEpoch` — staking is possible immediately
2. **Before `activationEpoch`** — users can stake and withdraw freely (no penalty, no rewards accrue)
3. **`activationEpoch` → `endEpoch`** (active period) — weight accumulates, `withdraw()` forfeits weight + linear penalty
4. **After `endEpoch`** — `unstake()` returns staked tokens + proportional USDC rewards
5. Owner calls `addRewards(amount)` to set the reward pool size; USDC is transferred from the caller via `safeTransferFrom`

### Key Functions (WeightedStakingPool)

| Function | When | Effect |
|---|---|---|
| `stake(amount, weight, deadline, signature)` | Before `endEpoch` | Deposit tokens; weight starts at `max(stakeTime, activationEpoch)`. Signature **mandatory** |
| `withdraw(amount, weight, deadline, signature)` | Before `endEpoch` | Before activation: free exit. During active: forfeit weight + penalty. Signature optional — `0x` resets the multiplier to `BASE_WEIGHT` |
| `updateWeight(weight, deadline, signature)` | Before `endEpoch`, stake > 0 | Change the multiplier without moving tokens. Signature **mandatory** |
| `unstake()` | After `endEpoch`, `totalRewards > 0` | Returns tokens + proportional USDC rewards |
| `emergencyUnstake()` | After `endEpoch` | Returns tokens, forfeits all rewards |
| `addRewards(amount)` | Any time (owner) | Transfers USDC from caller and increases reward counter |
| `setSigner(address)` | Any time (owner) | Rotate the attestation signer; invalidates outstanding signatures |

`StakingPool` exposes the same set minus `updateWeight`/`setSigner`, with `stake(amount)` and `withdraw(amount)`.

## LP Staking (V1)

A second stack, independent of the pools above: users provide Uniswap V3 ASSET-USDC
liquidity and are rewarded in `$ASSET` and the Overture token (`$OVTR`, contract
`TokenOverture`), and in any further reward token the timelock adds. It shares no contract, no
owner and no token with `StakingPool` / `WeightedStakingPool`.

ALL FIVE LP contracts are UUPS implementations behind `deploy/LPProxy.sol` (OZ `ERC1967Proxy`,
nothing added), and every proxy is owned by the `LPTimelock` (`deploy/LPTimelock.sol`, OZ's
`TimelockController` plus a term-limited canceller role, 48 h on mainnet) from its own deployment
transaction onwards. The canceller role: an offer by a timelock self-call, an acceptance by the
appointee inside 7 days, a term of 1 to 180 days, cancel only of operations scheduled before the
term end, `grantRole(CANCELLER_ROLE, …)` blocked, and `_revokeRole` refusing a revocation during
the term by anyone but the holder (`renounceRole` passes at any time) (see the Q1 section of `docs/lp-staking-audit-notes.md`). Ownership
is two-step on all five and `renounceOwnership` reverts. The timelock is replaceable by a
planned switch (`scripts/lp-switch-timelock.js`), because each proxy's owner is storage.

- **`LPStakingVault.sol`** — custody only. Holds staked position NFTs, records who staked each
  one, and lets the staker `rebalance` (pull all liquidity and fees, optional swap, mint a new
  range, refund dust, burn the emptied NFT) without ever losing custody. It computes no rewards
  and stores no dollar values — scoring is off-chain, from the full-state events. `unstake` is
  never gated by a pause switch, a signature or backend liveness. Deposits and `rebalance` have
  one pause switch each — `pauseDeposits` / `unpauseDeposits` (which also stops zaps) and
  `pauseRebalance` / `unpauseRebalance`; a pause takes the guardian or the operator, an unpause the
  operator only (audit L-01).
  It is upgradeable because `stakers[tokenId]` is the only record of who owns each custodied
  NFT. THREE admin tiers — **owner** (the timelock): upgrades, `setZapper`, `setBonusEscrow`,
  `setGuardian`, `setOperator`; **guardian** (a hot key, no delay): the two pauses and nothing
  else; **operator** (a multisig, no delay): `setTwapParams`, `rescuePosition` (the NFT goes to
  the operator), `setGuardian`, and the two pauses as the cold fallback. **Bonus-escrow
  notifications** (`bonusEscrow`, zero = off; born zero on every deploy and set to the escrow by
  the ApeBond route's link batch, part of the mainnet launch deploy since the decision of 14 Oct
  2026; audit notes item 15):
  `unstake` calls `onUnstake(tokenId)` FAIL OPEN (inside `try`, 100,000 gas, a 106,587 gas
  floor, `BonusHookFailed` on revert); `rebalance` calls `onRebalance(old, new, oldSnapshot,
  newSnapshot)` FAIL CLOSED (no `try`)
- **`LPZapper.sol`** — periphery behind a proxy. Sequences USDC → swap → mint →
  `vault.stakeFor` in one transaction and refunds every leftover in the same call. Holds no
  funds and no NFTs between transactions. Its fixed references stay `immutable` in the
  implementation. Owner (the timelock): upgrades, `setOperator`; **operator** (the multisig):
  `setTwapParams`, `sweep`, `rescuePosition` (to the operator). The vault whitelists the PROXY
  address, which never changes across upgrades. `_zapIn` reads `vault.depositsPaused()` and
  reverts `DepositsArePaused` before any USDC moves. Zap-out is out of scope for V1
- **`TokenOverture.sol`** — the Overture token. ERC-20, 18 decimals, EIP-2612 permit (domain =
  the token PROXY), burnable. ERC-20 name "Overture", symbol "OVTR" (`LP_OVERTURE_NAME` /
  `LP_OVERTURE_SYMBOL`). Exactly one `minter` — the `RewardsDistributor` PROXY, predicted by the
  deploy script before it exists — moved by the owner (the timelock) with `setMinter`. Its
  `mint(address to, uint256 amount)` is the `IMintableRewardToken` shape every reward token we
  deploy carries. NO cap of any kind: the operator mints `$OVTR` through the distributor's
  `mintRewardToken`, INTO the distributor (which pays it out by transfer) or to any wallet
- **`RewardsDistributor.sol`** — cumulative-voucher claims for any number of reward tokens. One
  EIP-712 type for every token, `RewardClaim(address token,address user,uint256
  cumulativeAmount,uint256 deadline)` (typehash `0x746a03cb…0c63`, domain `("RealLPRewards",
  "1")`). `claim(token, cumulativeAmount, deadline, signature)` pays `cumulativeAmount -
  claimed[token][user]` by TRANSFER out of the distributor's own pre-funded balance; check
  order paused → `UnknownRewardToken` → `TokenClaimsDisabled` → `ClaimExpired` →
  `NothingToClaim` → `InvalidSignature` → `InsufficientFunds(token, needed, balance)`. There is
  NO cap, budget or running total: a short balance reverts the claim until the company funds the
  contract, nothing else limits it. The signed `user` is always `msg.sender`. It is upgradeable
  because `claimed[token][user]` must survive a fix — the proxy is UPGRADED, never REPLACED
  (SEC-04). Tiers — **owner** (the timelock): upgrades, `addRewardToken(token, conditional,
  claimsEnabled)`, `setRewardTokenEnabled`, `setClaimsEnabled`, `setGuardian`, `setOperator`;
  **guardian**: `pause`; **operator**: `setSigner`, `recoverExcess(token, amount)` (to the
  operator), `mintRewardToken(token, to, amount)` (mints a registered token whose minter is the
  distributor to one wallet, outside the claim flow; `$ASSET` — stored as `asset()`, appended to
  the namespace in v2 — is refused by address with `AssetNotMintable`, whoever calls),
  `setGuardian`, `pause`, `unpause`. A v1 proxy (stack #6) migrates with `upgradeToAndCall(impl,
  initializeV2($ASSET))` through the timelock (`initializeV2` is `reinitializer(2) onlyOwner`). Launch tokens: `$ASSET` (conditional, claims CLOSED,
  opened later by the timelock) and `$OVTR` (unconditional, claims open). `enabled` only decides
  whether the registry may schedule a token; `claimsEnabled` gates `claim`. A leaked signer key
  can take the funded balances until the guardian pauses — keep the guardian hot
- **`LPEpochRegistry.sol`** — the on-chain emission SCHEDULE: per epoch `startsAt`, `endsAt` and
  the quantity of each reward token. The OPERATOR writes it with no delay (`scheduleEpoch`,
  `setEpochAmount`, `updateEpochBounds`, `cancelEpoch`); the owner upgrades it and moves the
  operator. Rules: ids `epochCount + 1`, never reused; bounds on the 900-s grid; nothing is
  scheduled or changed less than 30 minutes before its start (`SCHEDULE_MARGIN`); live epochs
  never overlap; bounds and cancel only on the last live epoch; every amount names a registered,
  enabled reward token. It bounds nothing — the backend spreads each quantity over the epoch's
  15-minute intervals

The ApeBond route (B.3 decision document 2026-10-01, overrides 2026-10-05) is two more contracts
and three libraries beside the stack above, deployed only when `LP_APEBOND_ENABLED=1` (or later
by `scripts/deploy-apebond.js`). Sepolia test stack #6 carries it since 6 Oct, and it is part of
the **mainnet launch deploy** since the decision of 14 Oct 2026 (path (a), `LP_APEBOND_ENABLED=1`).
An un-flagged run is byte-for-byte the stack above, with `bonusEscrow = 0`:

- **`BonusEscrow.sol`** — the whole life of a bonus, behind a **UUPS proxy**: reserve, move,
  scale, forfeit, pay. Reservations are keyed by the position's `tokenId` (no purchase id);
  `bonusToken` ($ASSET), `vault` and `bonusIsToken0` are implementation immutables. **Reserve now,
  fund later, no ceiling**: `reserve` (adapter only) records the bonus whatever the balance is,
  and `claim(tokenId)` (anyone; pays the recorded beneficiary) reverts
  `InsufficientFunds(needed, balance)` until the company funds the escrow — all or nothing. The
  bonus is **conditional on staying staked through the cliff**: the vault's `onUnstake` forfeits an
  active reservation (exists, not claimed, not forfeited, before `unlockAt`), and `onRebalance`
  moves it to the new `tokenId` only when at least 40 % (`MIN_SHARE_BPS`) of the new position's value
  is $ASSET, at the pool's current tick and at its 30-minute mean, else the rebalance reverts
  `BonusTokenShareTooLow(shareBps, minShareBps, atMeanPrice)` and nothing is lost (the current tick is
  the one the pool stood at BEFORE the trades of the current second, `OracleHistory.meanAndOpeningTick`,
  never `slot0`, which the rebalance's own swap leg has just moved; and when `slot0` differs from it the
  new position must also hold SOME $ASSET at `slot0`, else the same error with a share of zero, so a real
  jump of this second cannot leave a range around the earlier price as USDC under the price; what the
  second of a real jump still allows, by decision of 2026-12-31, is a range whose upper price edge the
  holder's own sale reaches: USDC under the price by the footprint of that sale, see item 18 of
  `docs/lp-staking-audit-notes.md`; since 2026-12-30); the bonus is scaled
  by `min(1, valueNew / valueOld)` at the same two ticks, the smaller result, and when the mean's result
  is lower than the current tick's by more than 1 % of the bonus the rebalance reverts
  `PriceNotSettled(currentTick, meanTick)` instead (`previewRebalance` shows it beforehand); after
  the cliff both hooks return at once and nothing can touch the bonus (a post-cliff rebalance
  leaves it under the OLD id). `recoverSurplus(to)` moves `balance − totalReserved` and
  `recoverSurplus(to, amount)` moves a named amount of it, reverting
  `SurplusExceeded(requested, available)` above the surplus; both revert `NoSurplus` while more is
  owed than held. **No pause, no guardian, no admin function that touches a reservation.** Owner
  (the timelock): upgrades, `setAdapter`, `recoverSurplus` (both forms)
- **`ApeBondPositionAdapter.sol`** — the gate SoulZap deposits through, `Ownable2Step` with
  `renounceOwnership` disabled (audit L-03), REPLACED rather than upgraded (one timelock batch:
  `adapter.acceptOwnership()` while it is nominated, `vault.setStakeOperator(new, true)`,
  `vault.setStakeOperator(old, false)`, `escrow.setAdapter(new)`). **It computes the bonus**:
  `depositFor(tokenId, campaignId, beneficiary)` values the position with
  `PositionValue.valueAt` at the mean tick of its own `valuationWindow` (1800 s, owner-set,
  300..3600 s, audit L-02; reverting when spot is outside the vault's TWAP bounds),
  takes the campaign's `bonusBps` of it, and reserves nothing below the campaign's
  `minBonusAmount` (the purchase is still staked). **No signature, no purchase id, no limit of any
  kind**: a campaign is its two price offsets (`downTicks`, `upTicks`) and its `toleranceTicks`
  around the pool price at the purchase (`campaignRange` places the band around the spot tick at
  each deposit; an NFT edge further off reverts `TickRangeOutsideTolerance`), its cliff (at least
  the adapter's immutable `minCliffSeconds`, audit C-14), rate and minimum. **The fee passes
  through (2026-12-31)**: a campaign's fee setting (`setCampaignFee(campaignId, feeBps, feeReceiver)`,
  250 bps for ApeBond's 2.5 % of the input, kept apart from the campaign) makes every deposit bring at
  least that share of the position's LOWEST value at three prices (the valuation mean, `slot0`, the
  vault's own mean) in the pool's token that is not the bonus token, else
  `FeeBelowRequired(paid, required)`; the adapter then forwards its WHOLE balance of that token
  (`CampaignFeeForwarded`; the adapter itself is refused as the receiver, `InvalidFeeReceiver`). The scripts
  refuse a campaign without a fee setting, and `lp-timelock.js` refuses to make an adapter live that has one
  switched on. **A bonus needs 40 %
  `$ASSET` in the position (2026-12-31)**: `BonusTokenShareTooLow`, the escrow's rebalance rule at the
  purchase with its constants (`SHARE_WINDOW` 1800, `MIN_SHARE_BPS` 4000), at the tick before this
  second's trades and at the 30-minute mean, some of it at `slot0`; not asked without a bonus. The
  adapter live on C-Chain since the launch (`0x961D…3549`) has NEITHER: both come with a new
  deployment and `replace-adapter` (scripts/README.md). `depositFor`
  writes no storage (transient reentrancy lock and receive window). No rescue, no sweep, no
  arbitrary call. Owner (the timelock): `setCampaign`, `setCampaignEnabled`, `setCampaignFee`, `setCampaignCaller`,
  `setSoulZapCaller`, `setGuardian`; the vault's operator (read live from `vault.operator()`,
  audit C-29): `setGuardian`, `pauseDeposits` and `unpauseDeposits` (the only tier that unpauses,
  audit L-01); guardian (a pause key): `pauseDeposits`
- **`libraries/TickMath.sol`, `libraries/LiquidityAmounts.sol`** (vendored from Uniswap's 0.8
  branches, GPL-2.0-or-later headers kept — open item O6) and **`libraries/PositionValue.sol`**
  (ours): the ONE valuation the adapter and the escrow share

The vault's side (lane 1; on mainnet it is switched on by the route's link batch, part of the
launch deploy since the decision of 14 Oct 2026) is item 15 of the audit notes; lane 2 adds the
**stake-operator allowlist** (`setStakeOperator`, owner tier), appended after `bonusEscrow` in the
vault's namespace, which is what lets the adapter call `stakeFor`.

Both `LPStakingVault` and `LPZapper` inherit `TwapGuard`: a swap leg reverts when spot
deviates from the pool TWAP by more than `maxTwapDeviationTicks`. The guard's `pool` is
`immutable` on both; its two parameters live in an ERC-7201 namespace that each proxy's
`initialize` seeds. Callers still carry their own `amountOutMin` / `amount0Min` / `amount1Min`
— the guard is a manipulation circuit breaker, not a pricing oracle. The parameter is a tick
count, not bps: the window is bounded to 300–3600 s and the ceiling to 1823 ticks.
`scripts/deploy-lp-staking.js` keeps the human knob in bps and converts with
`floor(ln(1 + bps/1e4) / ln(1.0001))` — 500 bps = 487 ticks, 1000 = 953, 2000 = 1823.
`amountIn == 0` skips the swap and therefore the guard, deliberately.

Both also refuse unsolicited position NFTs: `onERC721Received` accepts a safe transfer only
inside their own mint/stake flow, and both carry a `rescuePosition(tokenId)` that sends a
stranded NFT to their `operator()`. The vault's is restricted to `stakerOf(tokenId) ==
address(0)`, so a staked position can never be reached by it.

Deliberate design choices an auditor is expected to question are written up in
`docs/lp-staking-audit-notes.md`: `recoverExcess` timing (item 1), two-step ownership on all
five (item 3), no cap and funding (item 5), the schedule bounds nothing (item 6), SEC-04
(item 10), upgradeability and the tiers (item 14), the vault's escrow notifications (item 15),
the ApeBond adapter (item 17) and the bonus escrow (item 18).

### Deploy order

`scripts/deploy-lp-staking.js` does all of it in one run, schedules nothing, waits out no delay
and leaves nothing to hand over:

1. Config, local validation and the on-chain checks: the pool triple, the token decimals
   (ASSET 18 / USDC 6), and the **factory check** — `factory.getPool(token0, token1, fee) ==
   LP_POOL`
2. `LPTimelock(LP_TIMELOCK_MIN_DELAY, [multisig], [multisig], address(0))`
3. Predict the distributor PROXY: `getCreateAddress({from: deployer, nonce: M + 3})` — token
   implementation M, token proxy M + 1, distributor implementation M + 2, distributor proxy
   M + 3; then `TokenOverture` implementation + `LPProxy`, `initialize(name, symbol, timelock,
   minter = predicted distributor)`
4. `RewardsDistributor` implementation (no constructor arguments) + `LPProxy`,
   `initialize(timelock, guardian, operator, signer, asset = LP_ASSET, [{ASSET, conditional,
   claims = LP_ASSET_CLAIMS_ENABLED (default 0)}, {OVTR, unconditional, claims open}])`; recorded,
   then asserted equal to the prediction (fatal: the run stops before the registry)
5. `LPEpochRegistry(distributor)` implementation + `LPProxy`, `initialize(timelock, operator)`
6. Predict the zapper PROXY: `getCreateAddress({from: deployer, nonce: N + 3})` — vault
   implementation N, vault proxy N + 1, zapper implementation N + 2, zapper proxy N + 3
7. `LPStakingVault(positionManager, pool, token0, token1, fee, router)` + `LPProxy`,
   `initialize(timelock, guardian, operator, predictedZapper, twapWindow, maxDeviationTicks)`;
   `bonusEscrow` stays zero
8. `LPZapper(vault, positionManager, pool, token0, token1, fee, router, usdc, asset)` +
   `LPProxy`, `initialize(timelock, operator, twapWindow, maxDeviationTicks)`; recorded FIRST,
   then asserted equal to the prediction (the repair if not: `setZapper` through the timelock)
9. `pool.increaseObservationCardinalityNext(target)` — permissionless
10. Post-deploy verification of all five proxies (ERC-1967 implementation slot, EMPTY admin
    slot, owner == timelock, pendingOwner == 0), the token's name/symbol/minter (== the
    distributor proxy)/zero supply, the distributor's `asset()`, `rewardTokens()` and flags and
    `REWARD_CLAIM_TYPEHASH`, the registry's
    distributor/operator/`epochCount == 0`/constants, `vault.bonusEscrow() == 0`, the zapper's
    operator, the timelock's roles; the address summary, the verify commands (two per proxy),
    and the operator's next steps

Every proxy is born through `scripts/lib/proxies.js` `deployProxyPair`:
`upgrades.validateImplementation`, the implementation, the `LPProxy` with the `initialize`
calldata, and `upgrades.forceImport`, which records the storage layout in
`.openzeppelin/<network>.json` (committed on named networks; OS temp dir on dev chains).

After the deploy the operator multisig, with no delay, funds the distributor and schedules epoch 1.
Funding uses `scripts/lp-fund-rewards.js` (`$OVTR` through `mintRewardToken`). Epoch 1 is a test
epoch of 50 `$OVTR` and 30 `$ASSET` over 3 days (decided 2026-11-11), funded with exactly those
amounts: `LP_FUND_OVTR_AMOUNT=50`, `LP_FUND_ASSET_AMOUNT=30`, `LP_EPOCH1_OVTR_AMOUNT=50` and
`LP_EPOCH1_ASSET_AMOUNT=30` (whole tokens). Epoch 1 is scheduled at least 30 minutes ahead
(`scripts/lp-epoch.js`). The production figures, 7,500 `$OVTR` and 3,000 `$ASSET` over 7 days, belong
to the first production epoch, probably epoch 2 or 3, which is scheduled with `EPOCH_AMOUNTS`. The
start time of each epoch is given at scheduling time.
A new reward token later: `scripts/add-reward-token.js` + the `addRewardToken` timelock
operation, then funding and `lp-epoch.js set-amount`.

### Operational gotchas

- **Fund before claims.** A claim of a token the distributor does not hold enough of reverts
  `InsufficientFunds(token, needed, balance)`; nothing pays partially and nothing else limits a
  claim. Keep the funded balance close to what is owed: it is also what a leaked signer key
  could take before the guardian pauses
- **Schedule at least 30 minutes ahead, on the grid.** `LPEpochRegistry` refuses a start less
  than `SCHEDULE_MARGIN` (1800 s) away and any bound off the 900-s grid. A Safe transaction can
  sit for hours: check the time it will EXECUTE. To change an earlier future epoch, cancel back
  to it and schedule again
- **`$ASSET` claims are closed at launch** and opened by the timelock
  (`setClaimsEnabled(ASSET, true)`, 48 h). `$OVTR` claims are open from the deploy
- **Grow the oracle, then wait, then deploy.** `increaseObservationCardinalityNext` only
  allocates observation slots; the pool switches to the grown size when its index wraps, one
  write per block (`scripts/grow-oracle.js` forces those writes). Since audit L-04 a vault or a
  zapper cannot be born on a pool that does not yet hold its window's history: `initialize`
  reverts `CardinalityTooLow` or `HistoryTooShort`, and `deploy-lp-staking.js` stops before
  sending anything. So the order is seed liquidity, grow and fill the oracle, wait out the
  longest window, then deploy. After that, `observe()` can no longer revert `OLD` for a
  configured window. `stake`, `unstake` and a swap-free `rebalance` never read the oracle
- **The oracle is sized, not guessed (audit L-04).** Every window setter (the vault's and the
  zapper's `initialize` and `setTwapParams`) reverts unless the pool's CURRENT
  `observationCardinality` is at least `window + 1` (one second per slot since 2026-11-20, for
  Avalanche; it was `ceil(window / 6) + 1`) and `observe([window, 0])` succeeds
  (`libraries/OracleHistory.sol`). The deploy script checks the same before it sends anything, so
  the pool must be grown AND wrapped first (`scripts/grow-oracle.js`)
- **Guard defaults are wide on purpose.** `LP_TWAP_WINDOW=300`, `LP_TWAP_MAX_DEVIATION_BPS=1000`
  (= 953 ticks). A narrow guard locks `rebalance` out exactly when a position has fallen out
  of range and needs re-ranging; the caller's own minimums are the primary protection
- **`BonusHookFailed` must be alerted on** whenever a bonus escrow is linked: it means an exit
  completed while the escrow's forfeiture failed

## Staking v3 (the transition campaign, 2026-11-09)

Three more UUPS proxies under `contracts/staking-v3/`, owned by the `LPTimelock` after a two-step
handover (the deployer wires them, nominates the timelock, the timelock batch accepts):

- **`WeightedStakingPoolV3.sol`** — the pool of **Road to Mainnet Staking** (the name for people
  since the correction of 2026-12-10; the code keeps "V3"). It pays a USDC reward pool split after
  the end by weight and charges a penalty for leaving early, like the earlier campaign, WITHOUT the
  signed multiplier: a wallet's rate is `amount + bonus` (principal + the loyalty bonus of the stake,
  `stakeInfo(user)`), weight = rate x seconds inside `[activationEpoch, endEpoch]`, a checkpoint
  before every change. `stake(amount, deadline, signature)` behind the backend's EIP-712
  `StakeVoucher(address user,uint256 nonce,uint256 deadline)` (domain `WeightedStakingPool` / `1`,
  signed by `signer`, per-user nonce) adds its own 5 % bonus to the rate before the cutoff and
  reserves it (`STAKE_BONUS_BPS` 500, route 4, `previewStakeBonus`); `stakeFor(user, amount)` (only
  `migrator`; tokens pulled from the migrator); `creditBonus(user, amount)` (only the linked bonus
  vault: its `reserve` credits a route bonus; `reserveLp` is never credited); `recordBurnTime(holder,
  burnTime)` (only `migrator`: the delivery module dates the weight of a delivery back to the burn,
  transient storage); `withdraw(amount)` before the end (from the activation: a penalty 50 % -> 5 %
  in a straight line to `penaltyReceiver`, the weight of the amount and of the whole bonus forfeited,
  rounded up; always: the bonus to 0 and `bonusVault.onEarlyExit(user)` fail closed);
  `unstake()` after the end (ALWAYS the whole principal; the reward `totalRewards x weight /
  totalEffectiveWeight` only once the pool holds its full target, otherwise the claim is kept for
  `claimReward()`), `emergencyUnstake()` (principal only, no forfeiture, the claim kept);
  `addRewards` / `setRewardTarget` / `recoverExcessRewards` / `setSigner` / `setMigrator` /
  `setBonusVault` / `recoverERC20` (owner; never the reward token), renounce disabled. The stack #6 layout's reward fields are written again
  under their old names; `StakeInfo.weight` holds the bonus (the upgrade validator does not read a
  rename annotation on a struct member); `penaltyReceiver` and `rewardTarget` are appended. Deployed
  FRESH (new proxies only, see below). THE REWARD TARGET (the owner's rule of 2026-12-10): the USDC
  is paid only when the pool holds its FULL target (`rewardTarget`, 82,500 USDC on mainnet,
  `V3_REWARD_TARGET`); `addRewards` fills it in any number of parts, before or after the end, never
  above it (`RewardTargetExceeded`). After the end `unstake()` ALWAYS returns the principal and pays
  the reward only once `rewardsFunded()`; otherwise the wallet keeps its final weight as its claim
  and takes the USDC later with `claimReward()` (`RewardsNotFunded` before the target). A wallet is
  paid once (its weight is cleared, the denominator never shrinks). `emergencyUnstake()` keeps the
  claim too. `setRewardTarget(newTarget)` (owner) repairs a wrong or unreachable target until the
  payout starts (`payoutStarted()`: the first payout on a funded pool, a zero one included;
  `RewardTargetFrozen` after it), never zero or below `totalRewards`; a target equal to
  `totalRewards` opens the payout. The reward pool goes in through a timelock batch (`scripts/v3-add-rewards-batch.js`:
  approve + `addRewards`, at most what is missing to the target; `lp-timelock.js` accepts an
  `approve` only directly before `addRewards` on the staking contract recorded for the chain, and a
  `transfer` only of that reward token and only to the chain's recorded operator Safe).
  - **The 30-day bonus rule (2026-11-17).** Every way into v3.0 (direct stake, "stake more", and
    the three migrator routes, both parts of `moveToLp` included) reserves its FULL rate, never
    scaled by time, only while `block.timestamp < pool.bonusCutoff()` = `endEpoch - 29 days` (30
    or more whole days left, rounded up). From the cutoff on the bonus is ZERO: the stake or route
    still succeeds, the vault is not called, and the route events carry `bonus = 0`. The 30 is
    written once, as `WeightedStakingPoolV3.BONUS_MIN_DAYS_LEFT`, and the migrator reads
    `bonusCutoff()` from the pool (`IWeightedStakingPoolV3Migration`). It replaces the 2026-11-12
    day scale and its "nothing in the last 24 hours" rule. The ApeBonds `BonusEscrow` is a
    different programme and is untouched.
  - **Road to Mainnet Staking is deployed on NEW proxies only (review fix of 2026-12-10).** The
    staking contract is never upgraded into the reward revision in place: a proxy upgraded while it
    holds stakes locks its exits (no reward totals, a zero penalty duration, no reward token).
    `deploy-staking-v3.js` reuses a recorded staking contract only when it already answers
    `rewardToken()`, `penaltyReceiver()` and `rewardTarget()` with this run's values, and
    `deploy-implementation.js` refuses the staking contract kind when the proxy is not on the reward
    revision or holds stakes (`totalStaked() > 0`). The old rule of 2026-11-17 ("upgrade pool and
    migrator in one batch, pool first") applied to the minimal pool and no longer describes a roll-out.
- **`V3BonusVault.sol`** — the bonus book: `reserve(user, amount, unlockAt, route)` (migrator
  only; since 2026-12-10 it also calls `pool.creditBonus(user, amount)`, fail closed) and
  `reserveLp(tokenId, user, amount, unlockAt)` (migrator only, never credited), `onEarlyExit(user)`
  (pool only: forfeits the WHOLE v3 reservation before the unlock and, since 2026-12-10, NO LP
  reservation), `onUnstake` / `onRebalance` (vault only,
  `BonusEscrow` semantics: move + down-only scaling, forfeit before the unlock, no-op after; the same
  rule on a rebalance since 2026-12-29: `BonusTokenShareTooLow` under 40 % $ASSET in the new position
  and `PriceNotSettled` when only the trailing mean would cut over 1 %, at the current tick (the pool's
  tick before the trades of the current second, not `slot0`; some $ASSET at `slot0` too when the pool
  has moved in that second; since 2026-12-30) and the
  30-minute mean of the LP vault's Uniswap pool; `previewLpRebalance(tokenId, old, new)` shows it
  beforehand; a vault whose pool cannot serve the 30 minutes is refused by `setVault`),
  `fund(amount)` (anyone), `claim()` (the caller's unlocked v3 + LP amounts, all or nothing,
  `InsufficientFunds(requested, available)`), `recoverSurplus(to, amount)`, `setMigrator` /
  `setPool` / `setVault` (owner; `setVault` refused while `totalLpReserved() > 0`). No funding check
  at the transition and NO cap on what may be reserved (owner's decision of 2026-11-12; the cap of
  2026-11-09 is removed, its storage field `maxTotalReserved` stays retired for the layout and the
  event `MaxTotalReservedSet` stays declared for old logs). `totalLpReserved()` is the LP part of
  `totalReserved()`. `reconcileLp(tokenId)` (anyone; the backend calls it for every
  `BonusListenerFailed`) forfeits an active LP reservation whose position the vault no longer holds
  for its user
- **`StakingMigrator.sol`** — after the staker's own sw2 `unstake()`, one call: `compound` (route 1,
  USDC swapped to $ASSET under its own TwapGuard, everything staked in v3, `compoundBps` 1000),
  `moveToLp` (route 2, one position on spot ± 6,932 ticks staked in the LP vault, the rest in v3,
  `lpBps` 1000 on both parts, the USDC leg valued at the 1,800 s mean tick), `claimRestake` (route 3,
  principal only, `restakeBps` 500). An EIP-712 `TransitionVoucher(address user,uint8 route,uint256
  eligiblePrincipal,uint256 eligibleReward,uint256 nonce,uint256 deadline)` (domain
  `StakingMigrator` / `1`, no weight since 2026-11-10) gates each call; ONE transition per wallet (`migrated(user)`, later calls `AlreadyMigrated`). The
  compound bonus counts the bought $ASSET at most at its TWAP value, `minAssetOut` must be above zero;
  `moveToLp` asserts custody after the stake (`CustodyAssertFailed`). Routes 1 and 2:
  `pauseCompound` (vault guardian or operator) / `unpauseCompound` (vault operator), born paused;
  route 3 never pauses. `setRates` owner; `setSigner`, `setTwapParams` the vault's operator
- **The vault side**: `LPStakingVault.setBonusListener(address)` (owner, C-13 rule:
  `ListenerHasReservations` while the listener's `totalLpReserved()` is above zero), `bonusListener` appended to the namespace,
  `unstake` and `rebalance` notify it FAIL OPEN after the escrow's call, each with
  `bonusListenerGas()` behind `bonusListenerGasFloor()`, `BonusListenerFailed(tokenId)` on a
  revert (alert on it)
- **Hook gas is owner-set (Glamsterdam, audit notes item 20)**: `setBonusHookGas(escrowGas,
  listenerGas)` (timelock, 100,000..3,000,000 each), defaults 400,000 / 1,000,000 from `initialize`
  or `initializeV2()` in a live upgrade; re-measure with `scripts/measure-hook-gas.js` after every
  fork. Foundry cannot reproduce Glamsterdam pricing

- **The transition (spec 01 §9, 2026-11-20)**: `TransitionReceiver.sol` (a fourth UUPS proxy)
  gives every holder one CREATE2 receiving address per route (`receivingAddressOf`, the fixed
  `HOLDER_INIT_CODE_HASH` literal of `TransitionHolder.sol`); only `deliver` (the deliverer or the
  holder) and `release` (the holder or the LP vault's operator, never paused) move what arrives
  there. `deliver` hands the tokens to the migrator's `compoundFor` / `moveToLpFor` /
  `claimRestakeFor`, open only to the receiver, each under its own EIP-712 `DeliveryVoucher` (nonce
  = `deliveryOf(holder).nextNonce`, cumulative limits <= the eligible amounts), the bonus by the
  voucher's `burnTime`, route 1 under the swap floor `swapLimitBps` (operator, 1..1,000, start 300).
  The three entries' bodies are in `StakingMigratorDeliveries.sol`, reached by `delegatecall`
  (the migrator would not fit EIP-170 otherwise); shared code in `StakingMigratorBase.sol`. Since
  2026-12-10 `_useDelivery` passes the voucher's checked `burnTime` to `pool.recordBurnTime`, so a
  delivery is weighted from the burn; the migrator itself is unchanged (runtime 24,256 bytes).
  THE TOP-UP (accepted 2026-12-10): inside a move with option 1 or option 2 a staker may add more
  USDC and $ASSET; the backend raises the delivery voucher's signed limits (`assetLimit`,
  `usdcLimit`, within `eligiblePrincipal` / `eligibleReward`), no new voucher field. Option 1 needed
  no change. Option 2 (`moveToLpFor`): the FIRST delivery is unchanged (USDC exactly `usdcLimit` =
  the reward, the one position); a LATER delivery may now carry USDC: the compound pause, the TWAP
  guard and the swap floor of `compoundFor`, the bought and delivered $ASSET staked, `lpBps` on
  `assetAmount + min(bought, usdcInAsset(usdc))` before the cutoff. `TransitionReceiver` offers USDC
  to option 2 also after its position; option 3 never. `UsdcNotAccepted` stays declared in
  `StakingMigratorBase` (unchanged by rule), no longer raised. For the backend: a later option-2
  delivery WITH USDC is paused, price-guarded and floored as a whole like option 1 (never sign USDC
  room beyond verified USDC), and one delivery has ONE burn time for everything it carries (sign the
  latest send time; split funds from before and after the cutoff into separate vouchers).
  Deploy or upgrade the pool, the bonus vault and the migrator (its module) TOGETHER: a new vault
  on an old pool reverts every route reservation, a new module on an old pool every delivery.

Deploy: `scripts/deploy-staking-v3.js` (see scripts/README.md "Staking v3"); the sw2 rehearsal pool:
`scripts/deploy-weighted-test.js`. Audit scope note: item 19 of `docs/lp-staking-audit-notes.md`.

## Project Structure

```
contracts/           — Solidity source files
  StakingPool.sol           — Original time-weighted staking contract
  WeightedStakingPool.sol   — Staking with EIP-712 attested weight multipliers
  MockERC20.sol             — Test-only 18-decimal ERC20 mock
  MockERC20Decimals.sol     — Test-only ERC20 mock with configurable decimals (6-dec USDC-like)
  lp-staking/          — The LP staking stack; imports stay relative inside this folder
    LPStakingVault.sol        — Custody and atomic re-ranging for Uniswap V3 LP positions, and
                                the bonus-escrow notifications (off at launch); UUPS
    LPZapper.sol              — USDC in, staked position out; UUPS, operator tier
    TokenOverture.sol         — The Overture token ($OVTR): one minter (the distributor), no cap; UUPS
    RewardsDistributor.sol    — EIP-712 `RewardClaim` cumulative claims for any number of
                                pre-funded reward tokens; UUPS
    LPEpochRegistry.sol       — The on-chain emission schedule, operator-run; UUPS
    BonusEscrow.sol           — ApeBond bonuses keyed by tokenId: reserve, forfeit, scale, pay;
                                UUPS (lane 2; stack #6 and the mainnet launch deploy)
    ApeBondPositionAdapter.sol — The SoulZap gate; computes the bonus at its own valuation window;
                                Ownable2Step, replaceable (lane 2; stack #6 and the
                                mainnet launch deploy)
    deploy/LPProxy.sol        — OZ ERC1967Proxy, nothing added; the repo's own artifact
    deploy/LPTimelock.sol     — OZ TimelockController plus the term-limited canceller role (offer,
                                acceptance, term-bound cancel, blocked grantRole, term-guarded
                                _revokeRole, audit notes Q1). Owner of the five proxies
    interfaces/               — Vendored Uniswap V3 interfaces (position manager, router, pool),
                                IRewardsDistributor, ILPEpochRegistry, IBonusEscrowHooks,
                                IMintableRewardToken (the mint shape of every reward token we deploy)
    libraries/TwapGuard.sol   — Shared spot-vs-TWAP check and the SwapParams struct
    libraries/TickMath.sol, LiquidityAmounts.sol — Uniswap math, vendored and trimmed (GPL headers)
    libraries/PositionValue.sol — The one position valuation the adapter and the escrow share
    mocks/                    — Test-only Uniswap doubles, permit token, reentrancy attackers,
                                the five V2 mocks (upgrade tests), three bonus-escrow mocks
                                (MockBonusEscrow, MockLightBonusEscrow, MockForfeitingBonusEscrow),
                                BonusEscrowV2Mock, LPStakingVaultV3Mock, the SoulZap caller double,
                                MockUniswapV3Factory, MockMathPositionManager (real liquidity math,
                                for the B.3 vector), LPStakingVaultLane1Mock (lane 1's mainnet
                                vault verbatim, for the in-place activation suite)
                                and the two swap harnesses LPStakingVaultSwapHarness.sol /
                                LPZapperSwapHarness.sol, which expose their parent's internal
                                `_executeSwap` so the ZeroAmount arm can be reached
  staking-v3/          — The staking v3 campaign (see "Staking v3" above); UUPS, timelock-owned
    WeightedStakingPoolV3.sol — v2 as UUPS + the migrator's stakeFor + the early-exit notification
    V3BonusVault.sol          — reserve now, fund later; v3 and LP (tokenId) reservations
    StakingMigrator.sol       — the three transition routes behind a TransitionVoucher, and the
                                three delivery entries (forwarded to StakingMigratorDeliveries.sol)
    StakingMigratorBase.sol   — the migrator's storage, events, errors and shared helpers
    StakingMigratorDeliveries.sol — the bodies of compoundFor / moveToLpFor / claimRestakeFor
    TransitionReceiver.sol    — the receiving addresses, deliver and release (spec 01 §9.3)
    TransitionHolder.sol      — the readable source of the receiver's HOLDER_CREATION_CODE literal
    interfaces/IStakingV3.sol — the cross-contract calls
    interfaces/ITransition.sol — the delivery types and the receiver-to-migrator calls
    testnet/BurnStandIn.sol   — TEST STAND-IN of the bridge owner's burn contract (Sepolia only):
                                his four entries, `Migrated` with the burn id, his reverts, an
                                EIP-712 access signature MigrationAccess(address account,uint256 deadline)
    testnet/PayoutStandIn.sol — TEST STAND-IN of his payout contract (Fuji only): `pay`, `Paid`
    mocks/MockRealToken.sol   — the test $ASSET's features (REAL / ASSET, permit REAL/1, burnFrom)
test/                — Hardhat test files (Mocha + Chai). 1063 tests, 0 pending (2026-11-09, staking v3)
  StakingPool.test.js         — 88 tests
  WeightedStakingPool.test.js — 40 tests
  lp-staking/
    LPStakingVault.test.js      — 115 tests, incl. the upgrade, timelock and escrow-hook paths
    RewardsDistributor.test.js  — 91 tests, per token, incl. the upgrade and timelock paths
    LPEpochRegistry.test.js     — 50 tests
    TokenOverture.test.js       — 41 tests, through the proxy
    LPZapper.test.js            — 63 tests, through the proxy, incl. the operator tier
    DeployImplementation.test.js — 16 tests, the six implementation kinds
    BonusEscrow.test.js, ApeBondPositionAdapter.test.js — the ApeBond pair against the mocks
    DeployApeBond.test.js, ApeBondOperatorScripts.test.js, LPTimelockBatch.test.js
                                — the ApeBond scripts and the batch builders, as child processes
    integration/ApeBondUpgradeInPlace.test.js — activating ApeBond on a lane-1 vault in place
    fork/LPStakingFork.test.js  — 21 mainnet-fork tests; skip themselves without MAINNET_RPC_URL
    helpers/                    — fork harness: fork-node, chain, rpc, uniswap, signing
                                  (`signRewardClaim`), scripts, ledger, constants, profiles
    helpers/profiles.js         — the network profile (sepolia default, mainnet phase 2)
    integration/LPStakingLocalFork.test.js
                                — 102 tests on a spawned `hardhat node --fork`, mainnet-pinned;
                                  deploys via the repo's own scripts and ends with the planned
                                  timelock switch. Same skip rule as fork/
    integration/StakingV3SepoliaFork.test.js
                                — 11 tests, the staking v3 transition on an in-process Sepolia fork,
                                  starting from a vault proxy on the 746b22c implementation
    integration/LPStakingSepoliaFork.test.js
                                — 101 tests, the same scenario driven through the profile
test-live/           — REAL transactions. Never in CI, never in `npx hardhat test`
  sepolia/SepoliaLive.test.js — gated smoke run against live Sepolia; see "Test tiers"
test/forge/          — Foundry tier. 1010 tests in 42 suites (2026-11-09 fix round, ci profile)
  utils/                      — plain .sol scaffolding; forge ignores it as non-test
    BaseForge.sol               — constants, the active profile, the skip-vs-fail rule
    ForkHarness.sol             — the stack against real Uniswap on a pinned fork
    LocalHarness.sol            — the stack against the repo's own mocks, deterministic
    ApeBondHarness.sol          — LocalHarness plus the ApeBond pair, and a second vault on real
                                  liquidity math at $0.25 for the B.3 vector
    Profiles.sol                — the same network facts as helpers/profiles.js
    RawTickPool.sol             — a pool whose `observe` returns raw, caller-chosen cumulatives
    attackers/                  — hostile tokens, malicious NPM, reentrant router, receivers,
                                  a vault that misreports its custody
  fork/ unit/ fuzz/ invariant/  — *.t.sol; the taxonomy is the directory
foundry.toml         — solc/evm/optimizer mirror hardhat.config.js; profiles, fmt, lint
remappings.txt       — @openzeppelin -> node_modules, forge-std -> lib/forge-std
lib/forge-std        — git submodule; CI must check out with `submodules: recursive`
.solcover.js         — solidity-coverage skipFiles: mocks, interfaces, the two legacy pools
docs/                — Design and review notes
  lp-staking-audit-notes.md — Deliberate properties of the LP stack an auditor will flag,
                              plus the five SEC-0x findings, the behaviours tests now pin, and
                              the ApeBond route's two contracts (items 17 and 18)
scripts/             — Deployment and interaction scripts (see scripts/README.md)
  lib/pools.js              — Shared: address resolution, pool-kind detection,
                              mainnet CONFIRM guard, explicit-nonce workaround for the
                              mainnet signer (the nonce workaround for Hardhat's local-accounts
                              signer, which never retries a pending-nonce lookup)
  lib/uniswap.js            — Per-chain Uniswap V3 addresses (factory, positionManager,
                              swapRouter02) for chain 1 and 11155111; imported by
                              deploy-lp-staking.js and create-sepolia-pool.js so they cannot
                              drift apart
  lib/proxies.js            — deployContract / deployProxyPair: the one code path every proxy is
                              born through (validate, implementation, LPProxy, forceImport)
  lib/campaign-fee.js       — The one read of a campaign's fee on an adapter; null = an adapter from
                              before the fee (used by lib/apebond.js, deploy-apebond.js, lp-timelock.js)
  lib/oracle.js             — The 30-minute oracle check (1,801 slots, 1,800 s of history) that
                              deploy-staking-v3.js, deploy-apebond.js (activate, replace-adapter) and
                              deploy-implementation.js (BonusEscrow) make before they send
  deploy-lp-staking.js      — Deploys the whole LP stack: the timelock first, then the five
                              proxies, each born owned by it with its final roles and links
  lp-fund-rewards.js        — Operator funds the distributor: mints $OVTR into it, sends $ASSET
  lp-epoch.js               — Operator drives LPEpochRegistry: show / schedule / set-amount /
                              update-bounds / cancel, from whole-token quantities
  add-reward-token.js       — Prepares a new reward token and prints its addRewardToken
                              timelock operation
  lp-timelock.js            — Operator front end for the timelock: schedule / execute / cancel /
                              status / pending, plus the operation and batch builders
  lp-switch-timelock.js     — Planned switch to a new timelock of the five proxies and, when
                              recorded, the escrow, the adapter and every reward token (C-15)
  lib/apebond.js            — The ApeBond pair's deploy, wiring, link batch and link checks,
                              shared by the two scripts below
  deploy-apebond.js         — The ApeBond route on a LIVE stack: activate (upgrading a lane-1
                              vault first) | replace-adapter | upgrade-vault | verify
  fund-escrow.js            — Sends $ASSET into the escrow; TARGET=0 covers what is owed
  apebond-rehearsal.js      — Test-stack rehearsal: caller, deposit, loop, withdrawal, claim
  deploy-implementation.js  — One new implementation for a live proxy (nine kinds: the six LP and
                              ApeBond proxies and the three staking v3 proxies)
  deploy-staking-v3.js      — The staking v3 proxies beside a live LP stack: deploy, direct wiring,
                              nominations, and the timelock batch file (listener, stake operator)
  deploy-weighted-test.js   — A short-window v2 pool (sw2 rehearsal) on Sepolia; refuses mainnet
  validate-upgrade-safety.js — UUPS implementation safety (network-free) and, against a
                              committed manifest, the storage-layout check; the migrator and the
                              receiver also against every layout the manifests recorded. CI runs it
  deploy-bridge-standins.js — The TEST-ONLY burn / payout stand-ins; refuses chains 1 and 43114
  transition-access-file.js — The burn stand-in's access signature file for a list of wallets
  export-transition-artifacts.js — test/vectors/transition.json and the four transition ABIs
  create-sepolia-pool.js    — Creates the integration ASSET-USDC pool; refuses to run on mainnet
  run-forge.mjs             — forge wrapper: loads .env, resolves the fork endpoint, runs forge
  check-coverage.mjs        — Blocking coverage gate; check-coverage.test.mjs tests it
abi/                 — Checked-in ABIs for both pools, the five LP contracts, the ApeBond pair and the
                       transition (TransitionReceiver, StakingMigrator, BurnStandIn, PayoutStandIn)
deployments.json     — Deployed addresses keyed by chain id
.env.example         — Every variable hardhat.config.js and the scripts read
.github/workflows/ci.yml — Two jobs: hardhat (compile, upgrade-safety, unit + three fork
                           suites) and forge
```

Every script is network- and pool-agnostic: the address comes from
`deployments.json` or `POOL=0x…`, the kind is detected on-chain by probing
`BASE_WEIGHT()`, and token decimals are read from the token. State-changing
scripts refuse to run on chain 1 without `CONFIRM=yes`.

## Commands

```bash
npx hardhat compile                 # Compile contracts (Hardhat)
npm run validate:upgrades           # UUPS implementation safety + layout vs the manifest
npx hardhat test                    # Everything Hardhat owns: unit + three fork suites
npm run test:integration            # Just the mainnet-pinned local-fork integration suite
npm run test:integration:sepolia    # Just the profile-driven fork integration suite
npm run test:sepolia:live           # Gated live-Sepolia smoke; REAL transactions, never CI

# The ApeBond activation on a live (lane-1, mainnet-shaped) stack, on a plain spawned node.
npx hardhat test test/lp-staking/integration/ApeBondUpgradeInPlace.test.js

npm run test:forge                  # Foundry: fork + unit + fuzz + invariant
npm run test:forge:ci               # Same, ci profile (fuzz 1024, invariants 512 sequences)
npm run coverage:forge              # forge coverage: lcov + a summary table
npm run coverage:forge:check        # Same, then the blocking per-file floors gate
node --test scripts/check-coverage.test.mjs   # The gate's own tests (no forge, no network)

npx hardhat coverage                # solidity-coverage over everything under test/
npm run test:coverage:unit          # solidity-coverage over the five LP unit suites only
```

## Test tiers

Nine tiers, two toolchains. Hardhat owns the scenario and the deployment scripts; Foundry owns
the adversarial and branch-coverage work, because `forge coverage` reports real per-branch
numbers and `vm.createSelectFork` reaches live Uniswap without spawning a node.

| tier | where | run by | needs |
|---|---|---|---|
| Hardhat unit (mocks) | `test/lp-staking/*.test.js` | `npx hardhat test` | nothing |
| Hardhat script suite on a spawned local node | `test/lp-staking/DeployApeBond.test.js`, `test/lp-staking/ApeBondOperatorScripts.test.js`, `test/lp-staking/integration/ApeBondUpgradeInPlace.test.js` | `npx hardhat test` | nothing (a plain `hardhat node`, no fork) |
| Hardhat in-process mainnet fork | `test/lp-staking/fork/LPStakingFork.test.js` | `npx hardhat test` | mainnet archive RPC |
| Hardhat local-fork integration, mainnet-pinned | `test/lp-staking/integration/LPStakingLocalFork.test.js` | `npm run test:integration` | mainnet archive RPC |
| Hardhat fork integration, profile-driven | `test/lp-staking/integration/LPStakingSepoliaFork.test.js` | `npm run test:integration:sepolia` | archive RPC for the profile's chain |
| Hardhat staking v3 fork, in-process (Sepolia) | `test/lp-staking/integration/StakingV3SepoliaFork.test.js` | `npx hardhat test <file>` | archive RPC for Sepolia |
| Live Sepolia smoke — gated, **never CI** | `test-live/sepolia/SepoliaLive.test.js` | `npm run test:sepolia:live` | `SEPOLIA_LIVE=1` + `PRIVATE_KEY` + endpoint |
| Foundry fork (real state) | `test/forge/fork/` | `npm run test:forge` | archive RPC for the profile's chain |
| Foundry unit (deterministic) | `test/forge/unit/` | `npm run test:forge` | nothing |
| Foundry fuzz (properties) | `test/forge/fuzz/` | `npm run test:forge` | nothing |
| Foundry invariant (campaigns) | `test/forge/invariant/` | `npm run test:forge` | nothing |

`npx hardhat test` runs the first six (`paths.tests` is `./test`). It does **not** and must
never run `test-live/`.

The **ApeBond route has no tier of its own.** Its unit coverage sits in the Hardhat unit tier
(`ApeBondPositionAdapter.test.js`, `BonusEscrow.test.js`) and the Foundry tiers
(`ApeBondAdapterBranches.t.sol`, `ApeBondCampaignFee.t.sol`, `ApeBondPurchaseShare.t.sol`,
`BonusEscrowBranches.t.sol`, `BonusEscrowHooks.t.sol` through the
real vault, `PositionValue.t.sol`, `fork/PositionValueFork.t.sol`, `fork/ApeBondAdapterFork.t.sol` on the live
C-Chain stack, `invariant/BonusEscrowInvariants.t.sol`, `invariant/ApeBondPurchaseInvariants.t.sol`); its deploy and link scripts are `DeployApeBond.test.js`;
the operator scripts that follow (`fund-escrow.js`, `apebond-rehearsal.js`) are
`ApeBondOperatorScripts.test.js`; the in-place activation of a lane-1 (mainnet-shaped) vault is
`integration/ApeBondUpgradeInPlace.test.js`; and the end-to-end scenario on real Uniswap is the
ApeBond section of the two fork-integration suites, which deploy a SECOND stack with
`LP_APEBOND_ENABLED=1`, link it with `deploy-apebond.js`, and assert that the first, un-flagged
stack has no ApeBond route at all.

**Staking v3** has no tier of its own either: the Foundry unit suites
`{WeightedStakingPoolV3,V3BonusVault,StakingMigrator,VaultBonusListener}.t.sol`, `fuzz/StakingV3Fuzz.t.sol`,
`invariant/V3BonusVaultInvariants.t.sol`, `invariant/WeightedStakingPoolV3Invariants.t.sol` (the
reward invariants of 2026-12-10), the transition's `{TransitionReceiver,MigratorDelivery}.t.sol`,
`fuzz/TransitionFuzz.t.sol`, `invariant/TransitionInvariants.t.sol` and Hardhat's `test/staking-v3/`,
and the in-process Sepolia-fork suite
`integration/StakingV3SepoliaFork.test.js` (a fresh tREAL/tUSDC pool on the real Sepolia Uniswap
deployment, a one-hour sw2 test pool, `deploy-staking-v3.js` run in-process against a scratch
registry, the timelock batch, the three routes, the rebalance scaling, the early exit and the
claims). It skips only when no Sepolia endpoint is reachable AND none is configured.

**Test maps** — generated from the test files at the branch head on 2026-08-25; private
artifacts, shared by the repository owner on request.

- Contracts test map (every tier, new tests and audit-finding tests marked): https://claude.ai/code/artifact/d04fc2cb-8da8-42c8-b91b-86ffcec1576b
- Indexer test map (companion, evm-indexer): https://claude.ai/code/artifact/319b99b2-ccd0-48d9-93bc-fbef9c263c92
- Expansion report (what landed, verification, audit findings SEC-01..05, open decisions): https://claude.ai/code/artifact/0ac9c23a-25bd-4fb3-8152-5673f6cac322

### Both token orders (`LP_TOKEN_ORDER`, 2026-11-20)

On Ethereum $ASSET is token0 of the Uniswap V3 pool, on Avalanche C-Chain USDC is. Every LP and
staking v3 suite runs in both orders: `LP_TOKEN_ORDER=asset-first` (default) or `usdc-first`
(`npm run test:usdc-first`, `npm run test:forge:usdc-first`); CI runs both jobs once per value.
Hardhat fixtures deploy their pair through `test/lp-staking/helpers/tokenOrder.js`; Forge reads
`BaseForge._usdcFirst()`, and the ApeBond math-rung tick constants stay written for $ASSET as
token0 and pass through `_tk` / `_band` / `_pair`. Under `usdc-first` the fork suites that bind
the profile's real tREAL swap in a fresh 18-decimal stand-in sorted above tUSDC (Forge fork tier,
`StakingV3SepoliaFork`). `LPStakingFork` (the real mainnet ASSET/USDC pool) and
`LPStakingSepoliaFork` (the real tREAL/tUSDC profile) bind deployed tokens whose order is a fact
of the chain and run unchanged in both jobs; `LPStakingLocalFork` (mock tokens) runs the same
scenario in the chosen order.

### The network profile

`test/lp-staking/helpers/profiles.js` (Hardhat) and `test/forge/utils/Profiles.sol` (Foundry)
each hold one object per world the fork suites can run in. `LP_TEST_PROFILE` selects it, the
default is `sepolia`, and an unknown value **throws** — there is no silent fallback. Phase 1 is
Sepolia; phase 2 is `LP_TEST_PROFILE=mainnet` re-running the same test bodies against real
ASSET/USDC. The profile is wired for it, not yet proven on it.

Facts the sepolia profile is pinned to, verified live on 2026-08-25 and re-asserted on every
run by `fork-node.probeFork`:

- pinned block **11562000**
- tREAL `0x8e65d19BE4bA1CC61005B4c70f21cd179512e33f` — 18 dec, "Test REAL", **token0**
- tUSDC `0x9E0F2263c0Cb67Ee08B8c8A42be8770870b05215` — 6 dec, "TestUSDC", token1
- funder `0xBb7403aAF82342A0d987A8603aAf881136B5D125` — holds ~95% of both supplies
- factory `0x0227628f3F023bb0B980b67D528571c95c6DaC1c`, NPM
  `0x1238536071E1c677A632429e3655c799b22cDA52`, SwapRouter02
  `0x3bFA4769FB09eefC5a80d6E87c3B9C650f7Ae48E`
- **no tREAL/tUSDC pool exists on live Sepolia** at any fee tier — the fork creates one with
  `scripts/create-sepolia-pool.js`
- **neither token has `DOMAIN_SEPARATOR()`**, so neither can sign an EIP-2612 permit. The
  permit steps therefore prove the zapper's `allowance >= permit.value -> skip permit` branch;
  the true EIP-2612 branch stays covered by the unit suites and graduates with the profile.

### Skip vs fail, per profile

`fork-node.decideOnForkFailure(failures, env, profile)` takes the profile, and
`test/forge/utils/BaseForge.sol` implements the same rule for Foundry. Substance unchanged:
establishing the fork is the ONLY phase that may skip, and it fails instead once the profile's
RPC variable or `INFURA_API_KEY` is set. Message prefix is the profile's `logLabel` —
`[local-fork]` for mainnet, `[sepolia-fork]` for Sepolia.

Manual spot checks, worth running whenever the rule is touched:

```bash
SEPOLIA_RPC_URL=http://127.0.0.1:9 npm run test:integration:sepolia   # must FAIL, not skip
MAINNET_RPC_URL=http://127.0.0.1:9 npm run test:integration           # must FAIL, not skip
SEPOLIA_RPC_URL=http://127.0.0.1:9 npm run test:forge                 # must FAIL, not skip
```

### Live Sepolia smoke — runbook

This is the spec's Sepolia test stack #5 rehearsal. It sends REAL transactions and, on a first
run, records the deployment in the **tracked** `deployments.json` under chain `11155111`.

Gates (all three, or the suite skips and names what is missing): `SEPOLIA_LIVE=1`,
`PRIVATE_KEY`, and `SEPOLIA_RPC_URL` or `INFURA_API_KEY`. Two further one-time gates, off by
default: `SEPOLIA_LIVE_CREATE_POOL=1` creates the pool (**permanent** — the address is fixed
forever; needs an explicit go the first time), `SEPOLIA_LIVE_DEPLOY=1` deploys the stack — the
`LPTimelock` and the five proxies — and writes it into the tracked registry. There is no
handover to wait for: every proxy comes out of that run already owned by the timelock. Optional
`LP_SIGNER_KEY` redeems a real 1-wei `$OVTR` voucher; without it the suite proves a foreign
voucher is refused by static call. The suite targets the stack it deploys; the abandoned stack
#5 entries in `deployments.json` run the pre-v1 contracts and are not a valid target.
Both arms are real assertions and the test title says which one ran.

**Known precondition, not a bug (item 7 in the audit notes):** a freshly created pool stores one
observation, so `pool.observe([twapWindow, 0])` reverts `OLD` and every TWAP-guarded path
reverts with it. The live suite detects this and asserts that `zapIn` reverts rather than
pretending the zap succeeded. Seed liquidity and trade the pool for at least `LP_TWAP_WINDOW`
seconds before expecting the zap leg to pass.

### Coverage

Two independent signals, both real:

```bash
npm run coverage:forge:check   # forge coverage -> lcov -> per-file line + branch floors
npm run test:coverage:unit     # solidity-coverage over the five Hardhat LP unit suites
```

`scripts/check-coverage.mjs` is the blocking one. It recomputes totals from the raw `DA:` /
`BRDA:` records (never from the optional `LF` / `BRF` summary lines), scopes to the five LP
contracts plus `libraries/TwapGuard.sol`, and pins both the floors and their DENOMINATORS —
so a moved measurement basis fails loudly instead of being graded against a bar that no longer
describes it. `--ir-minimum` is not optional: coverage disables the optimizer and the
un-optimized build hits "Stack too deep" in `WeightedStakingPool.sol` without it. The npm
script passes `LP_COVERAGE_BASIS=forge-1.7-ir-minimum` and the checker refuses to grade a run
without it. The `forge-1.7` half names the toolchain, which is why CI pins
`foundry-rs/foundry-toolchain` to `v1.7.1` instead of `stable` — a newer forge attributes
`--ir-minimum` coverage differently. Bump the pin and the basis together, never one alone.

Re-measured 2026-10-07 — branch coverage is 100% on all six files, so every branch floor is
also the ceiling:

| file | lines | branches |
|---|---|---|
| `LPStakingVault.sol` | 97.91% (187/191) | 100.00% (34/34) |
| `LPZapper.sol` | 96.08% (98/102) | 100.00% (20/20) |
| `RewardsDistributor.sol` | 97.83% (135/138) | 100.00% (22/22) |
| `LPEpochRegistry.sol` | 96.46% (109/113) | 100.00% (21/21) |
| `TokenOverture.sol` | 84.62% (22/26) | 100.00% (2/2) |
| `libraries/TwapGuard.sol` | 97.67% (42/43) | 100.00% (7/7) |

The twenty uncovered lines are the six ERC-7201 accessor bodies, the five implementations'
`_disableInitializers();`, the empty OZ initializers (`__Ownable2Step_init();` ×5,
`__ERC20Burnable_init();`), the two `_checkTwapDeviation();` call sites and one `break;` in
`LPEpochRegistry.setEpochAmount`. All are demonstrably executed — this is `--ir-minimum` losing
the mapping, not a gap. They are named with their line numbers in the checker and in the audit
notes instead of being chased with contrived tests.

### Foundry beside Hardhat

Two settings keep the toolchains apart, both in `foundry.toml`: forge writes to `out/` and
`cache_forge/` (both gitignored) so it never touches Hardhat's `cache/`, and `forge fmt` is
scoped to `test/forge/` only — `contracts/` stays formatted the way the Hardhat side formats
it. Mocha loads only `.js`, so the `.t.sol` files are invisible to `npx hardhat test`, and
`npx hardhat compile` only ever reads `contracts/`. `[lint] exclude_lints = ["block-timestamp"]`
is set because every deadline, TWAP window and epoch activation compares against
`block.timestamp` on purpose.

Layout, following the reference repo's convention: `*.t.sol` has test functions and forge runs
it; a plain `.sol` under `test/forge/utils/` is scaffolding and forge ignores it. Invariant
`runs` and `depth` live in `foundry.toml` — `[profile.default]` pins 64 x 25 and
`[profile.ci]` overrides with 512 x 50 — because forge's own default for a profile with no
`[invariant]` section is 256 runs x depth 500, i.e. 128,000 handler calls per invariant, which
turns a bare `npm run test:forge` into a minutes-long wait.

`scripts/run-forge.mjs` wraps `forge`: it loads `.env` (forge does not), resolves the fork
endpoint as `<NETWORK>_RPC_URL -> INFURA_API_KEY -> the first public candidate that serves
ARCHIVE STATE at the pinned block`, exports it plus `LP_FORK_RPC_REQUIRED`, and runs forge.
Bare `forge test` works too — the fork tier then skips with a reason.

The public probe makes three distinct historical reads at the pinned block — a balance, a
contract's code, and an `eth_call` of `totalSupply()` — as three separate requests, and
requires all three. A header read proves only that the node kept the header; a single state
read proves only that ONE request reached a backend that has the state.
`ethereum-sepolia-rpc.publicnode.com` is a load-balanced pool whose backends disagree about
Sepolia archive availability, and both outcomes appeared the same day: run 32845136586
rejected it and ran green on tenderly, run 32845141961 accepted it on a single balance read
and then failed in `setUp()` on the first read of a different account
(`-32000: historical state ... is not available`). `sepolia.gateway.tenderly.co` is therefore
tried FIRST and publicnode sits behind it, in both `run-forge.mjs` and
`test/lp-staking/helpers/profiles.js`. Each rejected candidate is logged as `host: reason` so
a CI log says why a fallback was passed over. Host only — the Infura project id is never
printed.

## Local-fork integration suite

`test/lp-staking/integration/LPStakingLocalFork.test.js` starts its own
`hardhat node --fork <mainnet> --fork-block-number 25750000` on a free port and drives it
over HTTP. On that node it deploys two `MockERC20Permit` tokens (tASSET 18 dec, tUSDC
6 dec), creates a **fresh** Uniswap V3 pool for them through the real factory and position
manager, and then deploys the whole stack by running `scripts/create-sepolia-pool.js` and
`scripts/deploy-lp-staking.js` as child processes — unmodified, through
`hardhat run --network localhost`; the operator then funds the distributor with
`scripts/lp-fund-rewards.js` and schedules epoch 1 with `scripts/lp-epoch.js`. Forty-eight
scenario steps follow, one transaction per block — among them epochs scheduled, cancelled and
frozen on the registry, `$OVTR` and `$ASSET` claims per token, the `$ASSET` claims opened
through the timelock, and a third reward token added through the timelock that reverts
`InsufficientFunds` until it is funded — and the next sections assert that everything they
emitted is stored on that chain and retrievable from it: by address, by indexed topic, by block
hash, in chunked ranges, and from receipts. A snapshot revert proves an orphaned block really
disappears. Section 7 runs `scripts/lp-switch-timelock.js` end to end and moves all five
proxies to a new timelock; E7 in section 8 runs it on the stack with the ApeBond route and moves
the escrow, the adapter and a reward token with the five (audit C-15).

What it covers that `fork/LPStakingFork.test.js` cannot: the deployment scripts (they need
a JSON-RPC endpoint, not an in-process provider) and log retrieval across a real chain of
blocks (the in-process suite restores a snapshot before every test, so it never builds one).

- **Skip vs fail** is the same one-sided rule as the in-process fork suite, and it lives in
  one pure function, `helpers/fork-node.js:decideOnForkFailure`, which the suite unit-tests.
  Establishing the fork is the only phase that may skip; with `MAINNET_RPC_URL` or
  `INFURA_API_KEY` set it throws instead. Nothing after the fork is up can become a skip.
- **`deployments.json` is never written.** The scripts record into `DEPLOYMENTS_FILE`, a
  file in a per-run scratch directory. The tracked registry's sha256 is captured when the
  test file loads and asserted again at the end of the run.
- **No orphan nodes.** The spawned node is killed from `after`, from `process.on("exit")`
  and from the SIGINT/SIGTERM handlers.
- **Fees are pinned, never estimated** — `baseFee x100`, floor 10 gwei, priority 1 gwei —
  on every wallet, and passed to the script children as `LOCALHOST_GAS_PRICE`.

Env vars, all set by the harness for its children and all optional otherwise:

| Variable | Read by | Effect |
|---|---|---|
| `LOCALHOST_RPC_URL` | `hardhat.config.js` | Points `networks.localhost` at the port the harness picked. Default `http://127.0.0.1:8545` |
| `LOCALHOST_GAS_PRICE` | `hardhat.config.js` | Fixed gas price in wei for `--network localhost`. Unset means Hardhat estimates, which a pinned fork can make undershoot |
| `DEPLOYMENTS_FILE` | `scripts/lib/pools.js` | Redirects the deployment registry. Unset means the tracked `deployments.json` |

There is deliberately no `networks.hardhat` entry in `hardhat.config.js`: the in-process
fork suite resets with a bare `hardhat_reset`, and a config entry would change what that
resets to.

## ApeBond activation on a live stack

`test/lp-staking/integration/ApeBondUpgradeInPlace.test.js` rehearses the day ApeBond reaches a
stack that is ALREADY live — a vault deployed before the route existed (lane 1's vault): the
escrow hooks present, `bonusEscrow = 0`, and no stake-operator allowlist. Mainnet does not take
this path: the route is part of its launch deploy since the decision of 14 Oct 2026, and stack #6
carries it since 6 Oct. It runs on a plain spawned
`hardhat node` (no fork, no RPC), so it is part of `npx hardhat test`. It deploys the core stack
with `LP_VAULT_CONTRACT=LPStakingVaultLane1Mock` (lane 1's vault verbatim, a test-only copy),
stakes a position, and runs `scripts/deploy-apebond.js` unmodified as a child process: a new
`LPStakingVault` implementation (hardhat-upgrades validates the lane-1 → current layout,
`stakeOperators` appended after `bonusEscrow`), the escrow and the adapter, the adapter's campaign
and callers, and ONE timelock batch — `upgradeToAndCall`, `setBonusEscrow`, `setStakeOperator`,
`setAdapter` — waited out in chain time and executed, then the mandatory link checks and the
state-preservation checks.

The purchases that follow pin the B.3 decisions: a buyer who unstakes the moment the purchase
lands **forfeits the bonus** (`BonusForfeited`; a claim after the cliff reverts `Forfeited`) —
the inverse of what the signature-era suite asserted — while a buyer who stays past the cliff is
paid once `fund-escrow.js` covers the reservation (`InsufficientFunds` before).

## Tech Stack

- Solidity 0.8.38: the LP stack pins `pragma solidity 0.8.38` (audit I-02; the vendored `TickMath`
  and Uniswap interfaces keep their ranges), compiled with 0.8.38 (optimizer 200 runs, cancun)
- Hardhat 2.x — unit suites, the fork suites, the 45-step scenario, the deploy scripts
- Foundry 1.7 — fork, unit, fuzz and invariant tiers, plus the blocking coverage gate
- OpenZeppelin Contracts v5 (Ownable, IERC20, SafeERC20, ReentrancyGuard, EIP712, ECDSA)
- Ethers.js v6 (via hardhat-toolbox)

## Key Design Decisions

### Shared by both pools

- **Weight** = `amount × seconds_in_active_period` — proportional to both stake size and duration within [activationEpoch, endEpoch]
- **On-chain reward distribution** — USDC rewards are paid out during `unstake()`, calculated as `totalRewards × userWeight / totalEffectiveWeight`
- **Forfeiture mechanism** — early withdrawers lose their weight, automatically increasing remaining stakers' reward shares
- **`_effectiveTime()`** clamps to `[activationEpoch, endEpoch]` — no weight accumulation outside the active period
- **Withdrawal penalty** — linearly decays from `MAX_PENALTY_BPS` (5000 = 50%) to a floor of `MIN_PENALTY_BPS` (500 = 5%) over the active period (`activationEpoch` → `endEpoch`); early exit is never free, and the floor holds until `endEpoch` rather than tapering to zero. Penalized tokens go to `PENALTY_RECEIVER`. No penalty before activation, after `endEpoch`, or once ownership is renounced — `getCurrentPenaltyPct` mirrors all three cases. `MAX_PENALTY_BPS`, `MIN_PENALTY_BPS` and `BPS_DENOMINATOR` are public constants and are also emitted in `PoolInitialized`, so the indexer can compute the penalty from logs alone or read them back over `eth_call`
- **Reward funding** — `addRewards(amount)` transfers USDC from the caller via `safeTransferFrom` and increases the reward counter
- **`unstake()` requires funding** — reverts with `Rewards not funded` while `totalRewards == 0`; `emergencyUnstake()` is the unfunded escape hatch
- **`recoverExcessRewards()`** — owner can recover overfunded or unclaimed USDC after pool ends
- **Two separate tokens** — `stakingToken` (ASSET) and `rewardToken` (USDC) must be different addresses
- **Renouncing ownership** disables new stakes (`Staking disabled`) and zeroes the penalty — a wind-down switch, existing stakers can still exit

### WeightedStakingPool only

- **One multiplier per user**, in `BASE_WEIGHT` units: `BASE_WEIGHT = 1000` (x1.0) to `MAX_WEIGHT = 2000` (x2.0). Applies to the user's whole stake, not per-deposit
- **Weights are attested, never self-chosen** — every weight-setting call carries an EIP-712 signature from `signer` over `(user, amount, weight, nonce, deadline)`, with a distinct typehash per action (`Stake` / `Withdraw` / `UpdateWeight`) so signatures cannot be cross-replayed
- **Nonces** — one counter per user (`nonces(user)`), shared across all three actions, consumed on every successful verification. Signatures are single-use and must be issued in order. `NonceUsed` is emitted so the backend can follow nonces from logs
- **Checkpoint before re-weighting** — `_updateGlobal()` + `_updateUser()` run before `_applyWeight()`, so accrual up to that point is locked in at the old multiplier. Boosts are never retroactive
- **Unsigned withdraw is permissionless** — the deliberate exception so users can always exit if the backend is down. It ignores the `weight`/`deadline` args and resets the multiplier to `BASE_WEIGHT`, since the boost was attested for the pre-withdraw amount. A full withdraw clears the multiplier to `0`
- **`totalWeightedStaked`** tracks `Σ(amount × multiplier)` and drives global accrual, mirroring the role `totalStaked` plays in `StakingPool`
- **Weight scale** — accrued weights are 1000x the `StakingPool` equivalents because multipliers are stored in `BASE_WEIGHT` units; the factor cancels in the reward ratio
- **Full state checkpoints in events** — `StakeUpdated` and `GlobalUpdated` carry absolute post-call state (not deltas) with a clamped timestamp, so an indexer can rebuild pool state from logs alone

### LP staking — the ApeBond route (2026-09-08, refactored 2026-10-05 per the B.3 decisions)

- **The escrow is upgradeable and the adapter is not** — team decision, vikinatora, 2026-09-08.
  The split is by what a contract HOLDS. `BonusEscrow` holds the ledger of who is owed what, so it
  is a UUPS proxy behind the same `TimelockController`. `ApeBondPositionAdapter` holds only
  configuration (campaigns and callers; no id book since the refactor), so it is REPLACED with one
  timelock batch — `vault.setStakeOperator(new, true)`, `vault.setStakeOperator(old, false)`,
  `escrow.setAdapter(new)`. The vault's `stakeFor` allowlist exists so that never takes the
  zapper's slot
- **The contract computes the bonus** (B.3 P1): value of the position at the mean tick of the
  adapter's `valuationWindow` (1800 s, audit L-02; spot must still sit inside the vault's TWAP bounds) ×
  `bonusBps`, nothing below `minBonusAmount`. No signature, no purchase id, no backend number; the
  backend's `bonus-quote` is an estimate of this formula
- **No limit of any kind** (override O2, 2026-10-05): reserve now, fund later. No per-purchase,
  per-campaign, daily or total cap; `reserve` checks no balance; `claim` reverts
  `InsufficientFunds` until the company funds the escrow; the backend alerts when owed > balance
- **The bonus is lost by an exit before the cliff and follows a rebalance, scaled** (D1–D3): the
  vault notifies the escrow on every `unstake` (fail open) and `rebalance` (fail closed). A buyer
  who unstakes the position before the cliff is NOT paid
- **The campaign numbers are samples** until ApeBond and the business close open items O3 and O5:
  `test/lp-staking/helpers/constants.js` carries a 1,000 bps rate, a 1-ASSET minimum, a 300-second
  cliff (test stacks; production TBD) and a ±1200-tick range. Nothing on-chain hard-codes any of
  them — each is a campaign field the timelock sets
