/**
 * Shared constants for the local-fork integration suite.
 *
 * Everything here is a fact about the environment the suite builds: the mainnet
 * addresses the fork inherits, the pinned block, the Hardhat test mnemonic the spawned
 * node hands out, and the scenario's own parameters.
 *
 * The minimal ABI fragments below are the same ones test/lp-staking/fork/LPStakingFork.test.js
 * declares (L159–197). Keep the two in sync — they describe the same real contracts.
 * The repo's own LP-staking contracts are NOT listed here: their ABIs are read from the
 * compiled artifacts at runtime, so a Solidity change can never drift past this file.
 */

// ─────────────────────────── Mainnet addresses (inherited by the fork) ───────────────────────────

/** Uniswap V3 core and periphery, in canonical EIP-55 checksummed form. */
const FACTORY_ADDR = "0x1F98431c8aD98523631AE4a59f267346ea31F984";
const NPM_ADDR = "0xC36442b4a4522E871399CD717aBDD847Ab11FE88";
const ROUTER_ADDR = "0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45";

/** Deployed at the same address on every chain; the indexer's RPC client relies on it. */
const MULTICALL3_ADDR = "0xcA11bde05977b3631167028862bE2a173976CA11";

/**
 * The real REAL/USDC 0.30% pool and its two tokens. This suite never trades on it — it
 * reads the pool's immutables as proof that the fork really serves archive state at
 * {@link PINNED_BLOCK}, which a fresh mock pool cannot demonstrate.
 */
const REAL_POOL_ADDR = "0xe76532bae172876B6c7170Ce02309715502c360B";
const REAL_ASSET_ADDR = "0x99E980265Bf36516C442be982df1772a6cCb3233";
const REAL_USDC_ADDR = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48";

/** Pinned so every run sees the same Uniswap deployment and the same base fee. */
const PINNED_BLOCK = 25750000;

/** What `hardhat node` reports for itself, regardless of the chain it forks. */
const LOCAL_CHAIN_ID = 31337n;

// ─────────────────────────── Accounts ───────────────────────────

/** Hardhat's built-in development mnemonic; the spawned node unlocks these accounts. */
const MNEMONIC = "test test test test test test test test test test test junk";
const DERIVATION_PREFIX = "m/44'/60'/0'/0";

/**
 * Role -> account index. The deploy scripts run as child processes and take account 0 as
 * their signer (`pools.getSigner()` returns `getSigners()[0]`), so `deployer` must be 0.
 */
const ROLES = {
  deployer: 0,
  alice: 1,
  bob: 2,
  carol: 3,
  dave: 4,
  backOffice: 5, // LP_SIGNER — the voucher signer, a hot backend key
  multisig: 6, // LP_MULTISIG — the timelock's only proposer, executor and canceller
  signer2: 7, // rotation target for setSigner / setMinter
  // The 2026-09-09 role split, kept on three DIFFERENT keys here: the deploy script refuses
  // to run with `guardian == operator`, and collapsing either onto the multisig is the
  // test-stack shortcut the script warns about. The fork suites deploy the production shape.
  guardian: 8, // LP_GUARDIAN — the hot pause key: the three pause switches and nothing else
  operator: 9, // LP_OPERATOR — operator of all five proxies, mints through mintRewardToken, funds the distributor
  // Index 10 is unused on purpose: it was the ApeBond purchase signer, which the 2026-10-05
  // refactor removed with the signature (B.3 decision document). The SoulZap seat keeps 11.
  soulZapCaller: 11, // stands in for the SoulZap router that calls depositFor
};

// ─────────────────────────── Pool and stack parameters ───────────────────────────

const FEE = 3000;
const TICK_SPACING = 60;

/** Starting price of the fresh pool, in tUSDC per tASSET. */
const PRICE_USDC_PER_ASSET_NUM = 1n;
const PRICE_USDC_PER_ASSET_DEN = 2n;

const ASSET_DECIMALS = 18n;
const USDC_DECIMALS = 6n;

