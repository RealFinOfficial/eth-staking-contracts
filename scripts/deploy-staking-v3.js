const fs = require("fs");
const os = require("os");
const path = require("path");

const hre = require("hardhat");
const pools = require("./lib/pools");
const { deployProxyPair } = require("./lib/proxies");
const { BONUS_VALUATION_WINDOW, requireVaultPoolServes } = require("./lib/oracle");
const lpTimelock = require("./lp-timelock");

// Deploys the staking v3 campaign beside a LIVE LP stack: the three UUPS proxies
// `WeightedStakingPoolV3`, `V3BonusVault` and `StakingMigrator`, and the transition's fourth proxy
// `TransitionReceiver` (spec 01 §9.10, 2026-11-20), wires what the deployer may wire
// while it still owns them (nothing that opens a route), nominates the `LPTimelock` as their owner,
// and writes the ONE timelock batch that finishes the job. No route works before that batch: the
// pool's and the bonus vault's `migrator` stay zero until the timelock owns all three.
//
// ──────────────────────── what it does, in order ────────────────────────
//
//   1. config and the on-chain checks: the LP vault's pool pair must be exactly {V3_ASSET, V3_USDC},
//      the activation must be before the end, the end in the future
//   2. `WeightedStakingPoolV3` + `LPProxy`, `initialize(deployer, $ASSET, rewardToken, activation,
//      end, stakeSigner, penaltyReceiver, rewardTarget)` — Road to Mainnet Staking (2026-12-10): it holds the
//      $ASSET principal for the window, splits the USDC reward pool by (principal + loyalty bonus)
//      x time, and sends the early-withdrawal penalty (50 % falling to 5 %) to `penaltyReceiver`.
//      `stakeSigner` signs the backend's `StakeVoucher(address user,uint256 nonce,uint256 deadline)`
//      for a direct `stake`. The reward pool is funded after the batch, by the timelock
//      (`addRewards`, see scripts/v3-add-rewards-batch.js)
//   3. `V3BonusVault` + `LPProxy`, `initialize(deployer, $ASSET, migrator = 0, pool, lpVault)` —
//      no cap on what the reservations may owe (owner's decision of 2026-11-12)
//   4. `StakingMigrator(lpVault, USDC, $ASSET)` + `LPProxy`, `initialize(deployer, pool, bonusVault,
//      migratorSigner, twapWindow, maxDeviationTicks, valuationWindow)` — born with routes 1 and 2
//      PAUSED (`compoundPaused = true`) and the rates 1000 / 1000 / 500 bps
//   4b. `TransitionReceiver(migrator)` + `LPProxy`, `initialize(deployer, deliverer)` — the receiving
//      side of the transition; `deliverer` is the service key (V3_TRANSITION_DELIVERER, zero = none)
//   5. the DIRECT wiring, sent by the deployer while it owns the proxies (skipped when already on
//      chain): `pool.setBonusVault(bonusVault)`; `migrator.initializeTransition(receiver)` when the
//      deployer still owns a migrator that carries it and has no receiver yet
//      (`setTransitionReceiver(receiver)` instead when the reinitializer already ran and the
//      receiver was set back to zero); then
//      `transferOwnership(timelock)` on all four — a NOMINATION (Ownable2Step), the deployer stays
//      owner until the timelock accepts
//   6. the TIMELOCK batch (owner tier, one operation, in this order), written to a file
//      `lp-timelock.js` reads:
//        WeightedStakingPoolV3.acceptOwnership()
//        V3BonusVault.acceptOwnership()
//        StakingMigrator.acceptOwnership()
//        TransitionReceiver.acceptOwnership()
//        StakingMigrator.upgradeToAndCall(V3_MIGRATOR_IMPLEMENTATION, initializeTransition(receiver))
//                       only on a LIVE migrator the timelock already owns that predates the
//                       transition (no transitionReceiver()); the one operation of spec 01 §9.10
//        StakingMigrator.initializeTransition(receiver)   instead, on a timelock-owned migrator that
//                       carries the transition but was never linked (initialized version 1), or
//        StakingMigrator.setTransitionReceiver(receiver)  on one whose receiver was set back to zero
//                       after initializeTransition ran (version 2: the reinitializer is spent)
//        WeightedStakingPoolV3.setMigrator(migrator)   the routes open only here, after the timelock
//        V3BonusVault.setMigrator(migrator)            owns all three contracts
//        LPStakingVault.upgradeToAndCall(V3_VAULT_IMPLEMENTATION, initializeV2())   only when the
//                       live vault has no bonusHookGas() yet (746b22c and the first v3 build of
//                       2026-11-09); initializeV2 writes the gas defaults 400,000 / 1,000,000
//        LPStakingVault.setBonusHookGas(LP_BONUS_HOOK_GAS, LP_BONUS_LISTENER_GAS)   only when they
//                       differ from what the vault will hold after the upgrade
//        LPStakingVault.setBonusListener(bonusVault)
//        LPStakingVault.setStakeOperator(migrator, true)
//   7. the operator's steps after the batch: fund the bonus vault with $ASSET any time before the
//      end (`V3BonusVault.fund`), and `StakingMigrator.unpauseCompound()` once the pool has the
//      liquidity routes 1 and 2 need (the vault's operator). The USDC reward pool goes in through
//      the timelock: `scripts/v3-add-rewards-batch.js` writes the batch (USDC transfer to the
//      timelock first, then approve + `addRewards` as the timelock)
//
// The four proxies are recorded in deployments.json (kinds `WeightedStakingPoolV3`,
// `V3BonusVault`, `StakingMigrator`, `TransitionReceiver`) as each one exists, so a failed run loses no address. A run
// RESUMES: every kind already recorded for the chain (with code at its address) is reused and
// printed as "recorded" instead of being deployed again, and every wiring step and batch call is
// skipped when its effect is already on chain. To deploy afresh, remove the four entries first.
// A recorded staking contract is reused only when it already runs Road to Mainnet Staking with this
// run's V3_REWARD_TOKEN and V3_PENALTY_RECEIVER (`checkRecordedPool`); an older one stops the run:
// Road to Mainnet Staking is deployed on NEW proxies, never by upgrading a staking contract in place.
// It must also hold this run's V3_ACTIVATION_EPOCH, V3_END_EPOCH, V3_STAKE_SIGNER and V3_REWARD_TARGET,
// or the run stops before printing anything: moved dates need four NEW proxies (the contract cannot
// change them), a new signer or target is set on the live contract by the timelock first.
// A recorded `TransitionReceiver` is reused only when its immutable `migrator()` is the migrator of
// this run; a receiver bound to another migrator stops the run (remove its entry to deploy a new one).
//
// ──────────────────────── environment ────────────────────────
//
//   V3_ACTIVATION_EPOCH       required, unix seconds: start of the v3 active period
//   V3_END_EPOCH              required, unix seconds: end of the v3 period = the bonus unlock time
//   V3_STAKE_SIGNER           required: the v3 pool's StakeVoucher signer (a backend key)
//   V3_PENALTY_RECEIVER       required: the receiver of the early-withdrawal penalty (in $ASSET)
//   V3_REWARD_TOKEN           the reward pool's token; default V3_USDC
//   V3_REWARD_TARGET          required: the full reward pool in whole tokens of the reward token
//                             (82500 for 82,500 USDC on mainnet), converted with its decimals read on
//                             chain. No USDC is paid to anyone before the pool holds exactly this
//   V3_MIGRATOR_SIGNER        the TransitionVoucher signer; defaults to V3_STAKE_SIGNER
//   V3_ASSET / V3_USDC        default: the LPZapper entry's `asset` / `usdc` in deployments.json
//   V3_LP_VAULT               default: the LPStakingVault entry
//   LP_BONUS_HOOK_GAS         gas the vault forwards to the ApeBond escrow's onUnstake; default
//                             400000 (bounds 100000..3000000). Glamsterdam fix, audit notes item 20
//   LP_BONUS_LISTENER_GAS     gas the vault forwards to each listener notification; default 1000000.
//                             Measure both first: scripts/measure-hook-gas.js
//   V3_TIMELOCK               default: the TimelockController entry
//   V3_TWAP_WINDOW            the migrator's swap guard window, default 300 (the zapper's)
//   V3_TWAP_MAX_DEVIATION_TICKS  default 953 (the zapper's 1000 bps)
//   V3_VALUATION_WINDOW       default 1800 (the adapter's): the mean tick valuing the LP USDC leg
//   V3_VAULT_IMPLEMENTATION   the new LPStakingVault implementation (deploy-implementation.js,
//                             IMPL_TARGET=LPStakingVault) when the live vault predates the listener
//   V3_TRANSITION_DELIVERER   the TransitionReceiver's service key (spec 03 §9.4); default zero:
//                             no service, every holder delivers or releases from its own wallet
//   V3_MIGRATOR_IMPLEMENTATION  the new StakingMigrator implementation (deploy-implementation.js,
//                             IMPL_TARGET=StakingMigrator) when the live migrator predates the
//                             transition; the batch upgrades it with initializeTransition(receiver)
//   V3_BATCH_FILE             where to write the timelock batch; default a file in the OS temp dir
//   CONFIRM=yes               required on mainnet
//
//     V3_ACTIVATION_EPOCH=… V3_END_EPOCH=… V3_STAKE_SIGNER=0x… V3_PENALTY_RECEIVER=0x… \
//       npx hardhat run scripts/deploy-staking-v3.js --network sepolia

