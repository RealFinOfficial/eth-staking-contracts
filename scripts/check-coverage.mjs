#!/usr/bin/env node
/**
 * Blocking coverage gate for the seven LP-staking contracts (the five LP proxies, the ApeBond
 * escrow and adapter), the `LPTimelock` that owns them, and the four libraries they share.
 *
 * Reads the lcov file `forge coverage --report lcov` writes and enforces three things:
 *
 *   (a) the MEASUREMENT BASIS is the pinned one. Floors mean nothing if the run that
 *       produced them can be quietly reconfigured — dropping `--ir-minimum` alone moves
 *       every line number in the report — so the npm script passes the basis in through
 *       `LP_COVERAGE_BASIS` and this checker refuses to grade a run it does not recognise.
 *   (b) the DENOMINATORS still match. A file whose measurable line or branch count has moved
 *       is a different file, or was measured a different way; either way its old floor no
 *       longer describes it, and the gate says so rather than grading the new number against
 *       the old bar.
 *   (c) the per-file line and branch FLOORS are met, expressed as a minimum number of
 *       covered entities rather than a percentage so no rounding can creep in.
 *
 * Scope is `contracts/lp-staking/{the seven contracts}` + `deploy/LPTimelock.sol` +
 * `libraries/{TwapGuard, TickMath,
 * LiquidityAmounts, PositionValue}.sol`. The mocks,
 * the interfaces and the two legacy staking pools are deliberately out of scope: they are
 * test scaffolding and frozen pre-LP code, and including them would dilute the number in both
 * directions.
 *
 * Usage:
 *   npm run coverage:forge:check                     # measure, then grade (the CI form)
 *   node scripts/check-coverage.mjs [lcov.info]      # grade an lcov already on disk
 *   node scripts/check-coverage.mjs --config-check   # basis only, no lcov needed
 *
 * Exit 0 = pass. Exit 1 = at least one violation; ALL of them are listed, not just the first.
 */

import fs from "node:fs";
import path from "node:path";
import {pathToFileURL} from "node:url";

// ── Pinned measurement basis ────────────────────────────────────────────────────────────────
//
// `forge coverage` cannot run under the optimizer, and without `--ir-minimum` the un-optimized
// build fails outright with "Stack too deep" in `WeightedStakingPool.sol`. `--ir-minimum` is
// therefore not a tuning knob but the only way this repo measures at all — and it is also what
// costs the ten uncovered lines named below. Changing this string is a deliberate
// re-ratification of the floors, not a configuration tweak.
//
// The `forge-1.7` half names the TOOLCHAIN, and it is a real dependency: a newer forge
// attributes `--ir-minimum` coverage differently (it moved the former reward token's line
// denominator from 42 to 43). `.github/workflows/ci.yml` therefore pins the toolchain to `v1.7.1` rather than
// `stable`. Bump the pin and this string together, never one alone.
export const PINNED_BASIS = "forge-1.7-ir-minimum";

