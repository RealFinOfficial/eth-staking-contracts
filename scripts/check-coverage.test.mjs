// Fixture harness for the coverage gate.
//
// The checker is run as a SUBPROCESS, exactly the way `npm run coverage:forge:check` and CI
// run it, against synthetic lcov files in an OS temp dir. What is tested is therefore the
// contract CI depends on — argv + env in, exit code + stderr out — and not some inner function
// CI never calls. Node builtins only: no network, no forge, no fixtures on disk.
//
//     node --test scripts/check-coverage.test.mjs

import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {spawnSync} from "node:child_process";
import {fileURLToPath} from "node:url";

import {PINNED_BASIS, PER_FILE_FLOORS} from "./check-coverage.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const CHECKER = path.join(HERE, "check-coverage.mjs");
const GOOD_ENV = {LP_COVERAGE_BASIS: PINNED_BASIS};

// ── lcov fixture builder ────────────────────────────────────────────────────────────────────

/**
 * One lcov record with exactly the requested ratios.
 * `lines: [hit, found]`, `branches: [hit, found]`.
 *
 * The `LF` / `LH` / `BRF` / `BRH` summary lines are deliberately written WRONG (a perfect
 * score) so that any test which passes proves the checker recomputed from the raw records.
 */
const record = (file, {lines: [lineHit, lineFound], branches: [branchHit, branchFound]}) => {
  const out = ["TN:", `SF:${file}`];
  for (let i = 0; i < lineFound; i++) out.push(`DA:${i + 1},${i < lineHit ? 7 : 0}`);
  for (let i = 0; i < branchFound; i++) out.push(`BRDA:${i + 1},0,${i},${i < branchHit ? 3 : "-"}`);
  out.push(`BRF:${branchFound}`, `BRH:${branchFound}`, `LF:${lineFound}`, `LH:${lineFound}`, "end_of_record");
  return out.join("\n");
};

/** Every in-scope file exactly at its pinned floor — the shape a clean run produces. */
const cleanRecords = () => {
  const out = {};
  for (const [file, floors] of Object.entries(PER_FILE_FLOORS)) {
    out[file] = {
      lines: [floors.lines.minHit, floors.lines.found],
      branches: [floors.branches.minHit, floors.branches.found],
    };
  }
  // Out of scope, and deliberately terrible: the gate must not look at it at all.
  out["contracts/lp-staking/mocks/MockUniswapV3Pool.sol"] = {lines: [1, 100], branches: [0, 20]};
  return out;
};

const buildLcov = (overrides = {}, {drop = []} = {}) => {
  const merged = {...cleanRecords(), ...overrides};
  for (const key of drop) delete merged[key];
  return Object.entries(merged)
    .map(([file, spec]) => record(file, spec))
    .join("\n");
};

// ── harness ─────────────────────────────────────────────────────────────────────────────────

const runChecker = (lcovText, {env = GOOD_ENV, args = null} = {}) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "lp-covgate-"));
  try {
    let argv = args;
    if (argv === null) {
      const lcovPath = path.join(dir, "lcov.info");
      fs.writeFileSync(lcovPath, lcovText, "utf8");
      argv = [lcovPath];
    }
    const result = spawnSync(process.execPath, [CHECKER, ...argv], {
      encoding: "utf8",
      env: {PATH: process.env.PATH, ...env},
    });
    return {code: result.status, stdout: result.stdout, stderr: result.stderr};
  } finally {
    fs.rmSync(dir, {recursive: true, force: true});
  }
};

// ── the happy path ──────────────────────────────────────────────────────────────────────────

test("a run exactly at every pinned floor passes", () => {
  const {code, stdout} = runChecker(buildLcov());
  assert.equal(code, 0, stdout);
  assert.match(stdout, /coverage gate PASSED/);
});

