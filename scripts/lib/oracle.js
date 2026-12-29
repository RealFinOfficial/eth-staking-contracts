const hre = require("hardhat");

// The check `libraries/OracleHistory.sol` (`requireServes`) makes on chain, made BEFORE a script
// sends anything: `BonusEscrow`'s constructor and `V3BonusVault._setVault` refuse a pool that cannot
// serve their 30-minute mean, and by then a run has already sent and recorded earlier transactions.
// `deploy-lp-staking.js` makes the same check for the windows it configures.

const VAULT_POOL_ABI = ["function pool() view returns (address)"];
const POOL_ORACLE_ABI = [
  "function slot0() view returns (uint160, int24, uint16, uint16 observationCardinality, uint16, uint8, bool)",
  "function observe(uint32[]) view returns (int56[], uint160[])",
];

/** `BonusEscrow.VALUATION_WINDOW` and `V3BonusVault.VALUATION_WINDOW`, in seconds. */
const BONUS_VALUATION_WINDOW = 1800;

/**
 * Throws unless the Uniswap pool of `vaultAddress` serves `observe([window, 0])` now and forever: at
 * least `window + 1` CURRENT observation slots (one second per slot) and `window` seconds of history.
 * Read-only. `what` names the deployment that would revert.
 */
async function requireVaultPoolServes(vaultAddress, window, what) {
  const vault = new hre.ethers.Contract(vaultAddress, VAULT_POOL_ABI, hre.ethers.provider);
  const poolAddress = hre.ethers.getAddress(await vault.pool());
  const pool = new hre.ethers.Contract(poolAddress, POOL_ORACLE_ABI, hre.ethers.provider);
  const cardinality = Number((await pool.slot0()).observationCardinality);
  const needed = window + 1;
  if (cardinality < needed) {
    throw new Error(
      `The Uniswap pool ${poolAddress} has ${cardinality} observation slots (its CURRENT observationCardinality), ` +
        `and a ${window}s window needs at least ${needed}. ${what} would revert CardinalityTooLow, so nothing was ` +
        `sent. Grow the pool and let the new size take effect first (scripts/grow-oracle.js, ` +
        `LP_ORACLE_TARGET=${needed}), then run again.`
    );
  }
  try {
    await pool.observe([window, 0]);
  } catch {
    throw new Error(
      `The Uniswap pool ${poolAddress} has ${cardinality} observation slots (${needed} needed), but ` +
        `observe([${window}, 0]) reverts: its history is shorter than ${window}s. ${what} would revert ` +
        `HistoryTooShort, so nothing was sent. Wait until the pool holds ${window}s of history, then run again.`
    );
  }
}

module.exports = { BONUS_VALUATION_WINDOW, requireVaultPoolServes };
