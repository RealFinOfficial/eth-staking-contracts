const fs = require("fs");
const os = require("os");
const path = require("path");

const hre = require("hardhat");
const pools = require("./lib/pools");
const lpTimelock = require("./lp-timelock");

// The reward pool of Road to Mainnet Staking (2026-12-10): the timelock batch that funds the v3
// pool's USDC reward with `addRewards(amount)`. The pool's owner is the `LPTimelock`, and
// `addRewards` pulls the reward token FROM ITS CALLER, so the timelock itself must hold the USDC
// and approve the pool. The batch is two calls, in this order:
//
//   1. <rewardToken>.approve(pool, amount)      the timelock's allowance for the pool
//   2. WeightedStakingPoolV3.addRewards(amount)   pulls the USDC from the timelock into the pool
//
// BEFORE the batch executes, the funder sends `amount` of the reward token to the timelock with
// a plain transfer (the batch reverts as a whole while the timelock holds less). This script NEVER
// sends a transaction and needs no CONFIRM: it reads the chain, refuses what would revert, warns
// when the timelock holds less than the amount, prints the calls and writes the batch file that
// `lp-timelock.js` reads (TIMELOCK_ACTION=schedule-batch / execute-batch).
//
// ──────────────────────── environment ────────────────────────
//
//   V3_REWARD_AMOUNT   required: the amount in whole tokens of the reward token (decimals read on
//                      chain), e.g. 75000 for 75,000 USDC; a decimal point is allowed (10.5)
//   V3_POOL            the WeightedStakingPoolV3 proxy; default the deployments.json entry
//   V3_TIMELOCK        the chain's LPTimelock; default the deployments.json TimelockController
//                      entry. The pool's owner() must be exactly this timelock and no ownership
//                      handover may be pending, or the script stops
//
// Since the review fix of 2026-12-10 `addRewards` accepts, at or after the pool's end, only the
// FIRST funding (`RewardsAlreadyFunded`); the script refuses to build a batch that would revert so.
//   V3_BATCH_FILE      where to write the batch; default a file in the OS temp dir
//
//     V3_REWARD_AMOUNT=75000 npx hardhat run scripts/v3-add-rewards-batch.js --network avalanche-fuji

const POOL_ABI = [
  "function owner() view returns (address)",
  "function pendingOwner() view returns (address)",
  "function rewardToken() view returns (address)",
  "function endEpoch() view returns (uint256)",
  "function totalRewards() view returns (uint256)",
];
const TOKEN_ABI = [
  "function decimals() view returns (uint8)",
  "function symbol() view returns (string)",
  "function balanceOf(address) view returns (uint256)",
];

/** The two calls, as the batch entries `lp-timelock.js` reads. Pure. */
function addRewardsOps({ pool, rewardToken, amount }) {
  if (BigInt(amount) <= 0n) throw new Error("The reward amount must be above zero");
  return [
    { target: rewardToken, kind: lpTimelock.REWARD_TOKEN_KIND, fn: "approve", args: [pool, String(amount)] },
    { target: pool, kind: lpTimelock.V3_POOL_KIND, fn: "addRewards", args: [String(amount)] },
  ];
}

/**
 * Reads the pool and its reward token, checks what would revert and builds the batch. Returns
 * the ops, the batch, the timelock, the amount in base units and the warnings.
 */