const POOL_KIND = lpTimelock.V3_POOL_KIND;
const BONUS_KIND = lpTimelock.V3_BONUS_KIND;
const MIGRATOR_KIND = lpTimelock.MIGRATOR_KIND;
const RECEIVER_KIND = lpTimelock.RECEIVER_KIND;

const MIGRATOR_TRANSITION_ABI = [
  "function transitionReceiver() view returns (address)",
  "function initializeTransition(address receiver_)",
];
const RECEIVER_ABI = [
  "function HOLDER_INIT_CODE_HASH() view returns (bytes32)",
  "function migrator() view returns (address)",
];

/**
 * OpenZeppelin `Initializable`'s ERC-7201 slot (`openzeppelin.storage.Initializable`): its low
 * 8 bytes are `_initialized`, the version of the last initializer that ran on the proxy.
 */
const INITIALIZABLE_SLOT = "0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00";
/** The `reinitializer` version of `StakingMigrator.initializeTransition`. */
const TRANSITION_INITIALIZER_VERSION = 2n;

/** The vault's defaults (`BONUS_HOOK_GAS` / `BONUS_LISTENER_GAS`), written by `initializeV2`. */
const DEFAULT_BONUS_HOOK_GAS = 400000;
const DEFAULT_BONUS_LISTENER_GAS = 1000000;
const INITIALIZE_V2_DATA = new hre.ethers.Interface(["function initializeV2()"]).encodeFunctionData("initializeV2", []);

const VAULT_ABI = [
  "function token0() view returns (address)",
  "function token1() view returns (address)",
  "function pool() view returns (address)",
  "function owner() view returns (address)",
  "function bonusListener() view returns (address)",
  "function isStakeOperator(address) view returns (bool)",
  "function bonusHookGas() view returns (uint256)",
  "function bonusListenerGas() view returns (uint256)",
];