/** The Overture token's launch branding (LP_OVERTURE_NAME / LP_OVERTURE_SYMBOL defaults). */
const OVERTURE_NAME = "Overture";
const OVERTURE_SYMBOL = "OVTR";

const ASSET_NAME = "Test ASSET";
const ASSET_SYMBOL = "tASSET";
const USDC_NAME = "Test USDC";
const USDC_SYMBOL = "tUSDC";
/** OpenZeppelin 5.x ERC20Permit always uses domain version "1". */
const ERC2612_VERSION = "1";

/** EIP-712 domain of the real Uniswap V3 position manager's ERC-721 permit. */
const NFT_PERMIT_NAME = "Uniswap V3 Positions NFT-V1";
const NFT_PERMIT_VERSION = "1";

const TWAP_WINDOW = 300; // TwapGuard.MIN_TWAP_WINDOW — shortest legal window
/** What the scenario hands the deploy script, in bps — the script's human-facing knob. */
const MAX_DEVIATION_BPS = 1000;
/** What the script converts that into and the contract stores: floor(ln 1.10 / ln 1.0001). */
const MAX_DEVIATION_TICKS = 953;
/** Retuned by A19/A20 from the multisig. */
const RETUNED_TWAP_WINDOW = 400;
/** `setTwapParams` takes ticks directly — no conversion on this path. */
const RETUNED_MAX_DEVIATION_TICKS = 400;

// The on-chain rule (OracleHistory, one second per slot since 2026-11-20) is window + 1: the
// 300 s window needs 301, the retuned 400 s window needs 401, and `BonusEscrow` needs 1,801 for its
// constant 1,800 s (28 Dec 2026), so the suites grow to 1,801.
const OBSERVATION_CARDINALITY = 1801;
// Growing costs about 67,000 gas per new slot on the fork nodes (measured: 300 slots estimated at
// 20.1 million gas) and one transaction may use at most 16,777,216 gas (EIP-7825), so the suites
// grow in steps of 150 slots (about 10 million gas, 12 million with the send margin).
const ORACLE_GROW_STEP = 150;

/** The sizes the growth steps through, from `from` slots to `to`: e.g. 1 -> 401 is [151, 301, 401]. */
function oracleGrowthSizes(from, to) {
  const sizes = [];
  for (let next = from; next < to; ) {
    next = Math.min(next + ORACLE_GROW_STEP, to);
    sizes.push(next);
  }
  return sizes;
}

/**
 * The timelock's `minDelay` for the fork suites, in seconds.
 *
 * Mainnet runs 48 h and Sepolia test stack #5 runs 300 s; a fork run wants the flow, not the
 * wait. 60 s is short enough that `evm_increaseTime(61)` between schedule and execute costs
 * nothing, and long enough that the two are genuinely different blocks with a real ready-at
 * between them. It must stay well below the TWAP window's warm-up history, which the same
 * clock consumes.
 */
const TIMELOCK_MIN_DELAY = 60;

const ASSET = (n) => BigInt(n) * 10n ** ASSET_DECIMALS;
const USDC = (n) => BigInt(n) * 10n ** USDC_DECIMALS;
const TOKENS = (n) => BigInt(n) * 10n ** 18n; // $OVTR, 18 decimals like ASSET

/** Mock supplies. Everything the scenario spends comes out of the deployer's balance. */
const ASSET_SUPPLY = 10n ** 25n; // 10,000,000 tASSET
const USDC_SUPPLY = 10n ** 13n; // 10,000,000 tUSDC

/** Handed to alice/bob/carol/dave before the scenario starts. */
const USER_ASSET = ASSET(100_000);
const USER_USDC = USDC(50_000);

/** Deployer's seed position: wide enough that every scenario swap stays in range. */
const SEED_HALF_WIDTH_TICKS = 6000;
const SEED_ASSET = 10n ** 24n; // 1,000,000 tASSET
const SEED_USDC = 5n * 10n ** 11n; // 500,000 tUSDC — the same value at 0.50

