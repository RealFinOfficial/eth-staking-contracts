const ethers = require("ethers");

// The in-place upgrade refusal for the staking contract (`WeightedStakingPoolV3`), shared by
// scripts/deploy-implementation.js and scripts/lp-timelock.js (reviews of 2026-12-10).
//
// Road to Mainnet Staking is deployed on NEW proxies. A staking contract may be upgraded in place
// ONLY when it already runs the current reward revision AND holds no stake:
//   - `rewardToken()` answers with a non-zero address,
//   - `rewardTarget()` answers with a value above zero,
//   - `penaltyReceiver()` answers with a non-zero address,
//   - `totalStaked()` is zero.
// An earlier implementation (the minimal pool, or the db26a15 reward revision without a target and
// a penalty receiver) would come out of the upgrade with a zero target (every `addRewards` reverts,
// `rewardsFunded()` true from the start) or a zero penalty receiver (an early `withdraw` reverts),
// and with stakes in it every exit can lock.

const POOL_ABI = [
  "function rewardToken() view returns (address)",
  "function rewardTarget() view returns (uint256)",
  "function penaltyReceiver() view returns (address)",
  "function totalStaked() view returns (uint256)",
];

const NEW_PROXIES =
  "Road to Mainnet Staking needs NEW proxies (scripts/deploy-staking-v3.js on a registry without the v3 " +
  "entries); a staking contract is never upgraded into it in place.";

async function read(pool, fn, proxyAddress) {
  try {
    return await pool[fn]();
  } catch (error) {
    throw new Error(
      `Refused: the WeightedStakingPoolV3 proxy ${proxyAddress} does not answer ${fn}(), so it runs an ` +
        `implementation before the current reward revision. ${NEW_PROXIES}`
    );
  }
}

/** Throws a plain refusal unless the proxy may be upgraded in place (see above). */
async function refuseStakingPoolUpgrade(proxyAddress, provider) {
  const pool = new ethers.Contract(proxyAddress, POOL_ABI, provider);
  const rewardToken = await read(pool, "rewardToken", proxyAddress);
  if (ethers.getAddress(rewardToken) === ethers.ZeroAddress) {
    throw new Error(
      `Refused: the WeightedStakingPoolV3 proxy ${proxyAddress} has no reward token (rewardToken() is zero), so it ` +
        `is not on the reward revision. ${NEW_PROXIES}`
    );
  }
  const target = await read(pool, "rewardTarget", proxyAddress);
  if (target === 0n) {
    throw new Error(
      `Refused: the WeightedStakingPoolV3 proxy ${proxyAddress} has no reward target (rewardTarget() is zero): ` +
        `every addRewards would revert and the pool would read as funded from the start. ${NEW_PROXIES}`
    );
  }
  const receiver = await read(pool, "penaltyReceiver", proxyAddress);
  if (ethers.getAddress(receiver) === ethers.ZeroAddress) {
    throw new Error(
      `Refused: the WeightedStakingPoolV3 proxy ${proxyAddress} has no penalty receiver (penaltyReceiver() is ` +
        `zero): every early withdraw would revert. ${NEW_PROXIES}`
    );
  }
  const staked = await read(pool, "totalStaked", proxyAddress);
  if (staked > 0n) {
    throw new Error(
      `Refused: the WeightedStakingPoolV3 proxy ${proxyAddress} holds stakes (totalStaked() = ${staked}); an ` +
        `upgrade in place would put those stakes at risk. ${NEW_PROXIES}`
    );
  }
}

module.exports = { refuseStakingPoolUpgrade, NEW_PROXIES };