function sameAddress(a, b) {
  return String(a).toLowerCase() === String(b).toLowerCase();
}

function readAddress(name, fallback) {
  const raw = process.env[name] || fallback;
  if (!raw) throw new Error(`Set ${name}`);
  if (!hre.ethers.isAddress(raw)) throw new Error(`${name} is not an address: ${raw}`);
  return hre.ethers.getAddress(raw);
}

function readInteger(name, fallback) {
  const raw = process.env[name];
  if (raw === undefined || raw === "") {
    if (fallback === undefined) throw new Error(`Set ${name}`);
    return fallback;
  }
  if (!/^[0-9]+$/.test(raw)) throw new Error(`${name} must be a whole number — got ${raw}`);
  return Number(raw);
}

/** A positive amount in whole tokens ("82500", "10.5"), kept as text until the decimals are read. */
function readWholeAmount(name) {
  const raw = process.env[name];
  if (raw === undefined || raw === "") throw new Error(`Set ${name}`);
  if (!/^[0-9]+(\.[0-9]+)?$/.test(raw) || !/[1-9]/.test(raw)) {
    throw new Error(`${name} must be a positive amount in whole tokens, e.g. 82500 — got ${raw}`);
  }
  return raw;
}

/** `config.rewardTarget` (whole tokens) in base units of the reward token, decimals read on chain. */
async function rewardTargetUnits(config) {
  const token = new hre.ethers.Contract(
    config.rewardToken,
    ["function decimals() view returns (uint8)"],
    hre.ethers.provider
  );
  const units = hre.ethers.parseUnits(String(config.rewardTarget), Number(await token.decimals()));
  if (units === 0n) throw new Error(`The reward target ${config.rewardTarget} is zero in base units`);
  return units;
}

/** The configuration, from the environment and the registry. Pure apart from the registry read. */
function readConfig(chainId) {
  const registry = pools.readRegistry()[String(chainId)] || {};
  const zapper = registry.LPZapper || {};
  const stakeSigner = readAddress("V3_STAKE_SIGNER");
  const usdc = readAddress("V3_USDC", zapper.usdc);
  const config = {
    activationEpoch: readInteger("V3_ACTIVATION_EPOCH"),
    endEpoch: readInteger("V3_END_EPOCH"),
    stakeSigner,
    migratorSigner: readAddress("V3_MIGRATOR_SIGNER", stakeSigner),
    penaltyReceiver: readAddress("V3_PENALTY_RECEIVER"),
    asset: readAddress("V3_ASSET", zapper.asset),
    usdc,
    rewardToken: readAddress("V3_REWARD_TOKEN", usdc),
    rewardTarget: readWholeAmount("V3_REWARD_TARGET"),
    lpVault: readAddress("V3_LP_VAULT", registry.LPStakingVault && registry.LPStakingVault.address),
    timelock: readAddress("V3_TIMELOCK", registry.TimelockController && registry.TimelockController.address),
    twapWindow: readInteger("V3_TWAP_WINDOW", 300),
    maxDeviationTicks: readInteger("V3_TWAP_MAX_DEVIATION_TICKS", 953),
    valuationWindow: readInteger("V3_VALUATION_WINDOW", 1800),
    bonusHookGas: readInteger("LP_BONUS_HOOK_GAS", DEFAULT_BONUS_HOOK_GAS),
    bonusListenerGas: readInteger("LP_BONUS_LISTENER_GAS", DEFAULT_BONUS_LISTENER_GAS),
    vaultImplementation: process.env.V3_VAULT_IMPLEMENTATION
      ? readAddress("V3_VAULT_IMPLEMENTATION")
      : null,
    deliverer: process.env.V3_TRANSITION_DELIVERER
      ? readAddress("V3_TRANSITION_DELIVERER")
      : hre.ethers.ZeroAddress,
    migratorImplementation: process.env.V3_MIGRATOR_IMPLEMENTATION
      ? readAddress("V3_MIGRATOR_IMPLEMENTATION")
      : null,
  };
  if (config.endEpoch <= config.activationEpoch) {
    throw new Error(`V3_END_EPOCH (${config.endEpoch}) must be after V3_ACTIVATION_EPOCH (${config.activationEpoch})`);
  }
  if (sameAddress(config.rewardToken, config.asset)) {
    throw new Error(`V3_REWARD_TOKEN (${config.rewardToken}) must not be the staking token V3_ASSET`);
  }
  return config;
}

/** The pair check: the LP vault's pool must be exactly {asset, usdc}. */
async function checkMarket(config) {
  const vault = new hre.ethers.Contract(config.lpVault, VAULT_ABI, hre.ethers.provider);
  const token0 = hre.ethers.getAddress(await vault.token0());
  const token1 = hre.ethers.getAddress(await vault.token1());
  const pair = [token0, token1];
  if (!pair.some((t) => sameAddress(t, config.asset)) || !pair.some((t) => sameAddress(t, config.usdc))) {
    throw new Error(
      `The LP vault ${config.lpVault} trades ${token0} / ${token1}, not V3_ASSET ${config.asset} / ` +
        `V3_USDC ${config.usdc}`
    );
  }
  return { token0, token1, pool: hre.ethers.getAddress(await vault.pool()) };
}

/**
 * The migrator's transition receiver, or `null` when its code predates the transition (no
 * `transitionReceiver()`): such a migrator is upgraded with `initializeTransition`.
 */
async function migratorReceiver(migratorAddress) {
  const migrator = new hre.ethers.Contract(migratorAddress, MIGRATOR_TRANSITION_ABI, hre.ethers.provider);
  try {
    return hre.ethers.getAddress(await migrator.transitionReceiver());
  } catch {
    return null;
  }
}