/** Oracle warm-up: 8 round trips, 120 s apart, is 1,920 s of history for the escrow's 1,800 s window. */
const WARMUP_ROUNDS = 8;
const WARMUP_STEP_SECONDS = 120;
const WARMUP_SWAP_USDC = USDC(1_000);

/** A9's fee generator. Bigger than the warm-up so the fees are visible, still in range. */
const FEE_ROUNDS = 3;
const FEE_SWAP_USDC = USDC(2_000);
const FEE_STEP_SECONDS = 30;

// ─────────────────────────── Emission schedule (LPEpochRegistry) ───────────────────────────
// The registry's own constants, re-declared so a change to the contract fails a suite.
const REGISTRY_INTERVAL = 900; // LPEpochRegistry.INTERVAL — every bound sits on this grid
const REGISTRY_SCHEDULE_MARGIN = 1800; // LPEpochRegistry.SCHEDULE_MARGIN — 30 minutes
/** Epoch length decided for the program (Brandon, 1 Oct): 7 days. */
const EPOCH_LENGTH = 7 * 24 * 3600;
const EPOCH_ONE = 1n;
const EPOCH_TWO = 2n;
/** Suite quantities only. On mainnet, epoch 1 is a test epoch (LP_EPOCH1_*: 50 $OVTR, 30 $ASSET) and the first production epoch carries 7,500 $OVTR and 3,000 $ASSET (Brandon). */
const EPOCH_ONE_OVTR = TOKENS(1_000_000);
const EPOCH_ONE_ASSET = ASSET(3_000);
const EPOCH_TWO_OVTR = TOKENS(500_000);
const EPOCH_TWO_ASSET = ASSET(3_000);
/** What the operator funds the distributor with in the suites (LP_FUND_* in production). */
const FUND_OVTR = TOKENS(2_000_000);
const FUND_ASSET = ASSET(10_000);

/** keccak256 of the one voucher type, for every reward token. */
const REWARD_CLAIM_TYPE =
  "RewardClaim(address token,address user,uint256 cumulativeAmount,uint256 deadline)";
const REWARD_CLAIM_TYPEHASH =
  "0x746a03cb3aaddb17f8408279b7ff5133a65d78143d19fbd50c05d05bca850c63";

/** ERC-1967 slots: keccak256("eip1967.proxy.implementation") - 1 and keccak256("eip1967.proxy.admin") - 1. */
const ERC1967_IMPLEMENTATION_SLOT =
  "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";
const ERC1967_ADMIN_SLOT = "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103";

// SAMPLE campaign terms, not committed ones (B.3 decision document, open item O5). Since the
// 2026-10-05 refactor the CONTRACT computes the bonus: the value of the position at the vault's
// TWAP, times the campaign's rate, zero below the campaign's minimum. Nothing here is a bonus
// amount; the suites compute the expected one from the position they mint.

/** The campaign id the suites configure: keccak256("apebond.campaign.sample"). */
const APEBOND_CAMPAIGN_ID = "0x68cdced4b49b09e6fb2059b60ff9780812ba8894ce84abff81fe6cd57d00262d";
/** The campaign's rate, in basis points of the position's value: 10 %. */
const APEBOND_BONUS_BPS = 1_000n;
/** Below this computed bonus a purchase is staked without one (D6): 1 ASSET. */
const APEBOND_MIN_BONUS = ASSET(1);
/** The campaign's funding of the escrow. Deliberately more than one bonus, so a surplus exists. */
const APEBOND_ESCROW_FUNDING = ASSET(1_000);
/**
 * The cliff every bonus is locked behind on the test stacks: 300 seconds from the purchase.
 * Production is TBD with ApeBond (open item O5). Full cliff, no vesting — the position is an
 * NFT and cannot be split into time-released parts (vikinatora, 2026-09-15).
 */
const APEBOND_CLIFF_SECONDS = 300;
/**
 * The adapter's immutable cliff floor on the test stacks (audit C-14): `setCampaign` refuses a
 * shorter cliff, so the 300 s campaign above sits exactly on it. The scripts read it from
 * LP_APEBOND_MIN_CLIFF_SECONDS, default one day, and refuse less than one day on mainnet.
 */