test("coverage above the floor passes, and the wrong LF/LH summary lines are ignored", () => {
  // One more line covered than the floor demands, on the file with the widest gap. The numbers are
  // read from the pins: written out by hand they stayed at 49 branches (2026-11-09) while the vault
  // was re-pinned to 45 and then 48, and the gate rightly answered "a moved denominator".
  const vault = PER_FILE_FLOORS["contracts/lp-staking/LPStakingVault.sol"];
  const lcov = buildLcov({
    "contracts/lp-staking/LPStakingVault.sol": {
      lines: [vault.lines.minHit + 1, vault.lines.found],
      branches: [vault.branches.minHit, vault.branches.found],
    },
  });
  assert.equal(runChecker(lcov).code, 0);
});

// ── floors ──────────────────────────────────────────────────────────────────────────────────

test("one newly uncovered line fails the gate and names the file", () => {
  const lcov = buildLcov({
    "contracts/lp-staking/TokenOverture.sol": {lines: [21, 26], branches: [2, 2]},
  });
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /TokenOverture\.sol: lines coverage 80\.77% \(21\/26\)/);
  assert.match(stderr, /below the floor 84\.62% \(22\/26\)/);
});

test("one newly uncovered branch fails the gate — every branch floor is the ceiling", () => {
  const lcov = buildLcov({
    "contracts/lp-staking/RewardsDistributor.sol": {lines: [138, 141], branches: [21, 22]},
  });
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /RewardsDistributor\.sol: branches coverage 95\.45% \(21\/22\)/);
});

// The adapter is the one in-scope file with NOTHING uncovered, so its line floor is also its
// ceiling: a line that arrives uncovered has to fail, exactly the way a branch does.
test("the adapter's line floor is its ceiling — one uncovered line fails", () => {
  const lcov = buildLcov({
    "contracts/lp-staking/ApeBondPositionAdapter.sol": {lines: [188, 189], branches: [43, 43]},
  });
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /ApeBondPositionAdapter\.sol: lines coverage 99\.47% \(188\/189\)/);
  assert.match(stderr, /below the floor 100\.00% \(189\/189\)/);
});

test("all violations are reported, not just the first", () => {
  const lcov = buildLcov({
    "contracts/lp-staking/TokenOverture.sol": {lines: [21, 26], branches: [1, 2]},
    "contracts/lp-staking/LPZapper.sol": {lines: [94, 102], branches: [20, 20]},
  });
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /3 violation\(s\)/);
});

// ── the measurement basis ───────────────────────────────────────────────────────────────────

test("a moved denominator fails instead of being graded against the old bar", () => {
  const lcov = buildLcov({
    "contracts/lp-staking/LPZapper.sol": {lines: [103, 103], branches: [20, 20]},
  });
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /LPZapper\.sol: lines denominator moved — the run measured 103 where the pinned basis has 102/);
});

test("a file that vanished from the report fails instead of skipping its floor", () => {
  const lcov = buildLcov({}, {drop: ["contracts/lp-staking/libraries/TwapGuard.sol"]});
  const {code, stderr} = runChecker(lcov);
  assert.equal(code, 1);
  assert.match(stderr, /missing: contracts\/lp-staking\/libraries\/TwapGuard\.sol has no lcov record/);
});

test("an unset basis is refused before any number is looked at", () => {
  const {code, stderr} = runChecker(buildLcov(), {env: {}});
  assert.equal(code, 1);
  assert.match(stderr, /LP_COVERAGE_BASIS is not set/);
});

test("a basis the floors were not measured under is refused", () => {
  const {code, stderr} = runChecker(buildLcov(), {env: {LP_COVERAGE_BASIS: "forge-1.7-no-ir-minimum"}});
  assert.equal(code, 1);
  assert.match(stderr, /not comparable/);
});

test("--config-check grades the basis alone, with no lcov on disk", () => {
  const good = runChecker(null, {args: ["--config-check"]});
  assert.equal(good.code, 0);
  assert.match(good.stdout, /coverage config OK/);

  const bad = runChecker(null, {env: {}, args: ["--config-check"]});
  assert.equal(bad.code, 1);
});

// ── operator errors ─────────────────────────────────────────────────────────────────────────

test("a missing lcov file fails with the command that produces one", () => {
  const {code, stderr} = runChecker(null, {args: [path.join(os.tmpdir(), "definitely-not-here.info")]});
  assert.equal(code, 1);
  assert.match(stderr, /npm run coverage:forge:check/);
});