/**
 * Whether `initializeTransition` (reinitializer 2) already ran on the migrator proxy. A zero
 * `transitionReceiver()` is both the state of a migrator never linked (version 1: link it with
 * `initializeTransition`) and the state after `setTransitionReceiver(0)` (version 2: the
 * reinitializer is spent, relink it with `setTransitionReceiver`).
 */
async function transitionInitialized(migratorAddress) {
  const word = await hre.ethers.provider.getStorage(migratorAddress, INITIALIZABLE_SLOT);
  const version = BigInt(word) & 0xffffffffffffffffn;
  return version >= TRANSITION_INITIALIZER_VERSION;
}

/** Whether the live vault already carries `bonusListener()` (the staking v3 vault revision). */
async function vaultHasListener(vaultAddress) {
  const vault = new hre.ethers.Contract(vaultAddress, VAULT_ABI, hre.ethers.provider);
  try {
    await vault.bonusListener();
    return true;
  } catch {
    return false;
  }
}

/** The vault's two hook gas allowances, or `null` when its code predates them (no `bonusHookGas()`). */
async function vaultHookGas(vaultAddress) {
  const vault = new hre.ethers.Contract(vaultAddress, VAULT_ABI, hre.ethers.provider);
  try {
    return { escrow: Number(await vault.bonusHookGas()), listener: Number(await vault.bonusListenerGas()) };
  } catch {
    return null;
  }
}

/**
 * A kind the registry already records for this chain, with code at its address, or `null`.
 * Reused instead of deployed again (the resume path); printed as "recorded".
 */
async function recordedProxy(chainId, kind) {
  const address = pools.registryAddress(chainId, kind);
  if (!address) return null;
  const code = await hre.ethers.provider.getCode(address);
  if (code === "0x") {
    throw new Error(
      `deployments.json records ${kind} at ${address} for chain ${chainId}, but there is no code there — ` +
        "remove the stale entry or fix the network"
    );
  }
  console.log(`${kind}: recorded at ${address}, reused (not deployed again)`);
  return { address: hre.ethers.getAddress(address), recorded: true };
}

const POOL_REWARD_ABI = [
  "function rewardToken() view returns (address)",
  "function penaltyReceiver() view returns (address)",
  "function rewardTarget() view returns (uint256)",
  "function activationEpoch() view returns (uint256)",
  "function endEpoch() view returns (uint256)",
  "function signer() view returns (address)",
];

/**
 * The resume path of the staking contract (review fix of 2026-12-10): a staking contract recorded
 * for the chain is reused ONLY when it already runs Road to Mainnet Staking with this run's reward
 * token and penalty receiver. An older contract (the minimal pool, no `rewardToken()` /
 * `penaltyReceiver()`, or a zero reward token) is never reused: Road to Mainnet Staking needs NEW
 * proxies, so the run stops and names the entry to remove. Since 2026-12-15 it also needs this run's
 * dates, stake signer and reward target; every difference is named with both values.
 */
async function checkRecordedPool(address, config) {
  const pool = new hre.ethers.Contract(address, POOL_REWARD_ABI, hre.ethers.provider);
  const remove =
    `Road to Mainnet Staking needs a NEW staking contract: remove the ${POOL_KIND} entry (and the three ` +
    "other v3 entries) from deployments.json to deploy a fresh set.";
  let rewardToken;
  let penaltyReceiver;
  let rewardTarget;
  try {
    rewardToken = hre.ethers.getAddress(await pool.rewardToken());
    penaltyReceiver = hre.ethers.getAddress(await pool.penaltyReceiver());
    rewardTarget = await pool.rewardTarget();
  } catch (error) {
    throw new Error(
      `The recorded ${POOL_KIND} ${address} does not answer rewardToken() / penaltyReceiver() / rewardTarget(): it runs an ` +
        `earlier implementation without the reward pool. ${remove}`
    );
  }
  if (rewardToken === hre.ethers.ZeroAddress) {
    throw new Error(
      `The recorded ${POOL_KIND} ${address} has no reward token (rewardToken() is zero): it was not ` +
        `deployed as Road to Mainnet Staking. ${remove}`
    );
  }
  if (!sameAddress(rewardToken, config.rewardToken) || !sameAddress(penaltyReceiver, config.penaltyReceiver)) {
    throw new Error(
      `The recorded ${POOL_KIND} ${address} has the reward token ${rewardToken} and the penalty receiver ` +
        `${penaltyReceiver}, not this run's ${config.rewardToken} and ${config.penaltyReceiver} (both are ` +
        `fixed at its initialization). Run with those values, or ${remove.charAt(0).toLowerCase()}${remove.slice(1)}`
    );
  }
  // The dates, the stake signer and the reward target are printed by the run as if they applied, so
  // a recorded contract with other values stops it (fix of 2026-12-15). Every difference is named.
  const activationEpoch = await pool.activationEpoch();
  const endEpoch = await pool.endEpoch();
  const signer = hre.ethers.getAddress(await pool.signer());
  const target = await rewardTargetUnits(config);
  const dates = [];
  const settable = [];
  if (activationEpoch !== BigInt(config.activationEpoch)) {
    dates.push(
      `  activationEpoch(): on chain ${activationEpoch} (${pools.epochToIso(Number(activationEpoch))}), ` +
        `this run ${config.activationEpoch} (${pools.epochToIso(config.activationEpoch)}) [V3_ACTIVATION_EPOCH]`
    );
  }
  if (endEpoch !== BigInt(config.endEpoch)) {
    dates.push(
      `  endEpoch(): on chain ${endEpoch} (${pools.epochToIso(Number(endEpoch))}), ` +
        `this run ${config.endEpoch} (${pools.epochToIso(config.endEpoch)}) [V3_END_EPOCH]`
    );
  }
  if (!sameAddress(signer, config.stakeSigner)) {
    settable.push(`  signer(): on chain ${signer}, this run ${config.stakeSigner} [V3_STAKE_SIGNER]`);
  }
  if (rewardTarget !== target) {
    settable.push(
      `  rewardTarget(): on chain ${rewardTarget} base units, this run ${target} base units ` +
        `[V3_REWARD_TARGET ${config.rewardTarget}]`
    );
  }
  if (dates.length === 0 && settable.length === 0) return;
  const lines = [`The recorded ${POOL_KIND} ${address} differs from this run:`, ...dates, ...settable];
  if (dates.length > 0) {
    lines.push(
      "The contract cannot change its dates: a moved campaign needs NEW proxies. Remove or rename the four " +
        `registry entries ${POOL_KIND}, ${BONUS_KIND}, ${MIGRATOR_KIND}, ${RECEIVER_KIND} in deployments.json, ` +
        "then run again."
    );
  }
  if (settable.length > 0) {
    lines.push(
      "The stake signer and the reward target of a live contract are changed by the timelock (setSigner, " +
        "setRewardTarget), not by this run: run with the values that are on chain."
    );
  }
  throw new Error(lines.join("\n"));
}