const APEBOND_MIN_CLIFF_SECONDS = 300;
/** Half-width of the campaign's range around the pool's tick, in ticks. Deposits match it exactly. */
const APEBOND_HALF_WIDTH_TICKS = 1200;
/** The position the SoulZap caller mints for the buyer, in the same shape mintFor takes. */
const APEBOND_MINT_ASSET = ASSET(4_000);
const APEBOND_MINT_USDC = USDC(2_000);

const FAR_DEADLINE = 10n ** 12n;
const MAX_UINT128 = (1n << 128n) - 1n;
const ZERO_ADDRESS = "0x0000000000000000000000000000000000000000";

// ─────────────────────────── Minimal ABIs ───────────────────────────
// Keep in sync with test/lp-staking/fork/LPStakingFork.test.js L159–197 — same contracts.

const ERC20_ABI = [
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function totalSupply() view returns (uint256)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function transfer(address,uint256) returns (bool)",
  "function nonces(address) view returns (uint256)",
  "function DOMAIN_SEPARATOR() view returns (bytes32)",
  "function permit(address owner,address spender,uint256 value,uint256 deadline,uint8 v,bytes32 r,bytes32 s)",
  "event Transfer(address indexed from,address indexed to,uint256 value)",
  "event Approval(address indexed owner,address indexed spender,uint256 value)",
];

const POOL_ABI = [
  "function token0() view returns (address)",
  "function token1() view returns (address)",
  "function fee() view returns (uint24)",
  "function tickSpacing() view returns (int24)",
  "function liquidity() view returns (uint128)",
  "function slot0() view returns (uint160 sqrtPriceX96,int24 tick,uint16 observationIndex,uint16 observationCardinality,uint16 observationCardinalityNext,uint8 feeProtocol,bool unlocked)",
  "function observe(uint32[] secondsAgos) view returns (int56[] tickCumulatives,uint160[] secondsPerLiquidityCumulativeX128s)",
  "function increaseObservationCardinalityNext(uint16)",
  "event Initialize(uint160 sqrtPriceX96,int24 tick)",
  "event Swap(address indexed sender,address indexed recipient,int256 amount0,int256 amount1,uint160 sqrtPriceX96,uint128 liquidity,int24 tick)",
  "event Mint(address sender,address indexed owner,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount,uint256 amount0,uint256 amount1)",
  "event Burn(address indexed owner,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount,uint256 amount0,uint256 amount1)",
  "event Collect(address indexed owner,address recipient,int24 indexed tickLower,int24 indexed tickUpper,uint128 amount0,uint128 amount1)",
  "event IncreaseObservationCardinalityNext(uint16 observationCardinalityNextOld,uint16 observationCardinalityNextNew)",
];

const FACTORY_ABI = [
  "function getPool(address,address,uint24) view returns (address)",
  "function owner() view returns (address)",
  "event PoolCreated(address indexed token0,address indexed token1,uint24 indexed fee,int24 tickSpacing,address pool)",
];

const NPM_ABI = [
  "function positions(uint256) view returns (uint96 nonce,address operator,address token0,address token1,uint24 fee,int24 tickLower,int24 tickUpper,uint128 liquidity,uint256 feeGrowthInside0LastX128,uint256 feeGrowthInside1LastX128,uint128 tokensOwed0,uint128 tokensOwed1)",
  "function mint((address token0,address token1,uint24 fee,int24 tickLower,int24 tickUpper,uint256 amount0Desired,uint256 amount1Desired,uint256 amount0Min,uint256 amount1Min,address recipient,uint256 deadline)) payable returns (uint256 tokenId,uint128 liquidity,uint256 amount0,uint256 amount1)",
  "function decreaseLiquidity((uint256 tokenId,uint128 liquidity,uint256 amount0Min,uint256 amount1Min,uint256 deadline)) payable returns (uint256 amount0,uint256 amount1)",
  "function collect((uint256 tokenId,address recipient,uint128 amount0Max,uint128 amount1Max)) payable returns (uint256 amount0,uint256 amount1)",
  "function ownerOf(uint256) view returns (address)",
  "function getApproved(uint256) view returns (address)",
  "function approve(address,uint256)",
  "function transferFrom(address,address,uint256)",
  "function DOMAIN_SEPARATOR() view returns (bytes32)",
  "function createAndInitializePoolIfNecessary(address,address,uint24,uint160) payable returns (address)",
  "event Transfer(address indexed from,address indexed to,uint256 indexed tokenId)",
];