// ── Pinned floors, re-measured 2026-12-31, second time (the adapter as its own fee receiver) ──
//    ApeBondPositionAdapter lines 225 -> 226 (226 hit), branches 51 -> 52 (52): the `InvalidFeeReceiver`
//    check in `setCampaignFee`. No other file moved.
// ── Pinned floors, re-measured 2026-12-31 (the final adapter: the fee passes through, the 40 % rule) ──
//    ApeBondPositionAdapter lines 189 -> 225 (225 hit), branches 43 -> 51 (51): `setCampaignFee`, the floor
//    at three prices and the forward (`_forwardFee`, `_valueInFeeToken`), the share rule (`_requireShare`,
//    `_requireShareAt`) and the constructor's check of its window. No other file moved.
// ── Pinned floors, re-measured 2026-12-30 (the rule reads the price before the current second's trades) ──
//    OracleHistory lines 19 -> 31 (31 hit), branches 4 -> 5 (5): `meanAndOpeningTick`, one `observe` for the
//    mean and the last second, with its own floor-rounding branch ({meanTick} is left untouched).
//    BonusEscrow lines 129 -> 134 (131 hit), branches 26 -> 28 (28); V3BonusVault lines 270 -> 274
//    (271 hit), branches 47 -> 49 (49): `_scaled` reads both ticks in one statement where it had two, and
//    asks `slot0` one thing (the audit of the same day: some $ASSET at the price now when the pool has
//    moved in the second; `_requireHeldNow` in the escrow, inline in the bonus vault), two branches each.
//    Every new line and branch is hit; the three unhit lines of each contract are the same `--ir-minimum`
//    artefacts as before, further down in BonusEscrow because of the longer contract note.
// ── Pinned floors, re-measured 2026-12-29 (the bonus on a rebalance: the 40 % share and the refusal) ──
//    BonusEscrow lines 120 -> 129 (126 hit), branches 26 unchanged in number: the pool and its window
//    in the constructor, `previewRebalance`, `_scaled` at two ticks and `_movedAt`.
//    PositionValue lines 4 -> 15 (15 hit), branches 0 -> 2 (2): `partsAt` and `moveAt`.
//    V3BonusVault lines 257 -> 270 (267 hit), branches 45 -> 47 (47): the same `_scaled` and `_movedAt`,
//    `previewLpRebalance`, the pool check in `_setVault`. Every new line and branch is hit; the three
//    unhit lines of each contract are the same `--ir-minimum` artefacts as before (the namespace
//    accessor, `_disableInitializers`, `__Ownable2Step_init`).
// ── Pinned floors, re-measured 2026-12-10, third time (`payoutStarted`, security re-check) ──
//    WeightedStakingPoolV3 lines 367 -> 370 (350 hit), branches 102 (35) unchanged: the flag written
//    by every payout and its view; all 3 new lines are hit.
// ── Pinned floors, re-measured 2026-12-10, second time (`setRewardTarget`, code review) ──
//    WeightedStakingPoolV3 lines 360 -> 367 (347 hit), branches 99 -> 102 (35 hit): the new owner
//    function and its three refusals (frozen after a payment, zero, below the funded total); all 7
//    new lines and 3 new branch items are hit; the 20 unhit lines are the same artefacts as below.
// ── Pinned floors, re-measured 2026-12-10 (Road to Mainnet Staking: the reward pool by weight,
//    the penalty, the burn day, the reward target, the LP-safe early exit, the top-up) ──
//    WeightedStakingPoolV3 lines 132 -> 360 (340 hit), branches 45 -> 99 (32 hit): the reward,
//    weight and penalty machinery is back (without the signed multiplier), plus `creditBonus`,
//    `recordBurnTime` / `_backdate` (transient storage), the reward target with `claimReward` and
//    the target check in `addRewards`. Every new function and arm is exercised by
//    test/forge/unit/WeightedStakingPoolV3.t.sol and the new invariant suite; the 20 unhit lines are
//    `--ir-minimum` artefacts of the same classes as before: the namespace accessor body,
//    `_disableInitializers`, `__Ownable2Step_init`, the first `require` of `initialize`, the
//    `_updateGlobal()` and `_emitGlobal()` call sites of the seven entry points, the `tstore` /
//    `tload` assembly lines and `return block.timestamp` in `_effectiveTime` (each body provably runs:
//    the weight tests would fail otherwise). The line RATIO falls (97.7 % -> 94.4 %) only through
//    these call-site artefacts, not through untested code; the 67 unhit branch items are the
//    `require(cond, "reason")` checks, each asserted by a `vm.expectRevert`.
//    V3BonusVault lines 260 -> 257 (254 hit), branches 46 -> 45 (45): `onEarlyExit` lost its loop
//    over the LP reservations and gained a `creditBonus` call in `reserve`; the three unhit lines are
//    the same artefacts. StakingMigratorDeliveries lines 117 -> 128 (125 hit), branches 40 -> 42 (41):
//    the `recordBurnTime` call and the later route-2 delivery with USDC (`_stakeLaterLp`), every new
//    line hit; the unhit branch item is the `if (first)` false arm at line 120, whose body (the
//    later delivery) runs in every `test_TopUp_*` test.
// ── Pinned floors, re-measured 2026-11-23 (the operator that is itself the holder) ──
//    TransitionReceiver lines 112 (108 hit) unchanged, branches 31 -> 32 (28): the new operator check
//    inside the closed-switch arm of `release` is hit; the outer `else` arm of that `if` (line 257) is
//    now reported 0 by `--ir-minimum` although its body runs, so the hit count stays 28.
// ── Pinned floors, re-measured 2026-11-23 (the holder release switch) ──
//    TransitionReceiver lines 103 -> 112 (108 hit), branches 28 -> 31 (28): `setHolderRelease`, the
//    `holderReleaseOpen` view and the `HolderReleaseClosed` arm of `release`; every new line and arm
//    is hit, the 4 unhit lines and 3 unhit branch items are the same as before.
// ── Pinned floors, re-measured 2026-11-23 (the review fixes of the transition) ──
//    StakingMigratorDeliveries lines 116 -> 117 (111 hit), branches 39 -> 40 (38): the first route-2
//    delivery's `UsdcBelowVoucher` check, both arms hit. TransitionReceiver lines 98 -> 103 (99 hit),
//    branches 21 -> 28 (25): `release` pays each token through `releaseLeg` inside `try` and reads
//    the operator only for a caller other than the holder; every new line and arm is hit, the unhit
//    items are the same `--ir-minimum` artefacts and the `HolderPlacementFailed` arm as before.
// ── Pinned floors, re-measured 2026-11-20 (the transition, spec 01 §9) ──
//    StakingMigrator lines 242 -> 179 (172 hit), branches 41 -> 27 (27): its storage, events,
//    errors, previews and shared helpers moved to StakingMigratorBase.sol, and its three delivery
//    entries are forwarders into StakingMigratorDeliveries.sol (the split that keeps the migrator
//    under EIP-170). Three files enter the gate: StakingMigratorBase.sol 98/102 lines, 16/16
//    branches; StakingMigratorDeliveries.sol 111/116 lines, 38/39 branches; TransitionReceiver.sol
//    94/98 lines, 18/21 branches. The unhit lines are the `--ir-minimum` artefacts (the namespace
//    accessor bodies, `_disableInitializers`, the forwarder's assembly return); the unhit branch
//    items are the `> 0` guards whose false arm the real migrator never takes (it always pulls what
//    it is handed) and the `HolderPlacementFailed` arm, unreachable while CREATE2 lands where
//    predicted. LiquidityAmounts lines 15 -> 29 (29), branches 7 -> 11 (11): the two
//    liquidity-of-an-amount functions and the two rounding-up amount functions, every arm hit by
//    test/forge/unit/LiquidityAmountsRounding.t.sol. TransitionHolder.sol stays OUT of the gate: what
//    runs is the receiver's byte literal of it, which coverage cannot attribute to the source.
// ── Pinned floors, re-measured 2026-11-17 (the 30-day bonus rule, audit notes item 19) ──
//    WeightedStakingPoolV3 lines 133 -> 132 (129 hit), branches 46 -> 45 (9 hit): the day scale of
//    `_stakeBonus` (its "last 24 hours" condition and the `daysLeft` cap) is replaced by one
//    comparison with the new `bonusCutoff()` view and its zero-safe subtraction; the three unhit
//    lines are the same `--ir-minimum` artefacts, the 36 unhit branch items the same
//    `require(cond, "reason")` checks. StakingMigrator lines 237 -> 242 (236 hit), branches
//    37 -> 41 (41): `_bonusOpen()` and its four call-site conditions (compound, both parts of
//    `_finishLp`, claimRestake), every one hit on both sides by the `test_BonusRule_*` tests.
// ── Pinned floors, re-measured 2026-11-10, fourth time (review closure of the minimal v3 pool) ──
//    WeightedStakingPoolV3 lines 110 -> 117 (114 hit), branches 40 -> 41 (5 hit): the
//    `BonusVaultLocked` guard in `setBonusVault` and the staking-token surplus check in
//    `recoverERC20`, both hit; the three unhit lines are the same `--ir-minimum` artefacts.
// ── Pinned floors, re-measured 2026-11-13 (no cap: the budget of 2026-11-09 removed) ──
//    V3BonusVault lines 275 -> 260 (257 hit), branches 47 -> 46 (46): `_checkBudget`, its branch,
//    `setMaxTotalReserved`, `maxTotalReserved()` and the private setter are gone. The three unhit
//    lines are the `--ir-minimum` artefacts (the namespace accessor body, `_disableInitializers`,
//    `__Ownable2Step_init`).
// ── Pinned floors, re-measured 2026-11-12, second time (the new-stake bonus) ──
//    WeightedStakingPoolV3 lines 117 -> 133 (130 hit), branches 41 -> 46 (10 hit): `previewStakeBonus`,
//    `_stakeBonus` and the bonus call in `stake`; the five new branches (vault linked, bonus above
//    zero, no vault in the preview, after the end, the `daysLeft` cap) are all hit, the 36 unhit
//    items are the same `require(cond, "reason")` checks as before. V3BonusVault lines 269 -> 275
//    (272 hit), branches 46 -> 47 (47): `reserveStake` and the shared `_reserveV3`. The three unhit
//    lines of each file are the `--ir-minimum` artefacts (the namespace accessor body,
//    `_disableInitializers`, `__Ownable2Step_init`).
// ── Pinned floors, re-measured 2026-11-12 (early exit forfeits both parts; claimV3 / claimLp) ──
//    V3BonusVault lines 248 -> 269 (266 hit), branches 44 -> 46 (46): the LP loop in `onEarlyExit`,
//    `claimV3`, `claimLp` with its `NotLpReservationUser` check, and the shared `_takeV3` /
//    `_takeLp` / `_pay` helpers. Every new line and branch is hit; the three unhit lines are the
//    same `--ir-minimum` artefacts (the namespace accessor body, `_disableInitializers`,
//    `__Ownable2Step_init`).
// ── Pinned floors, re-measured 2026-11-10, third time (the minimal v3 pool, audit notes item 19) ──
//    WeightedStakingPoolV3 lines 298 -> 110 (107 hit), branches 85 -> 40 (2 hit): the weight
//    accrual, `updateWeight`, the USDC reward path and their views are gone. The three unhit lines
//    are the usual `--ir-minimum` artefacts (the namespace accessor body, `_disableInitializers`,
//    `__Ownable2Step_init`); the 38 unhit branch items are the `require(cond, "reason")` checks,
//    each asserted by a passing `vm.expectRevert` in `test/forge/unit/WeightedStakingPoolV3.t.sol`.
//    StakingMigrator lines 238 -> 237 (231 hit), branches 37 (37): the weight argument of the
//    remainder stake in `_finishLp` is gone.
// ── Pinned floors, re-measured 2026-11-10 (no principal penalty in v3, audit notes item 19) ──
//    WeightedStakingPoolV3 lines 322 -> 298 (280 hit), branches 92 -> 85 (24 hit): `_calculatePenalty`,
//    `getCurrentPenaltyPct`, `getCurrentPenalty` and the penalty transfer in `withdraw` are gone.
//    No line or branch was added; the uncovered ones are the same `--ir-minimum` artefacts as below.
// ── Pinned floors, re-measured 2026-11-10, second time (review closure, audit notes item 19) ──
//    LPStakingVault lines 255 -> 262 (258 hit), branches 45 -> 48 (48): `listenerMissedAt` (the
//    write-once branch in the listener's `catch`, the view) and the `ListenerVaultMismatch` guard
//    in `setBonusListener`. V3BonusVault lines 229 -> 248 (245 hit), branches 39 -> 44 (44): the
//    dead / missed-after rule in `_lpClaimable`, `_settleLp`, `onRebalance` and `reconcileLp`.
//    Every new line and branch is hit; the uncovered lines are the same `--ir-minimum` artefacts
//    (accessor body, `_disableInitializers`, `__Ownable2Step_init`, `_checkTwapDeviation`).
// ── Pinned floors, re-measured 2026-11-10 (stale LP record fix, audit notes items 19 and 20) ──
//    LPStakingVault lines 262 -> 255 (251 hit), branches 49 -> 45 (45): the listener's fail-open
//    `onRebalance` wrapper (its `try`, floor check and `catch`) is gone, the call is fail closed.
//    V3BonusVault lines 216 -> 229 (226 hit), branches 35 -> 39 (39): settlement (`_settleLp`,
//    `lpSettled`), the held-or-settled rule in `_lpClaimable`, `reconcileLp` after the unlock.
//    Every new branch is hit; the uncovered lines are the same `--ir-minimum` artefacts as below
//    (accessor body, `_disableInitializers`, `__Ownable2Step_init`, `_checkTwapDeviation`).
// ── Pinned floors, re-measured 2026-11-09, second time (the security-review fix round) ── only
//    the three staking v3 denominators moved, every new branch is hit and the uncovered lines are
//    the SAME artefacts as below: WeightedStakingPoolV3 lines 317 -> 322 (303 hit), branches 90 -> 92
//    (30 hit; `rewardsWaived` in `unstake` and `addRewards`); V3BonusVault lines 181 -> 216 (213),
//    branches 31 -> 35 (35; the budget, `reconcileLp`, the `setVault` guard, `totalLpReserved`);
//    StakingMigrator lines 225 -> 238 (232), branches 33 -> 37 (37; `AlreadyMigrated`,
//    `MinAssetOutZero`, the custody assert, the initializer's token cross-check). LPStakingVault is
//    unchanged (the listener guard reads `totalLpReserved()` instead of `totalReserved()`).
// ── Pinned floors, re-measured 2026-11-09 evening (Glamsterdam, audit notes item 20) ──
//    LPStakingVault lines 233 -> 262 (258 hit), branches 48 -> 49 (49): `setBonusHookGas` and its
//    bounds branch, `initializeV2`, the four gas views and the configurable floors. Every new line
//    and branch is covered; the four uncovered lines are the same `--ir-minimum` artefacts as below
//    (accessor body, `_disableInitializers`, `__Ownable2Step_init`, `_checkTwapDeviation`).
// ── Pinned floors, re-measured 2026-11-09 (staking v3) ── LPStakingVault lines 209 -> 233,
//    branches 37 -> 48 (`setBonusListener`, `bonusListener()`, the two fail-open listener
//    notifications with their gas floor); all new branches covered, the four uncovered lines are
//    the same `--ir-minimum` artefacts (accessor body, `_disableInitializers`, `__Ownable2Step_init`,
//    `_checkTwapDeviation`). Three new files enter the gate:
//      * V3BonusVault.sol 178/181 lines, 31/31 branches; StakingMigrator.sol 219/225 lines, 33/33
//        branches. The uncovered lines are the same artefact classes (accessor bodies,
//        `_disableInitializers`, `__Ownable2Step_init`, the two `_checkTwapDeviation()` call sites,
//        one constructor local).
//      * WeightedStakingPoolV3.sol 298/317 lines, 28/90 branches. It keeps v2's `require(cond,
//        "reason")` checks verbatim (the revert strings are what the backend and front end decode),
//        and under `--ir-minimum` those requires and the inlined `_calculatePenalty` / `_update*`
//        call sites lose their attribution: every one of the 62 unhit branch items is exercised by a
//        passing test in `test/forge/unit/WeightedStakingPoolV3.t.sol` (each revert string is
//        asserted with `vm.expectRevert`). The floors pin what this basis can measure, so a drop
//        still fails the gate.
// ── Pinned floors, re-measured 2026-11-03, third time (`LPTimelock._revokeRole` emits
//    `CancellerOfferWithdrawn` when it deletes a stored offer) ── LPTimelock lines 50 -> 51,
//    branches 14 -> 15 (the emit and its `expiresAt != 0` condition). The emit line and the
//    condition's true arm are covered by
//    `test_Renounce_AnOffereeWithoutTheRoleWithdrawsItsOfferWithAnEvent` and
//    `test_Revoke_AHolderWithAStoredRenewalOfferEmitsTheWithdrawalOnceThenRoleRevoked`. The false
//    arm is exercised by `test_RevokeAndRenounce_WithoutAStoredOfferEmitNoWithdrawal` but not
//    measured: the gate records one branch item per `if`, so no false-arm item exists. No other
//    file moved.
// ── Pinned floors, re-measured 2026-11-03, second time (`LPTimelock.cancel` emits
//    `OperationCancelled(id, canceller)`) ── LPTimelock lines 49 -> 50, branches 14 -> 14 (the emit
//    is one line and no branch). The emit line is covered by
//    `test_Cancel_ThePermanentCancellerIsNamedInOperationCancelled` and
//    `test_Cancel_ATermCancellerIsNamedInOperationCancelled`.
//    `test_Cancel_ARefusedCancelEmitsNothing` never reaches it: it is the placement guard, proving
//    the emit sits after `super.cancel` so a refused cancel emits nothing. No other file moved.
// ── Pinned floors, re-measured 2026-11-03 (the term-limited canceller role on `LPTimelock`) ──
//    the timelock enters the gate: `deploy/LPTimelock.sol` 49 lines and 14 branches, all covered
//    by `test/forge/unit/LPTimelockCanceller.t.sol`. Until this round it was OpenZeppelin's
//    `TimelockController` with nothing added and had no measurable line of its own. No other
//    file moved.
// ── Pinned floors, re-measured 2026-11-02 (the escrow's two-argument `recoverSurplus(to, amount)`,
//    both forms on the shared `_surplus` / `_recoverSurplus` body) ── escrow lines 111 -> 120,
//    branches 23 -> 26; all nine new lines and all three new branches are covered. The escrow's
//    three uncovered `--ir-minimum` artefacts are unchanged in count and moved by four lines
//    (205, 269, 285 -> 209, 273, 289).
// ── Pinned floors, re-measured 2026-10-28 (code review: the mean tick and the window bounds move
//    into OracleHistory) ── adapter lines 197 -> 189, branches 44 -> 43; TwapGuard lines
//    44 -> 35, branches 7 -> 6; OracleHistory lines 9 -> 19, branches 3 -> 4. The floor-rounding
//    branch and the observe lines now live once, in `OracleHistory.meanTick`, covered.
// ── Pinned floors, re-measured 2026-10-28 (Doublo's audit L-01..L-04 and I-02, solc 0.8.38) ──
//    adapter lines 169 -> 197, branches 41 -> 44 (the pause split, Ownable2Step, the valuation
//    window and its mean tick); vault lines 203 -> 209 and distributor 138 -> 141 (the pause
//    split, no new branch); TwapGuard lines 43 -> 44 (the OracleHistory call); the new
//    libraries/OracleHistory.sol 9 lines and 3 branches, all covered. The uncovered line COUNTS
//    are unchanged (the same `--ir-minimum` artefacts below, at moved line numbers).
// ── Pinned floors, re-measured 2026-10-14 (the band follows the price: adapter lines 134 -> 169, branches 38 -> 41) ──
// ── Pinned floors, re-measured 2026-10-14 (audit C-29: adapter lines 132 -> 134, branches 37 -> 38) ──
// ── Pinned floors, re-measured 2026-10-14 (audit C-14: adapter lines 128 -> 132, branches 35 -> 37) ──
// ── Pinned floors, re-measured 2026-10-14 (audit C-13: vault lines 199 -> 203, branches 35 -> 37) ──
// ── Pinned floors, re-measured 2026-10-14 (audit C-12: adapter lines 126 -> 128, branches 34 -> 35) ──
// ── Pinned floors, re-measured 2026-10-07 (`RewardsDistributor.mintRewardToken`) ──────────────
// ── Pinned floors, re-measured 2026-10-05 (lane 2: the B.3 ApeBond refactor on lane 1) ──────
//
// | file                        | lines             | branches        |
// |-----------------------------|-------------------|-----------------|
// | ApeBondPositionAdapter.sol  | 100.00% (226/226) | 100.00% (52/52) |
// | BonusEscrow.sol             |  97.76% (131/134) | 100.00% (28/28) |
// | LPStakingVault.sol          |  98.09% (205/209) | 100.00% (37/37) |
// | LPZapper.sol                |  96.08% (98/102)  | 100.00% (20/20) |
// | RewardsDistributor.sol      |  97.87% (138/141) | 100.00% (22/22) |
// | LPEpochRegistry.sol         |  96.46% (109/113) | 100.00% (21/21) |
// | TokenOverture.sol           |  84.62% (22/26)   | 100.00% (2/2)   |
// | libraries/TwapGuard.sol     |  97.14% (34/35)   | 100.00% (6/6)   |
// | libraries/OracleHistory.sol | 100.00% (31/31)   | 100.00% (5/5)   |
// | libraries/TickMath.sol      | 100.00% (25/25)   | 100.00% (21/21) |
// | libraries/LiquidityAmounts.sol | 100.00% (15/15) | 100.00% (7/7)  |
// | libraries/PositionValue.sol | 100.00% (15/15)   | 100.00% (2/2)   |
// | deploy/LPTimelock.sol       | 100.00% (51/51)   | 100.00% (15/15) |
//
// Branch coverage is 100% on all thirteen files, so every branch floor is the ceiling: one newly
// uncovered branch fails the gate. Measured on 855 Foundry tests in 36 suites (the 2026-11-03 run
// that pinned the LPTimelock floors).
//
// The 2026-10-07 round moved one denominator: RewardsDistributor (lines 122 -> 138, branches
// 18 -> 22) gained the operator-only `mintRewardToken(token, to, amount)` — the $ASSET guard by
// address, the registration check, the zero-recipient and zero-amount checks, the call into the
// token's `mint` and the `RewardTokenMinted` event — plus the appended `asset` field: its write in
// `initialize`, the owner-only `initializeV2` migration, the shared `_setAsset` (zero check,
// store, `AssetSet`) and the `asset()` view. All sixteen new lines and all four new branches are
// covered. TokenOverture
// only inherits `IMintableRewardToken` and keeps 26 lines and 2 branches; the import and the
// NatSpec lines added above its code moved its four uncovered line NUMBERS below, not its counts.
//
// Branch coverage is 100% on every file, so every branch floor is the ceiling; the adapter's and
// the three new libraries' LINE floors are their ceilings too. Measured on 720 Foundry tests in
// 34 suites.
//
// The lane-2 round (B.3 ApeBond refactor, 2026-10-05):
//
//   * ApeBondPositionAdapter (lines 97 -> 126, branches 25 -> 34) is a rewrite: the signature,
//     the purchase struct and the spent-id books are gone; `depositFor(tokenId, campaignId,
//     beneficiary)` values the position at the vault's TWAP and computes the bonus; campaigns
//     carry range, cliff, rate and minimum, validated in `setCampaign`.
//   * BonusEscrow (lines 66 -> 111, branches 12 -> 23) is a rewrite: tokenId keys, the vault
//     immutable and its pool-token check, the two vault hooks with the active-reservation rule,
//     the rebalance scaling, `InsufficientFunds` at claim and no balance check at reserve.
//   * LPStakingVault (lines 191 -> 199, branches 34 -> 35): the stake-operator allowlist beside
//     the zapper (`setStakeOperator`, `isStakeOperator`, the widened `stakeFor` check).
//   * TickMath, LiquidityAmounts and PositionValue are new (the vendored Uniswap math and the
//     one valuation the adapter and the escrow share).
//
// The 2026-10-05 round moved every denominator except TwapGuard's:
//
//   * RewardsDistributor (lines 103 -> 122, branches 15 -> 18) is a rewrite: v1 pays any number
//     of pre-funded reward tokens against one `RewardClaim` voucher (`claim(token, …)`, the
//     seven-gate check order ending in `InsufficientFunds`), with `addRewardToken`,
//     `setRewardTokenEnabled`, `setClaimsEnabled`, `recoverExcess(token, amount)` and the
//     token-list views; the immutables and the two-leg functions are gone.
//   * TokenOverture.sol replaces the former reward token (47 lines, 7 branches): a UUPS token
//     with a minter and no cap, 26 lines and 2 branches.
//   * LPEpochRegistry.sol is new: 113 lines, 21 branches.
//   * The vault (lines 171 -> 191, branches 28 -> 34): the bonus-escrow link (`setBonusEscrow`
//     with its code check, the `bonusEscrow()` view, the init announcement), the fail-open
//     `onUnstake` notification with its gas floor, the fail-closed `onRebalance` notification
//     and the old-position snapshot.
//   * The zapper (lines 79 -> 102, branches 17 -> 20) became a UUPS proxy: `initialize`, the
//     namespaced storage accessor, the `operator` tier (`onlyOperator`, `setOperator`,
//     `operator()`), `_authorizeUpgrade`.
//
// The twenty-three uncovered LINES are all an `--ir-minimum` line attribution artefact rather
// than a gap (line numbers as of lane 2: the vault's moved with the allowlist). Each is a call site, an assembly body, an empty OZ initializer or a jump whose effect is
// asserted by a test that passes in the same run; the inlined site simply loses its mapping:
//
//   * the ERC-7201 accessor bodies `$.slot := …` — `LPStakingVault.sol:220`, `BonusEscrow.sol:276`,
//     `LPZapper.sol:147`, `RewardsDistributor.sol:168`, `LPEpochRegistry.sol:93`,
//     `TokenOverture.sol:90`, `libraries/TwapGuard.sol:126`; every getter reaches them and each
//     file's `test_Storage_*` test reads the pinned slot directly.
//   * `_disableInitializers();` in each implementation constructor — `LPStakingVault.sol:425`,
//     `BonusEscrow.sol:348`,
//     `LPZapper.sol:257`, `RewardsDistributor.sol:215`, `LPEpochRegistry.sol:112`,
//     `TokenOverture.sol:98`; each `test_Constructor_DisablesTheImplementationsInitializers`
//     proves it ran.
//   * the empty OpenZeppelin initializers — `__Ownable2Step_init();` at
//     `LPStakingVault.sol:456`, `BonusEscrow.sol:364`, `LPZapper.sol:276`, `RewardsDistributor.sol:243`,
//     `LPEpochRegistry.sol:120`, `TokenOverture.sol:117`, and `__ERC20Burnable_init();` at
//     `TokenOverture.sol:114` — kept because the upgrades plugin validates the parent-initializer
//     chain.
//   * `_checkTwapDeviation();` — `LPStakingVault.sol:1099`, `LPZapper.sol:545`.
//   * `break;` in the token scan of `setEpochAmount` — `LPEpochRegistry.sol:186`; executed by
//     `test_SetEpochAmount_ChangesALiveNotStartedEpochAndAnnouncesIt` and
//     `test_SetEpochAmount_AppendsANewTokenExactlyOnce`, both arms of its `if` are covered.
//
// They are named here, and in `docs/lp-staking-audit-notes.md`, instead of being chased with
// contrived tests that could not move them.
export const PER_FILE_FLOORS = {
  "contracts/lp-staking/ApeBondPositionAdapter.sol": {
    lines: {found: 226, minHit: 226},
    branches: {found: 52, minHit: 52},
  },
  "contracts/lp-staking/BonusEscrow.sol": {
    lines: {found: 134, minHit: 131},
    branches: {found: 28, minHit: 28},
  },
  "contracts/lp-staking/LPStakingVault.sol": {
    lines: {found: 262, minHit: 258},
    branches: {found: 48, minHit: 48},
  },
  "contracts/lp-staking/LPZapper.sol": {
    lines: {found: 102, minHit: 98},
    branches: {found: 20, minHit: 20},
  },
  "contracts/lp-staking/RewardsDistributor.sol": {
    lines: {found: 141, minHit: 138},
    branches: {found: 22, minHit: 22},
  },
  "contracts/lp-staking/LPEpochRegistry.sol": {
    lines: {found: 113, minHit: 109},
    branches: {found: 21, minHit: 21},
  },
  "contracts/lp-staking/TokenOverture.sol": {
    lines: {found: 26, minHit: 22},
    branches: {found: 2, minHit: 2},
  },
  "contracts/lp-staking/libraries/TwapGuard.sol": {
    lines: {found: 35, minHit: 34},
    branches: {found: 6, minHit: 6},
  },
  "contracts/lp-staking/libraries/OracleHistory.sol": {
    lines: {found: 31, minHit: 31},
    branches: {found: 5, minHit: 5},
  },
  "contracts/lp-staking/libraries/TickMath.sol": {
    lines: {found: 25, minHit: 25},
    branches: {found: 21, minHit: 21},
  },
  "contracts/lp-staking/libraries/LiquidityAmounts.sol": {
    lines: {found: 29, minHit: 29},
    branches: {found: 11, minHit: 11},
  },
  "contracts/lp-staking/libraries/PositionValue.sol": {
    lines: {found: 15, minHit: 15},
    branches: {found: 2, minHit: 2},
  },
  "contracts/lp-staking/deploy/LPTimelock.sol": {
    lines: {found: 51, minHit: 51},
    branches: {found: 15, minHit: 15},
  },
  "contracts/staking-v3/WeightedStakingPoolV3.sol": {
    lines: {found: 370, minHit: 350},
    branches: {found: 102, minHit: 35},
  },
  "contracts/staking-v3/V3BonusVault.sol": {
    lines: {found: 274, minHit: 271},
    branches: {found: 49, minHit: 49},
  },
  "contracts/staking-v3/StakingMigrator.sol": {
    lines: {found: 179, minHit: 172},
    branches: {found: 27, minHit: 27},
  },
  "contracts/staking-v3/StakingMigratorBase.sol": {
    lines: {found: 102, minHit: 98},
    branches: {found: 16, minHit: 16},
  },
  "contracts/staking-v3/StakingMigratorDeliveries.sol": {
    lines: {found: 128, minHit: 125},
    branches: {found: 42, minHit: 41},
  },
  "contracts/staking-v3/TransitionReceiver.sol": {
    lines: {found: 112, minHit: 108},
    branches: {found: 32, minHit: 28},
  },
};