/**
 * Steps 2-4. Each proxy is recorded as soon as it exists; a kind already recorded is reused. A run
 * that deploys the bonus vault first checks that the LP vault's pool serves its 30-minute mean.
 * @returns {{pool, bonusVault, migrator}} `deployProxyPair` results, or `{address, recorded}`
 */
async function deployContracts({ chainId, deployer, config }) {
  const recordedPool = await recordedProxy(chainId, POOL_KIND);
  if (recordedPool) await checkRecordedPool(recordedPool.address, config);
  if (!pools.registryAddress(chainId, BONUS_KIND)) {
    await requireVaultPoolServes(config.lpVault, BONUS_VALUATION_WINDOW, `${BONUS_KIND}'s initialize`);
  }
  const pool = recordedPool || (await deployPool({ chainId, deployer, config }));
  const bonusVault =
    (await recordedProxy(chainId, BONUS_KIND)) || (await deployBonusVault({ chainId, deployer, config, pool }));
  const migrator =
    (await recordedProxy(chainId, MIGRATOR_KIND)) ||
    (await deployMigrator({ chainId, deployer, config, pool, bonusVault }));
  const recordedReceiver = await recordedProxy(chainId, RECEIVER_KIND);
  if (recordedReceiver) {
    // The receiver's migrator() is an immutable of its implementation: a receiver recorded for
    // another migrator would hand every delivery to that one.
    const bound = hre.ethers.getAddress(
      await new hre.ethers.Contract(recordedReceiver.address, RECEIVER_ABI, hre.ethers.provider).migrator()
    );
    if (!sameAddress(bound, migrator.address)) {
      throw new Error(
        `The recorded TransitionReceiver ${recordedReceiver.address} is bound to the migrator ${bound}, not to ` +
          `this run's migrator ${migrator.address} (its migrator() is immutable). Remove the TransitionReceiver ` +
          "entry from deployments.json to deploy a receiver for this migrator."
      );
    }
  }
  const receiver = recordedReceiver || (await deployReceiver({ chainId, deployer, config, migrator }));
  return { pool, bonusVault, migrator, receiver };
}

/**
 * Step 4b: the `TransitionReceiver` (constructor: the migrator PROXY, which it reads its asset,
 * USDC and LP vault from) behind its own `LPProxy`, owned by the deployer until the timelock accepts.
 */
async function deployReceiver({ chainId, deployer, config, migrator }) {
  // A config built in code (the fork suite's) may leave the deliverer out: zero, as readConfig's default.
  const deliverer = config.deliverer || hre.ethers.ZeroAddress;
  const receiver = await deployProxyPair(RECEIVER_KIND, [migrator.address], [deployer.address, deliverer], deployer);
  const holderInitCodeHash = await new hre.ethers.Contract(
    receiver.address,
    RECEIVER_ABI,
    hre.ethers.provider
  ).HOLDER_INIT_CODE_HASH();
  pools.recordDeployment(chainId, RECEIVER_KIND, receiver.address, {
    deployTx: receiver.tx.hash,
    block: receiver.receipt.blockNumber,
    implementation: receiver.impl.address,
    implementationTx: receiver.impl.tx.hash,
    migrator: migrator.address,
    deliverer,
    holderInitCodeHash,
    owner: deployer.address,
  });
  return receiver;
}

async function deployPool({ chainId, deployer, config }) {
  const rewardTarget = await rewardTargetUnits(config);
  const pool = await deployProxyPair(
    POOL_KIND,
    [],
    [
      deployer.address,
      config.asset,
      config.rewardToken,
      config.activationEpoch,
      config.endEpoch,
      config.stakeSigner,
      config.penaltyReceiver,
      rewardTarget,
    ],
    deployer
  );
  pools.recordDeployment(chainId, POOL_KIND, pool.address, {
    deployTx: pool.tx.hash,
    block: pool.receipt.blockNumber,
    implementation: pool.impl.address,
    implementationTx: pool.impl.tx.hash,
    stakingToken: config.asset,
    rewardToken: config.rewardToken,
    activationEpoch: config.activationEpoch,
    endEpoch: config.endEpoch,
    signer: config.stakeSigner,
    penaltyReceiver: config.penaltyReceiver,
    rewardTarget: rewardTarget.toString(),
    owner: deployer.address,
  });
  return pool;
}