const ROUTER_ABI = [
  "function exactInputSingle((address tokenIn,address tokenOut,uint24 fee,address recipient,uint256 amountIn,uint256 amountOutMinimum,uint160 sqrtPriceLimitX96)) payable returns (uint256 amountOut)",
];

module.exports = {
  FACTORY_ADDR,
  NPM_ADDR,
  ROUTER_ADDR,
  MULTICALL3_ADDR,
  REAL_POOL_ADDR,
  REAL_ASSET_ADDR,
  REAL_USDC_ADDR,
  PINNED_BLOCK,
  LOCAL_CHAIN_ID,
  MNEMONIC,
  DERIVATION_PREFIX,
  ROLES,
  FEE,
  TICK_SPACING,
  PRICE_USDC_PER_ASSET_NUM,
  PRICE_USDC_PER_ASSET_DEN,
  ASSET_DECIMALS,
  USDC_DECIMALS,
  OVERTURE_NAME,
  OVERTURE_SYMBOL,
  ASSET_NAME,
  ASSET_SYMBOL,
  USDC_NAME,
  USDC_SYMBOL,
  ERC2612_VERSION,
  NFT_PERMIT_NAME,
  NFT_PERMIT_VERSION,
  TWAP_WINDOW,
  MAX_DEVIATION_BPS,
  MAX_DEVIATION_TICKS,
  RETUNED_TWAP_WINDOW,
  RETUNED_MAX_DEVIATION_TICKS,
  OBSERVATION_CARDINALITY,
  ORACLE_GROW_STEP,
  oracleGrowthSizes,
  TIMELOCK_MIN_DELAY,
  ASSET,
  USDC,
  TOKENS,
  ASSET_SUPPLY,
  USDC_SUPPLY,
  USER_ASSET,
  USER_USDC,
  SEED_HALF_WIDTH_TICKS,
  SEED_ASSET,
  SEED_USDC,
  WARMUP_ROUNDS,
  WARMUP_STEP_SECONDS,
  WARMUP_SWAP_USDC,
  FEE_ROUNDS,
  FEE_SWAP_USDC,
  FEE_STEP_SECONDS,
  REGISTRY_INTERVAL,
  REGISTRY_SCHEDULE_MARGIN,
  EPOCH_LENGTH,
  EPOCH_ONE,
  EPOCH_TWO,
  EPOCH_ONE_OVTR,
  EPOCH_ONE_ASSET,
  EPOCH_TWO_OVTR,
  EPOCH_TWO_ASSET,
  FUND_OVTR,
  FUND_ASSET,
  REWARD_CLAIM_TYPE,
  REWARD_CLAIM_TYPEHASH,
  ERC1967_IMPLEMENTATION_SLOT,
  ERC1967_ADMIN_SLOT,
  APEBOND_CAMPAIGN_ID,
  APEBOND_BONUS_BPS,
  APEBOND_MIN_BONUS,
  APEBOND_ESCROW_FUNDING,
  APEBOND_CLIFF_SECONDS,
  APEBOND_MIN_CLIFF_SECONDS,
  APEBOND_HALF_WIDTH_TICKS,
  APEBOND_MINT_ASSET,
  APEBOND_MINT_USDC,
  FAR_DEADLINE,
  MAX_UINT128,
  ZERO_ADDRESS,
  ERC20_ABI,
  POOL_ABI,
  FACTORY_ABI,
  NPM_ABI,
  ROUTER_ABI,
};