// ── lcov parsing ────────────────────────────────────────────────────────────────────────────

/** Repo-relative POSIX form, so a Windows-produced lcov compares equal to a Linux one. */
const normalizePath = (p) => p.trim().replace(/\\/g, "/").replace(/^\.\//, "");

/**
 * Parse lcov into per-file records.
 *
 * Totals are recomputed from the raw `DA:` / `BRDA:` entries and the `LF` / `LH` / `BRF` /
 * `BRH` summary lines are ignored: those lines are optional in the format, so a truncated or
 * hand-edited writer that omitted them would otherwise read as a perfect score.
 *
 * @returns {Map<string, {lines:{found:number,hit:number}, branches:{found:number,hit:number}}>}
 */
export function parseLcov(text) {
  const records = new Map();
  let current = null;

  for (const rawLine of text.split(/\r?\n/)) {
    const line = rawLine.trim();

    if (line.startsWith("SF:")) {
      const file = normalizePath(line.slice(3));
      // One file may legitimately carry several records (one per contract in the file);
      // merge them rather than letting the last one win.
      current = records.get(file);
      if (!current) {
        current = {lines: {found: 0, hit: 0}, branches: {found: 0, hit: 0}};
        records.set(file, current);
      }
      continue;
    }
    if (!current) continue;

    if (line.startsWith("DA:")) {
      // DA:<line>,<hits>
      const hits = Number(line.slice(3).split(",")[1]);
      current.lines.found += 1;
      if (Number.isFinite(hits) && hits > 0) current.lines.hit += 1;
    } else if (line.startsWith("BRDA:")) {
      // BRDA:<line>,<block>,<branch>,<taken>  — `taken` is "-" when the block was never entered
      const taken = line.slice(5).split(",")[3];
      current.branches.found += 1;
      if (taken !== undefined && taken !== "-" && Number(taken) > 0) current.branches.hit += 1;
    } else if (line === "end_of_record") {
      current = null;
    }
  }
  return records;
}

const pct = (hit, found) => (found === 0 ? 100 : (hit / found) * 100);
const fmt = (n) => n.toFixed(2);

// ── checks ──────────────────────────────────────────────────────────────────────────────────

/**
 * The basis this checker will grade. Anything else is refused outright, because the floors
 * below only describe a run taken the pinned way.
 * @returns {string[]} violation messages (empty = pass)
 */
export function checkBasis(env) {
  const actual = env.LP_COVERAGE_BASIS;
  if (actual === undefined || actual === "") {
    return [
      `basis: LP_COVERAGE_BASIS is not set. Run \`npm run coverage:forge:check\`, which sets it to ` +
        `"${PINNED_BASIS}" and measures the way the floors were measured.`,
    ];
  }
  if (actual !== PINNED_BASIS) {
    return [
      `basis: LP_COVERAGE_BASIS is "${actual}" but the floors were measured under "${PINNED_BASIS}" — ` +
        `the numbers are not comparable. Re-measure and re-ratify the floors, or restore the basis.`,
    ];
  }
  return [];
}

/**
 * Per-file denominators and floors.
 * @returns {string[]} violation messages (empty = pass)
 */
export function checkFloors(records) {
  const violations = [];

  for (const [file, floors] of Object.entries(PER_FILE_FLOORS)) {
    const record = records.get(file);

    // A MISSING record is a violation, never a skip: a renamed, moved or excluded file must
    // not be able to drop its own floor silently.
    if (!record) {
      violations.push(
        `missing: ${file} has no lcov record — it was renamed, moved or excluded from the run, ` +
          `so its floor cannot be enforced`
      );
      continue;
    }

    for (const kind of ["lines", "branches"]) {
      const pinned = floors[kind];
      const measured = record[kind];

      if (measured.found !== pinned.found) {
        violations.push(
          `${file}: ${kind} denominator moved — the run measured ${measured.found} where the pinned ` +
            `basis has ${pinned.found}. The floor no longer describes this file; re-measure and re-ratify.`
        );
        continue;
      }
      if (measured.hit < pinned.minHit) {
        violations.push(
          `${file}: ${kind} coverage ${fmt(pct(measured.hit, measured.found))}% ` +
            `(${measured.hit}/${measured.found}) is below the floor ` +
            `${fmt(pct(pinned.minHit, pinned.found))}% (${pinned.minHit}/${pinned.found})`
        );
      }
    }
  }

  return violations;
}

// ── CLI ─────────────────────────────────────────────────────────────────────────────────────

function main(argv, env) {
  const args = argv.slice(2);
  const configOnly = args.includes("--config-check");
  const positional = args.filter((a) => !a.startsWith("--"));

  const violations = checkBasis(env);

  if (!configOnly) {
    if (positional.length > 1) {
      console.error("usage: node scripts/check-coverage.mjs [lcov-file] | --config-check");
      return 1;
    }
    const lcovPath = path.resolve(positional[0] ?? "lcov.info");
    if (!fs.existsSync(lcovPath)) {
      console.error(
        `coverage gate FAILED: no lcov file at ${lcovPath}. ` +
          `Run \`npm run coverage:forge:check\`, which measures first.`
      );
      return 1;
    }
    violations.push(...checkFloors(parseLcov(fs.readFileSync(lcovPath, "utf8"))));
  }

  if (violations.length > 0) {
    console.error(`coverage gate FAILED — ${violations.length} violation(s):`);
    for (const v of violations) console.error(`  - ${v}`);
    return 1;
  }

  console.log(
    configOnly
      ? `coverage config OK: the pinned measurement basis "${PINNED_BASIS}" is intact`
      : `coverage gate PASSED: basis "${PINNED_BASIS}" intact; all ${Object.keys(PER_FILE_FLOORS).length} ` +
        `LP-staking files meet their line and branch floors`
  );
  return 0;
}

// Only run as a CLI when invoked directly; the tests import the pure functions.
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exit(main(process.argv, process.env));
}