async function deployBonusVault({ chainId, deployer, config, pool }) {
  const bonusVault = await deployProxyPair(
    BONUS_KIND,
    [],
    [deployer.address, config.asset, hre.ethers.ZeroAddress, pool.address, config.lpVault],
    deployer
  );
  pools.recordDeployment(chainId, BONUS_KIND, bonusVault.address, {
    deployTx: bonusVault.tx.hash,
    block: bonusVault.receipt.blockNumber,
    implementation: bonusVault.impl.address,
    implementationTx: bonusVault.impl.tx.hash,
    bonusToken: config.asset,
    pool: pool.address,
    vault: config.lpVault,
    owner: deployer.address,
  });
  return bonusVault;
}

async function deployMigrator({ chainId, deployer, config, pool, bonusVault }) {
  const migrator = await deployProxyPair(
    MIGRATOR_KIND,
    [config.lpVault, config.usdc, config.asset],
    [
      deployer.address,
      pool.address,
      bonusVault.address,
      config.migratorSigner,
      config.twapWindow,
      config.maxDeviationTicks,
      config.valuationWindow,
    ],
    deployer
  );
  pools.recordDeployment(chainId, MIGRATOR_KIND, migrator.address, {
    deployTx: migrator.tx.hash,
    block: migrator.receipt.blockNumber,
    implementation: migrator.impl.address,
    implementationTx: migrator.impl.tx.hash,
    lpVault: config.lpVault,
    usdc: config.usdc,
    asset: config.asset,
    stakingPool: pool.address,
    bonusVault: bonusVault.address,
    signer: config.migratorSigner,
    twapWindow: config.twapWindow,
    maxTwapDeviationTicks: config.maxDeviationTicks,
    valuationWindow: config.valuationWindow,
    owner: deployer.address,
  });
  return migrator;
}

/**
 * Step 5: what the deployer sends while it owns the three proxies, then the nominations. Every
 * call is skipped when its effect is already on chain, so a resumed run sends nothing twice. The
 * two `setMigrator` calls are NOT here: they open the routes, so they go in the timelock batch.
 */
async function wireDirect({ deployer, addresses, timelock }) {
  const pool = await hre.ethers.getContractAt(POOL_KIND, addresses.pool, deployer);
  const bonusVault = await hre.ethers.getContractAt(BONUS_KIND, addresses.bonusVault, deployer);
  const migrator = await hre.ethers.getContractAt(MIGRATOR_KIND, addresses.migrator, deployer);
  const receiver = await hre.ethers.getContractAt(RECEIVER_KIND, addresses.receiver, deployer);

  if (!sameAddress(await pool.bonusVault(), addresses.bonusVault)) {
    await pools.send("pool.setBonusVault(bonusVault)", deployer, (o) => pool.setBonusVault(addresses.bonusVault, o));
  }
  // The receiver link while the deployer still owns a migrator that carries the transition. A live
  // migrator the timelock owns gets it inside the batch's upgrade instead (timelockOps).
  const linked = await migratorReceiver(addresses.migrator);
  if (linked !== null && linked === hre.ethers.ZeroAddress && sameAddress(await migrator.owner(), deployer.address)) {
    if (await transitionInitialized(addresses.migrator)) {
      await pools.send("migrator.setTransitionReceiver(receiver)", deployer, (o) =>
        migrator.setTransitionReceiver(addresses.receiver, o)
      );
    } else {
      await pools.send("migrator.initializeTransition(receiver)", deployer, (o) =>
        migrator.initializeTransition(addresses.receiver, o)
      );
    }
  }
  for (const [label, contract] of [
    [POOL_KIND, pool],
    [BONUS_KIND, bonusVault],
    [MIGRATOR_KIND, migrator],
    [RECEIVER_KIND, receiver],
  ]) {
    const owner = await contract.owner();
    const pending = await contract.pendingOwner();
    if (sameAddress(owner, timelock)) continue;
    if (sameAddress(pending, timelock)) continue;
    await pools.send(`${label} -> timelock (nomination)`, deployer, (o) => contract.transferOwnership(timelock, o));
  }
}

/**
 * Step 6: the batch, only the calls whose effect is NOT already on chain (a finished run computes
 * an empty batch).
 */