async function buildAddRewards({ poolAddress, timelockAddress, wholeAmount, provider = hre.ethers.provider }) {
  if (!timelockAddress) throw new Error("Set V3_TIMELOCK: no TimelockController is recorded for this chain");
  const pool = new hre.ethers.Contract(poolAddress, POOL_ABI, provider);
  const timelock = hre.ethers.getAddress(timelockAddress);
  const owner = hre.ethers.getAddress(await pool.owner());
  if (owner !== timelock) {
    throw new Error(
      `The pool ${poolAddress} is owned by ${owner}, not by the timelock ${timelock}: addRewards is owner-only, ` +
        "so a timelock batch would revert. Finish the ownership handover (or set V3_TIMELOCK) first"
    );
  }
  const pending = hre.ethers.getAddress(await pool.pendingOwner());
  if (pending !== hre.ethers.ZeroAddress) {
    throw new Error(
      `The pool ${poolAddress} has a pending owner ${pending}: an ownership handover is not finished. ` +
        "Let it be accepted (or cancelled) before funding the reward pool"
    );
  }
  const rewardToken = hre.ethers.getAddress(await pool.rewardToken());
  if (rewardToken === hre.ethers.ZeroAddress) {
    throw new Error(`The pool ${poolAddress} has no reward token: it was not deployed as Road to Mainnet Staking`);
  }
  const token = new hre.ethers.Contract(rewardToken, TOKEN_ABI, provider);
  const decimals = Number(await token.decimals());
  const amount = hre.ethers.parseUnits(String(wholeAmount), decimals);
  const ops = addRewardsOps({ pool: hre.ethers.getAddress(poolAddress), rewardToken, amount });
  const batch = lpTimelock.buildBatch(ops, "v3-add-rewards");

  const warnings = [];
  const held = await token.balanceOf(timelock);
  if (held < amount) {
    warnings.push(
      `The timelock ${timelock} holds ${hre.ethers.formatUnits(held, decimals)} of the reward token, ` +
        `less than ${hre.ethers.formatUnits(amount, decimals)}: send it ${hre.ethers.formatUnits(amount - held, decimals)} ` +
        "more before the batch executes, or the batch reverts"
    );
  }
  const now = BigInt((await provider.getBlock("latest")).timestamp);
  const end = await pool.endEpoch();
  const already = await pool.totalRewards();
  if (now >= end && already > 0n) {
    throw new Error(
      `The pool ${poolAddress} has ended (endEpoch ${end}) and already holds a reward pool of ` +
        `${hre.ethers.formatUnits(already, decimals)}: after the end only the first funding is accepted ` +
        "(RewardsAlreadyFunded). No batch was written"
    );
  }
  if (now >= end) {
    warnings.push("The pool has already ended: this is the one late funding it accepts, schedule it once");
  }
  return { ops, batch, timelock, rewardToken, decimals, amount, warnings, symbol: await token.symbol() };
}

async function main() {
  const chainId = await pools.chainId();
  const raw = process.env.V3_REWARD_AMOUNT;
  if (!raw || !/^[0-9]+(\.[0-9]+)?$/.test(raw)) {
    throw new Error("Set V3_REWARD_AMOUNT to the amount in whole tokens, e.g. 75000");
  }
  const poolAddress = process.env.V3_POOL || pools.registryAddress(chainId, lpTimelock.V3_POOL_KIND);
  if (!poolAddress) throw new Error(`Set V3_POOL: no ${lpTimelock.V3_POOL_KIND} recorded for chain ${chainId}`);

  const timelockAddress = process.env.V3_TIMELOCK || pools.registryAddress(chainId, "TimelockController");
  const result = await buildAddRewards({ poolAddress, timelockAddress, wholeAmount: raw });
  const batchFile =
    process.env.V3_BATCH_FILE || path.join(os.tmpdir(), `v3-add-rewards-${chainId}-${Date.now()}.json`);
  fs.writeFileSync(
    batchFile,
    JSON.stringify(result.ops.map((op) => ({ target: op.target, fn: op.fn, args: op.args })), null, 2) + "\n"
  );

  console.log(`Pool:          ${poolAddress}`);
  console.log(`Timelock:      ${result.timelock} (the pool's owner, the caller of addRewards)`);
  console.log(`Reward token:  ${result.rewardToken} (${result.symbol}, ${result.decimals} decimals)`);
  console.log(`Amount:        ${raw} = ${result.amount} base units`);
  console.log(`\n── The timelock batch (${result.batch.calls.length} calls, id ${result.batch.id}) ──`);
  for (const call of result.batch.calls) console.log(`  ${lpTimelock.describeCall(call)}`);
  for (const w of result.warnings) console.log(`\nWARNING: ${w}`);
  console.log(`\nThe batch file: ${batchFile}`);
  console.log(
    `  TIMELOCK_ACTION=schedule-batch TIMELOCK_BATCH=${batchFile} TIMELOCK_SALT_TAG=v3-add-rewards \\\n` +
      `    npx hardhat run scripts/lp-timelock.js --network ${hre.network.name}\n` +
      `  TIMELOCK_ACTION=execute-batch  TIMELOCK_BATCH=${batchFile} TIMELOCK_SALT_TAG=v3-add-rewards \\\n` +
      `    npx hardhat run scripts/lp-timelock.js --network ${hre.network.name}`
  );
}

module.exports = { addRewardsOps, buildAddRewards };

if (require.main === module) {
  main().catch((error) => {
    console.error(error.message || error);
    process.exitCode = 1;
  });
}