async function timelockOps({
  addresses,
  lpVault,
  timelock,
  vaultImplementation,
  migratorImplementation = null,
  bonusHookGas = DEFAULT_BONUS_HOOK_GAS,
  bonusListenerGas = DEFAULT_BONUS_LISTENER_GAS,
}) {
  const ops = [];
  const owned = [
    [POOL_KIND, addresses.pool],
    [BONUS_KIND, addresses.bonusVault],
    [MIGRATOR_KIND, addresses.migrator],
  ];
  if (addresses.receiver) owned.push([RECEIVER_KIND, addresses.receiver]);
  for (const [kind, address] of owned) {
    const contract = await hre.ethers.getContractAt(kind, address);
    if (!sameAddress(await contract.owner(), timelock) && sameAddress(await contract.pendingOwner(), timelock)) {
      ops.push({ target: address, kind, fn: "acceptOwnership", args: [] });
    }
  }
  // The transition on a LIVE migrator (spec 01 §9.10): one upgrade that runs initializeTransition.
  if (addresses.receiver) {
    const linked = await migratorReceiver(addresses.migrator);
    if (linked === null) {
      if (!migratorImplementation) {
        throw new Error(
          `The StakingMigrator ${addresses.migrator} predates the transition (no transitionReceiver()). Deploy the ` +
            "new implementation first (IMPL_TARGET=StakingMigrator npx hardhat run scripts/deploy-implementation.js) " +
            "and pass it as V3_MIGRATOR_IMPLEMENTATION; the batch upgrades the migrator with initializeTransition."
        );
      }
      const data = new hre.ethers.Interface(MIGRATOR_TRANSITION_ABI).encodeFunctionData("initializeTransition", [
        addresses.receiver,
      ]);
      ops.push({
        target: addresses.migrator,
        kind: MIGRATOR_KIND,
        fn: "upgradeToAndCall",
        args: [migratorImplementation, data],
      });
    } else if (linked === hre.ethers.ZeroAddress) {
      // A zero receiver on a migrator that carries the transition, now owned by the timelock. Never
      // linked (initialized version 1): the reinitializer is unused, so the batch runs it. Unlinked
      // with setTransitionReceiver(0) (version 2): the reinitializer is spent, so the batch relinks.
      const fn = (await transitionInitialized(addresses.migrator)) ? "setTransitionReceiver" : "initializeTransition";
      ops.push({ target: addresses.migrator, kind: MIGRATOR_KIND, fn, args: [addresses.receiver] });
    } else if (!sameAddress(linked, addresses.receiver)) {
      throw new Error(
        `The StakingMigrator ${addresses.migrator} is linked to the receiver ${linked}, not ${addresses.receiver}; ` +
          "replacing it is a deliberate timelock operation (setTransitionReceiver), not part of this deploy"
      );
    }
  }
  // The two links that open the routes, only once the timelock owns everything.
  const pool = await hre.ethers.getContractAt(POOL_KIND, addresses.pool);
  const bonusVault = await hre.ethers.getContractAt(BONUS_KIND, addresses.bonusVault);
  if (!sameAddress(await pool.migrator(), addresses.migrator)) {
    ops.push({ target: addresses.pool, kind: POOL_KIND, fn: "setMigrator", args: [addresses.migrator] });
  }
  if (!sameAddress(await bonusVault.migrator(), addresses.migrator)) {
    ops.push({ target: addresses.bonusVault, kind: BONUS_KIND, fn: "setMigrator", args: [addresses.migrator] });
  }
  const hasListener = await vaultHasListener(lpVault);
  // The Glamsterdam fix (audit notes item 20): a vault without configurable hook gas is upgraded,
  // and the upgrade carries `initializeV2()`, which writes the defaults in the same call.
  let gas = await vaultHookGas(lpVault);
  if (gas === null) {
    if (!vaultImplementation) {
      throw new Error(
        `The LP vault ${lpVault} predates the configurable hook gas (no bonusHookGas()). Deploy the new ` +
          "implementation first (IMPL_TARGET=LPStakingVault npx hardhat run scripts/deploy-implementation.js) " +
          "and pass it as V3_VAULT_IMPLEMENTATION; the batch upgrades the vault before linking."
      );
    }
    ops.push({
      target: lpVault,
      kind: "LPStakingVault",
      fn: "upgradeToAndCall",
      args: [vaultImplementation, INITIALIZE_V2_DATA],
    });
    gas = { escrow: DEFAULT_BONUS_HOOK_GAS, listener: DEFAULT_BONUS_LISTENER_GAS };
  }
  if (gas.escrow !== Number(bonusHookGas) || gas.listener !== Number(bonusListenerGas)) {
    ops.push({
      target: lpVault,
      kind: "LPStakingVault",
      fn: "setBonusHookGas",
      args: [String(bonusHookGas), String(bonusListenerGas)],
    });
  }
  const vault = new hre.ethers.Contract(lpVault, VAULT_ABI, hre.ethers.provider);
  const linked = hasListener && sameAddress(await vault.bonusListener(), addresses.bonusVault);
  const allowed = hasListener && (await vault.isStakeOperator(addresses.migrator));
  if (!linked) {
    ops.push({ target: lpVault, kind: "LPStakingVault", fn: "setBonusListener", args: [addresses.bonusVault] });
  }
  if (!allowed) {
    ops.push({ target: lpVault, kind: "LPStakingVault", fn: "setStakeOperator", args: [addresses.migrator, "true"] });
  }
  return ops;
}

function batchFileContents(ops) {
  return ops.map((op) => ({ target: op.target, fn: op.fn, args: op.args.map((a) => String(a)) }));
}

/**
 * The whole run, callable in-process (the fork suite does). Returns the three addresses and the
 * timelock batch, or `null` for the batch when nothing is left for the timelock to do.
 */
async function deployStakingV3({ config, deployer, batchFile = null }) {
  const chainId = await pools.chainId();
  await checkMarket(config);

  const deployed = await deployContracts({ chainId, deployer, config });
  const addresses = {
    pool: deployed.pool.address,
    bonusVault: deployed.bonusVault.address,
    migrator: deployed.migrator.address,
    receiver: deployed.receiver.address,
  };
  await wireDirect({ deployer, addresses, timelock: config.timelock });

  const ops = await timelockOps({
    addresses,
    lpVault: config.lpVault,
    timelock: config.timelock,
    vaultImplementation: config.vaultImplementation,
    migratorImplementation: config.migratorImplementation,
    bonusHookGas: config.bonusHookGas,
    bonusListenerGas: config.bonusListenerGas,
  });
  const batch = ops.length > 0 ? lpTimelock.buildBatch(ops, "staking-v3") : null;
  if (batch && batchFile) {
    fs.writeFileSync(batchFile, JSON.stringify(batchFileContents(ops), null, 2) + "\n");
  }
  return { addresses, ops, batch, batchFile: batch ? batchFile : null };
}

async function main() {
  const chainId = await pools.chainId();
  const deployer = await pools.getSigner();
  const config = readConfig(chainId);
  const now = (await hre.ethers.provider.getBlock("latest")).timestamp;
  if (config.endEpoch <= now) throw new Error(`V3_END_EPOCH (${config.endEpoch}) is already in the past`);
  // A recorded staking contract is checked BEFORE anything is printed, so this run's reward token,
  // penalty receiver, dates, signer and target are never shown as if they applied to a contract it would reuse.
  const recordedPoolAddress = pools.registryAddress(chainId, POOL_KIND);
  if (recordedPoolAddress) await checkRecordedPool(hre.ethers.getAddress(recordedPoolAddress), config);

  console.log("Deploying the staking v3 campaign...");
  console.log(`Network:            chain ${chainId}`);
  console.log(`Deployer:           ${deployer.address}`);
  console.log(`$ASSET / USDC:      ${config.asset} / ${config.usdc}`);
  console.log(`LP vault:           ${config.lpVault}`);
  console.log(`Timelock (owner):   ${config.timelock}`);
  console.log(`Activation:         ${config.activationEpoch} (${pools.epochToIso(config.activationEpoch)})`);
  console.log(`End (bonus unlock): ${config.endEpoch} (${pools.epochToIso(config.endEpoch)})`);
  console.log(`Stake signer:       ${config.stakeSigner}`);
  console.log(`Reward token:       ${config.rewardToken} (the reward pool goes in after the batch, through the timelock)`);
  console.log(`Penalty receiver:   ${config.penaltyReceiver}`);
  console.log(`Reward target:      ${config.rewardTarget} whole tokens (no USDC is paid before the pool holds it)`);
  console.log(`Migrator signer:    ${config.migratorSigner}`);
  console.log(`Swap guard:         ${config.twapWindow} s / ${config.maxDeviationTicks} ticks`);
  console.log(`Valuation window:   ${config.valuationWindow} s`);
  console.log(`Deliverer:          ${config.deliverer} (V3_TRANSITION_DELIVERER; zero = no service)`);
  if (config.migratorImplementation) {
    console.log(`Migrator upgrade:   ${config.migratorImplementation} (upgradeToAndCall with initializeTransition)`);
  }
  console.log(`Hook gas:           escrow ${config.bonusHookGas} / listener ${config.bonusListenerGas} (LP_BONUS_HOOK_GAS / LP_BONUS_LISTENER_GAS)`);
  if (config.vaultImplementation) {
    console.log(`Vault upgrade to:   ${config.vaultImplementation} (upgradeToAndCall with initializeV2())`);
  }

  pools.requireConfirmation(chainId, "deploy the staking v3 campaign");

  const batchFile =
    process.env.V3_BATCH_FILE || path.join(os.tmpdir(), `staking-v3-batch-${chainId}-${Date.now()}.json`);
  const { addresses, batch } = await deployStakingV3({ config, deployer, batchFile });

  console.log("\n── Addresses ──");
  console.log(`WeightedStakingPoolV3: ${addresses.pool}`);
  console.log(`V3BonusVault:          ${addresses.bonusVault}`);
  console.log(`StakingMigrator:       ${addresses.migrator}`);
  console.log(`TransitionReceiver:    ${addresses.receiver}`);

  if (batch) {
    console.log(`\n── The timelock batch (${batch.calls.length} calls, id ${batch.id}) ──`);
    for (const call of batch.calls) console.log(`  ${lpTimelock.describeCall(call)}`);
    console.log(`\nThe same batch, as a file lp-timelock.js reads: ${batchFile}`);
    console.log(
      `  TIMELOCK_ACTION=schedule-batch TIMELOCK_BATCH=${batchFile} TIMELOCK_SALT_TAG=staking-v3 \\\n` +
        `    npx hardhat run scripts/lp-timelock.js --network ${hre.network.name}\n` +
        `  TIMELOCK_ACTION=execute-batch  TIMELOCK_BATCH=${batchFile} TIMELOCK_SALT_TAG=staking-v3 \\\n` +
        `    npx hardhat run scripts/lp-timelock.js --network ${hre.network.name}`
    );
  } else {
    console.log("\nNothing is left for the timelock: every link is already on chain.");
  }

  console.log(
    "\n── After the batch executes (the operator, no delay) ──\n" +
      `  1. fund the bonus vault with $ASSET before the end: V3BonusVault(${addresses.bonusVault}).fund(amount)\n` +
      `  2. once the pool has the liquidity routes 1 and 2 need: StakingMigrator(${addresses.migrator}).unpauseCompound()\n` +
      "     (the LP vault's operator; route 3 is open from the batch onwards)\n" +
      "  2b. the USDC reward pool, through the timelock (the pool's owner): V3_POOL=" + addresses.pool + " \\\n" +
      "     V3_REWARD_AMOUNT=<whole tokens, e.g. 82500> npx hardhat run scripts/v3-add-rewards-batch.js, then schedule and execute the batch\n" +
      "  3. for every BonusListenerFailed(tokenId) the LP vault emits, the backend raises the alert\n" +
      "     lp.vault.bonus_listener_failed; the operator (or anyone) then sends, from any wallet,\n" +
      `     V3BonusVault(${addresses.bonusVault}).reconcileLp(tokenId) (before or after the unlock)`
  );
}

module.exports = {
  POOL_KIND,
  BONUS_KIND,
  MIGRATOR_KIND,
  RECEIVER_KIND,
  readConfig,
  recordedProxy,
  checkRecordedPool,
  checkMarket,
  deployContracts,
  deployReceiver,
  migratorReceiver,
  transitionInitialized,
  wireDirect,
  timelockOps,
  deployStakingV3,
};

if (require.main === module) {
  main().catch((error) => {
    console.error(error.message || error);
    process.exitCode = 1;
  });
}
