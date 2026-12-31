const { expect } = require("chai");
const { deployOrderedPair } = require("./helpers/tokenOrder");
const { ethers, upgrades } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-toolbox/network-helpers");

const lpTimelock = require("../../scripts/lp-timelock");
const { UUPS_UNSAFE_ALLOW } = require("../../scripts/deploy-implementation");

/**
 * The BATCH half of `scripts/lp-timelock.js`, run against a real `LPTimelock` this suite
 * deploys itself.
 *
 * A batch exists for one reason, and this suite is built around it: activating the ApeBond
 * route on a LIVE vault proxy is `upgradeToAndCall(newImplementation, 0x)` followed by
 * `setStakeOperator(adapter, true)`, and the second call DOES NOT EXIST on the implementation
 * the proxy runs before the first one. As two separate timelock operations the second would
 * be scheduled against code without that function and would revert after the whole delay. As
 * one batch the timelock runs both in order, in one transaction, all or nothing.
 *
 * What is measured here:
 *
 *   - the id `buildBatch` computes off-chain is the id the deployed contract computes, so an
 *     operator can quote it before any transaction exists and a third party can recompute it;
 *   - the derived salt is the documented one, is stable across calls, and moves when the tag,
 *     a payload, a target or the ORDER of the calls moves;
 *   - an empty batch, a function outside `OWNER_TIER` and a function aimed at the wrong kind
 *     are refused by the builder rather than after the delay;
 *   - the full round trip on a real timelock: schedule, premature execute reverts, execute
 *     after `minDelay` and BOTH calls took effect;
 *   - the calldata `encodeScheduleBatch` / `encodeExecuteBatch` hand a Safe decodes back to
 *     the same arguments, and really drives the timelock when sent as raw calldata.
 *
 * `LPStakingVaultV2Mock` is the "next revision" here, the same mock the upgrade tests in
 * LPStakingVault.test.js and DeployImplementation.test.js use: one Solidity source cannot be
 * compiled at two revisions in one run, so a genuinely different implementation has to be a
 * different contract. It declares a `reinitializer(2)` and no `initializer` of its own, which
 * is what `missing-initializer` allows.
 */
describe("lp-timelock.js — batches", function () {
  let deployer, multisig, guardian, operatorSafe, adapter, other;
  let timelock, timelockAddr;
  let vault, vaultAddr, v2Implementation, v1Implementation;
  let pool, poolAddr, nfpm, nfpmAddr, router, routerAddr;
  let token0Addr, token1Addr;

  const FEE = 3000;
  const TWAP_WINDOW = 600;
  const MAX_DEVIATION_TICKS = 500;
  const MIN_DELAY = 60n;

  /// The V2 mock upgrades an ALREADY-initialized proxy, so it declares no `initializer`.
  const V2_UNSAFE_ALLOW = [...UUPS_UNSAFE_ALLOW, "missing-initializer"];

  /// The batch this whole file is about: upgrade the vault, then allowlist the adapter on the
  /// implementation that upgrade just installed.
  function activationBatch(tag = "") {
    return lpTimelock.buildBatch(
      [
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
        { target: vaultAddr, fn: "setStakeOperator", args: [adapter.address, "true"] },
      ],
      tag
    );
  }

  const send = (name, batch, ...tail) =>
    timelock
      .connect(multisig)
      [name](batch.targets, batch.values, batch.payloads, batch.predecessor, batch.salt, ...tail);

  beforeEach(async function () {
    [deployer, multisig, guardian, operatorSafe, adapter, other] = await ethers.getSigners();

    const Token = await ethers.getContractFactory("MockERC20Decimals");
    // The pair sorts in the order LP_TOKEN_ORDER names (helpers/tokenOrder.js).
    const { usdc, asset } = await deployOrderedPair(
      () => Token.deploy("Asset", "ASSET", 1_000_000n * 10n ** 18n, 18),
      () => Token.deploy("USD Coin", "USDC", 1_000_000n * 10n ** 6n, 6)
    );

    // Uniswap sorts the pair ascending by address; the vault only ever sees the sorted pair.
    const sorted =
      (await usdc.getAddress()).toLowerCase() < (await asset.getAddress()).toLowerCase()
        ? [usdc, asset]
        : [asset, usdc];
    token0Addr = await sorted[0].getAddress();
    token1Addr = await sorted[1].getAddress();

    const Pool = await ethers.getContractFactory("MockUniswapV3Pool");
    pool = await Pool.deploy(token0Addr, token1Addr, FEE);
    poolAddr = await pool.getAddress();

    const Nfpm = await ethers.getContractFactory("MockPositionManager");
    nfpm = await Nfpm.deploy();
    nfpmAddr = await nfpm.getAddress();

    const Router = await ethers.getContractFactory("MockSwapRouter");
    router = await Router.deploy();
    routerAddr = await router.getAddress();

    // The multisig is the timelock's only proposer, executor and canceller, and the timelock
    // is its own admin — the production shape deploy-lp-staking.js deploys.
    const Timelock = await ethers.getContractFactory("LPTimelock");
    timelock = await Timelock.deploy(
      MIN_DELAY,
      [multisig.address],
      [multisig.address],
      ethers.ZeroAddress
    );
    timelockAddr = await timelock.getAddress();

    const constructorArgs = [nfpmAddr, poolAddr, token0Addr, token1Addr, FEE, routerAddr];
    const Vault = await ethers.getContractFactory("LPStakingVault");
    vault = await upgrades.deployProxy(
      Vault,
      [
        timelockAddr,
        guardian.address,
        operatorSafe.address,
        ethers.ZeroAddress,
        TWAP_WINDOW,
        MAX_DEVIATION_TICKS,
        400000,
        1000000,
      ],
      { kind: "uups", constructorArgs, unsafeAllow: UUPS_UNSAFE_ALLOW }
    );
    vaultAddr = await vault.getAddress();
    v1Implementation = await upgrades.erc1967.getImplementationAddress(vaultAddr);

    const VaultV2 = await ethers.getContractFactory("LPStakingVaultV2Mock");
    v2Implementation = await upgrades.deployImplementation(VaultV2, {
      kind: "uups",
      constructorArgs,
      unsafeAllow: V2_UNSAFE_ALLOW,
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("the id and the call tuple", function () {
    it("computes the id the deployed timelock computes", async function () {
      const batch = activationBatch();

      expect(batch.id).to.equal(
        await timelock.hashOperationBatch(
          batch.targets,
          batch.values,
          batch.payloads,
          batch.predecessor,
          batch.salt
        )
      );
      expect(batch.id).to.match(/^0x[0-9a-f]{64}$/);
    });

    it("encodes each call exactly as a single operation would", async function () {
      const batch = activationBatch();

      expect(batch.targets).to.deep.equal([vaultAddr, vaultAddr]);
      expect(batch.values).to.deep.equal([0n, 0n]);
      expect(batch.predecessor).to.equal(ethers.ZeroHash);
      expect(batch.payloads).to.deep.equal([
        vault.interface.encodeFunctionData("upgradeToAndCall", [v2Implementation, "0x"]),
        vault.interface.encodeFunctionData("setStakeOperator", [adapter.address, true]),
      ]);

      // Byte for byte what `buildOperation` produces from the same operands — the batch
      // changes how the calls are grouped, never what they say.
      expect(batch.payloads[1]).to.equal(
        lpTimelock.buildOperation({
          target: vaultAddr,
          fn: "setStakeOperator",
          args: [adapter.address, "true"],
        }).data
      );
    });

    it("keeps a one-call batch distinct from the same call scheduled alone", function () {
      const args = [adapter.address, "true"];
      const batch = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "setStakeOperator", args },
      ]);
      const single = lpTimelock.buildOperation({
        target: vaultAddr,
        fn: "setStakeOperator",
        args,
      });

      // Same calldata, different salt namespace, therefore different ids: scheduling one
      // never blocks the other, and `status` on one can never answer for the other.
      expect(batch.payloads[0]).to.equal(single.data);
      expect(batch.salt).to.not.equal(single.salt);
      expect(batch.id).to.not.equal(single.id);
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("the derived salt", function () {
    const coder = ethers.AbiCoder.defaultAbiCoder();

    /// The convention written at the top of scripts/lp-timelock.js, recomputed here from
    /// nothing but the documented formula, so the file's own helper cannot quietly redefine it.
    function documentedSalt(targets, payloads, tag) {
      const calls = ethers.keccak256(coder.encode(["address[]", "bytes[]"], [targets, payloads]));
      return ethers.keccak256(
        coder.encode(["string", "bytes32", "string"], ["real.lp.timelock.v1.batch", calls, tag])
      );
    }

    it("is the documented hash of the targets, the payloads and the tag", function () {
      for (const tag of ["", "retry-2"]) {
        const batch = activationBatch(tag);
        expect(batch.salt).to.equal(documentedSalt(batch.targets, batch.payloads, tag));
        expect(batch.tag).to.equal(tag);
      }
    });

    it("is stable across calls with the same operands", function () {
      const first = activationBatch();
      const second = activationBatch();

      expect(second.salt).to.equal(first.salt);
      expect(second.id).to.equal(first.id);
    });

    it("moves with the tag", function () {
      const untagged = activationBatch();
      const tagged = activationBatch("second-attempt");

      expect(tagged.salt).to.not.equal(untagged.salt);
      expect(tagged.id).to.not.equal(untagged.id);
      // The calls themselves are untouched — only the salt distinguishes the two.
      expect(tagged.payloads).to.deep.equal(untagged.payloads);
    });

    it("moves with any payload, any target and the order of the calls", function () {
      const base = activationBatch();

      // One argument of one call.
      const otherOperator = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
        { target: vaultAddr, fn: "setStakeOperator", args: [other.address, "true"] },
      ]);
      expect(otherOperator.salt).to.not.equal(base.salt);
      expect(otherOperator.id).to.not.equal(base.id);

      // One boolean of one call: allow, not remove.
      const removing = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
        { target: vaultAddr, fn: "setStakeOperator", args: [adapter.address, "false"] },
      ]);
      expect(removing.salt).to.not.equal(base.salt);

      // One target.
      const elsewhere = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
        { target: other.address, fn: "setStakeOperator", args: [adapter.address, "true"] },
      ]);
      expect(elsewhere.salt).to.not.equal(base.salt);

      // And the order, which for a batch is part of what the operation MEANS.
      const reversed = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "setStakeOperator", args: [adapter.address, "true"] },
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
      ]);
      expect(reversed.salt).to.not.equal(base.salt);
      expect(reversed.id).to.not.equal(base.id);
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("refusals", function () {
    it("refuses a batch with no calls", function () {
      expect(() => lpTimelock.buildBatch([])).to.throw(/A batch needs at least one call/);
      expect(() => lpTimelock.buildBatch()).to.throw(/A batch needs at least one call/);
      expect(() => lpTimelock.buildBatch({ target: vaultAddr })).to.throw(
        /A batch needs at least one call/
      );
    });

    it("refuses a function that is not owner-tier", function () {
      // `setTwapParams` left OWNER_TIER on 2026-09-09 — it is operator-tier and undelayed, so
      // scheduling it would revert OwnableUnauthorizedAccount after the full delay.
      expect(() =>
        lpTimelock.buildBatch([{ target: vaultAddr, fn: "setTwapParams", args: ["600", "500"] }])
      ).to.throw(/Batch call 0: setTwapParams is not an owner-tier function/);

      expect(() => lpTimelock.buildBatch([{ target: vaultAddr, args: [] }])).to.throw(
        /Batch call 0: \(no fn\) is not an owner-tier function/
      );
    });

    it("refuses a function aimed at the wrong kind", function () {
      expect(() =>
        lpTimelock.buildBatch([
          {
            target: vaultAddr,
            kind: "RewardsDistributor",
            fn: "setZapper",
            args: [other.address],
          },
        ])
      ).to.throw(/setZapper is not a function of RewardsDistributor — it is legal on LPStakingVault/);

      // And through the CLI's own entry resolver, where the kind arrives as the target name.
      const registry = { registryAddress: () => vaultAddr };
      expect(() =>
        lpTimelock.resolveBatchEntry(registry, 31337, { target: "BonusEscrow", fn: "setZapper" }, 1)
      ).to.throw(/Batch call 1: setZapper is not a function of BonusEscrow/);
    });

    it("refuses a malformed entry", function () {
      expect(() => lpTimelock.buildBatch([{ target: "LPStakingVault", fn: "setZapper" }])).to.throw(
        /Batch call 0: target must be an address/
      );
      expect(() => lpTimelock.buildBatch(["setZapper"])).to.throw(/must be an object/);
      expect(() =>
        lpTimelock.buildBatch([{ target: vaultAddr, fn: "setStakeOperator", args: [other.address] }])
      ).to.throw(/setStakeOperator takes 2 argument\(s\)/);
    });

    it("names the override when the registry has no entry for a kind", function () {
      const empty = { registryAddress: () => undefined };
      expect(() =>
        lpTimelock.resolveBatchEntry(empty, 31337, { target: "LPStakingVault", fn: "setZapper" }, 0)
      ).to.throw(/no LPStakingVault recorded for chain 31337 .*put a raw address/s);

      // A raw address needs no registry at all, and comes back checksummed.
      expect(
        lpTimelock.resolveBatchEntry(
          empty,
          31337,
          { target: vaultAddr.toLowerCase(), fn: "setZapper", args: [other.address] },
          0
        )
      ).to.deep.equal({ target: vaultAddr, fn: "setZapper", args: [other.address] });
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("the round trip on a real timelock", function () {
    it("schedules, refuses an early execute, then runs both calls in order", async function () {
      const batch = activationBatch();

      // Nothing is true yet: the proxy runs V1, which has no allowlist entry for the adapter.
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(v1Implementation);
      expect(await vault.isStakeOperator(adapter.address)).to.equal(false);

      // One operation, two `CallScheduled` logs under the same id, indexed in call order.
      await expect(send("scheduleBatch", batch, MIN_DELAY))
        .to.emit(timelock, "CallScheduled")
        .withArgs(batch.id, 0, vaultAddr, 0, batch.payloads[0], batch.predecessor, MIN_DELAY)
        .and.to.emit(timelock, "CallScheduled")
        .withArgs(batch.id, 1, vaultAddr, 0, batch.payloads[1], batch.predecessor, MIN_DELAY);

      expect(await timelock.isOperationPending(batch.id)).to.equal(true);
      expect(await timelock.isOperationReady(batch.id)).to.equal(false);

      // Before the delay the timelock refuses the whole operation, so neither call runs.
      await expect(send("executeBatch", batch)).to.be.revertedWithCustomError(
        timelock,
        "TimelockUnexpectedOperationState"
      );
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(v1Implementation);
      expect(await vault.isStakeOperator(adapter.address)).to.equal(false);

      await time.increase(Number(MIN_DELAY) + 1);
      expect(await timelock.isOperationReady(batch.id)).to.equal(true);

      await expect(send("executeBatch", batch))
        .to.emit(vault, "Upgraded")
        .withArgs(v2Implementation)
        .and.to.emit(vault, "StakeOperatorSet")
        .withArgs(adapter.address, true)
        .and.to.emit(timelock, "CallExecuted")
        .withArgs(batch.id, 0, vaultAddr, 0, batch.payloads[0])
        .and.to.emit(timelock, "CallExecuted")
        .withArgs(batch.id, 1, vaultAddr, 0, batch.payloads[1]);

      // Both halves landed, in one transaction: the proxy runs the new code AND the new code
      // is the code that recorded the allowlist entry.
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(v2Implementation);
      const upgraded = await ethers.getContractAt("LPStakingVaultV2Mock", vaultAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.isStakeOperator(adapter.address)).to.equal(true);

      // The admin tiers are untouched by either call.
      expect(await upgraded.owner()).to.equal(timelockAddr);
      expect(await upgraded.guardian()).to.equal(guardian.address);
      expect(await upgraded.operator()).to.equal(operatorSafe.address);

      expect(await timelock.isOperationDone(batch.id)).to.equal(true);
    });

    it("reverts the whole operation when one call in it reverts", async function () {
      // `setStakeOperator(address(0), true)` reverts `ZeroAddress`, so the upgrade in front of
      // it is rolled back with it: a batch is all or nothing.
      const batch = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "upgradeToAndCall", args: [v2Implementation, "0x"] },
        { target: vaultAddr, fn: "setStakeOperator", args: [ethers.ZeroAddress, "true"] },
      ]);

      await send("scheduleBatch", batch, MIN_DELAY);
      await time.increase(Number(MIN_DELAY) + 1);

      await expect(send("executeBatch", batch)).to.be.revertedWithCustomError(
        vault,
        "ZeroAddress"
      );
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(v1Implementation);
      expect(await timelock.isOperationDone(batch.id)).to.equal(false);
    });

    it("cancels and reports a batch id through the id-taking actions", async function () {
      const batch = activationBatch();
      await send("scheduleBatch", batch, MIN_DELAY);

      // `status` and `cancel` take an id and never look at the call tuple, so a batch id is
      // just an id to them — which is why neither needs a batch variant.
      expect(await timelock.getTimestamp(batch.id)).to.be.greaterThan(1n);

      const cancelData = lpTimelock.encodeCancel(batch.id);
      await multisig.sendTransaction({ to: timelockAddr, data: cancelData });

      expect(await timelock.getTimestamp(batch.id)).to.equal(0n);
      expect(await timelock.isOperation(batch.id)).to.equal(false);
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("the calldata a Safe signs", function () {
    it("decodes back to the arguments it was built from", function () {
      const batch = activationBatch("safe-run");
      const iface = lpTimelock.TIMELOCK_INTERFACE;

      const scheduled = iface.decodeFunctionData(
        "scheduleBatch",
        lpTimelock.encodeScheduleBatch(batch, 172800n)
      );
      expect(scheduled[0].toArray()).to.deep.equal(batch.targets);
      expect(scheduled[1].toArray()).to.deep.equal(batch.values);
      expect(scheduled[2].toArray()).to.deep.equal(batch.payloads);
      expect(scheduled[3]).to.equal(batch.predecessor);
      expect(scheduled[4]).to.equal(batch.salt);
      expect(scheduled[5]).to.equal(172800n);

      const executed = iface.decodeFunctionData(
        "executeBatch",
        lpTimelock.encodeExecuteBatch(batch)
      );
      expect(executed[0].toArray()).to.deep.equal(batch.targets);
      expect(executed[1].toArray()).to.deep.equal(batch.values);
      expect(executed[2].toArray()).to.deep.equal(batch.payloads);
      expect(executed[3]).to.equal(batch.predecessor);
      expect(executed[4]).to.equal(batch.salt);
    });

    it("carries the selectors the deployed timelock answers to", async function () {
      const batch = activationBatch();

      expect(lpTimelock.encodeScheduleBatch(batch, MIN_DELAY).slice(0, 10)).to.equal(
        timelock.interface.getFunction("scheduleBatch").selector
      );
      expect(lpTimelock.encodeExecuteBatch(batch).slice(0, 10)).to.equal(
        timelock.interface.getFunction("executeBatch").selector
      );
    });

    it("drives the timelock when sent as raw calldata", async function () {
      const batch = activationBatch();

      // The whole point of exporting the encoders: what a Safe would sign is what the script
      // sends, so proving one proves the other.
      await multisig.sendTransaction({
        to: timelockAddr,
        data: lpTimelock.encodeScheduleBatch(batch, MIN_DELAY),
      });
      expect(await timelock.isOperationPending(batch.id)).to.equal(true);

      await time.increase(Number(MIN_DELAY) + 1);
      await multisig.sendTransaction({
        to: timelockAddr,
        data: lpTimelock.encodeExecuteBatch(batch),
      });

      expect(await timelock.isOperationDone(batch.id)).to.equal(true);
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(v2Implementation);
      expect(await vault.isStakeOperator(adapter.address)).to.equal(true);
    });
  });

  // ─────────────────────────────────────────────────────────────
  /**
   * The ApeBond calls (B.3 decision document, 2026-10-05): the link batch the deploy scripts
   * build — `setBonusEscrow`, `setStakeOperator`, `setAdapter` — and the adapter's campaign
   * setters, whose `setCampaign` takes a STRUCT. A batch file carries that struct as an array
   * or an object, and a CLI string carries it as JSON; every one of those must encode to the
   * same calldata, and a bool must never be left to ethers' truthiness ("false" is truthy).
   */
  describe("the ApeBond calls", function () {
    const CAMPAIGN = ethers.id("apebond.campaign.batch-test");
    // The band of 14 Oct 2026: offsets below and above the $ASSET price at purchase, and a
    // tolerance per edge (-50 % / +100 % are 6932 ticks each).
    const CONFIG = {
      enabled: false,
      downTicks: 6932,
      upTicks: 6932,
      toleranceTicks: 500,
      bonusCliffSeconds: 300,
      bonusBps: 1000,
      minBonusAmount: 10n ** 18n,
    };
    const asArray = (c) => [
      c.enabled,
      c.downTicks,
      c.upTicks,
      c.toleranceTicks,
      c.bonusCliffSeconds,
      c.bonusBps,
      c.minBonusAmount,
    ];

    function decodeCampaign(data) {
      const decoded = lpTimelock.OWNER_TIER_INTERFACE.decodeFunctionData("setCampaign", data);
      const config = decoded[1];
      return {
        id: decoded[0],
        enabled: config[0],
        downTicks: Number(config[1]),
        upTicks: Number(config[2]),
        toleranceTicks: Number(config[3]),
        bonusCliffSeconds: Number(config[4]),
        bonusBps: Number(config[5]),
        minBonusAmount: config[6],
      };
    }

    it("encodes the seven-field CampaignConfig the adapter takes, selector included", function () {
      const signature =
        "setCampaign(bytes32,(bool,int24,int24,int24,uint64,uint16,uint256))";
      const data = lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN, asArray(CONFIG)]);
      expect(data.slice(0, 10)).to.equal(ethers.id(signature).slice(0, 10));
      expect(lpTimelock.OWNER_TIER_INTERFACE.getFunction("setCampaign").format()).to.equal(signature);
      expect(
        lpTimelock.OWNER_TIER_INTERFACE.getFunction("setCampaign").inputs[1].components.map((c) => c.name)
      ).to.deep.equal([
        "enabled",
        "downTicks",
        "upTicks",
        "toleranceTicks",
        "bonusCliffSeconds",
        "bonusBps",
        "minBonusAmount",
      ]);
      const artifact = require("../../abi/ApeBondPositionAdapter.json");
      const adapterIface = new ethers.Interface(artifact);
      expect(adapterIface.getFunction("setCampaign").selector).to.equal(data.slice(0, 10));
      expect(adapterIface.encodeFunctionData("setCampaign", [CAMPAIGN, asArray(CONFIG)])).to.equal(data);
    });

    it("encodes setCampaign identically from an array, an object and a JSON string", function () {
      const fromArray = lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN, asArray(CONFIG)]);
      const fromObject = lpTimelock.encodeOwnerCall("setCampaign", [
        CAMPAIGN,
        { ...CONFIG, minBonusAmount: CONFIG.minBonusAmount.toString() },
      ]);
      const fromJson = lpTimelock.encodeOwnerCall("setCampaign", [
        CAMPAIGN,
        JSON.stringify(asArray({ ...CONFIG, minBonusAmount: CONFIG.minBonusAmount.toString() })),
      ]);
      // Every scalar as a string, the way a TIMELOCK_BATCH file carries it.
      const fromStrings = lpTimelock.encodeOwnerCall("setCampaign", [
        CAMPAIGN,
        asArray(CONFIG).map((value) => String(value)),
      ]);

      expect(fromObject).to.equal(fromArray);
      expect(fromJson).to.equal(fromArray);
      expect(fromStrings).to.equal(fromArray);
      expect(decodeCampaign(fromArray)).to.deep.equal({ id: CAMPAIGN, ...CONFIG });
    });

    it("keeps the string \"false\" false, and refuses a bool that is neither", function () {
      const data = lpTimelock.encodeOwnerCall("setCampaign", [
        CAMPAIGN,
        ["false", "6932", "6932", "500", "300", "1000", "1"],
      ]);
      expect(decodeCampaign(data).enabled).to.equal(false);

      expect(() =>
        lpTimelock.encodeOwnerCall("setCampaign", [
          CAMPAIGN,
          ["no", "6932", "6932", "500", "300", "1000", "1"],
        ])
      ).to.throw(/setCampaign argument 1 \(config\)\.enabled must be true or false — got no/);
      expect(() => lpTimelock.encodeOwnerCall("setCampaignEnabled", [CAMPAIGN, "yes"])).to.throw(
        /setCampaignEnabled argument 1 \(enabled\) must be true or false — got yes/
      );
      const fromStringTrue = lpTimelock.encodeOwnerCall("setCampaign", [
        CAMPAIGN,
        { ...CONFIG, enabled: "true" },
      ]);
      expect(decodeCampaign(fromStringTrue).enabled).to.equal(true);
    });

    it("refuses a struct with the wrong shape", function () {
      // The retired six-field shape (exact tickLower / tickUpper) no longer encodes.
      expect(() =>
        lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN, [false, -1200, 1200, 300, 1000, 1]])
      ).to.throw(/setCampaign argument 1 \(config\) needs 7 components — got 6/);
      expect(() =>
        lpTimelock.encodeOwnerCall("setCampaign", [
          CAMPAIGN,
          { enabled: false, tickLower: -1200, tickUpper: 1200, bonusCliffSeconds: 300, bonusBps: 1000, minBonusAmount: 1 },
        ])
      ).to.throw(/setCampaign argument 1 \(config\) is missing downTicks/);
      const { minBonusAmount, ...missing } = CONFIG;
      expect(() => lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN, missing])).to.throw(
        /setCampaign argument 1 \(config\) is missing minBonusAmount/
      );
      expect(() => lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN, "[true, 6932"])).to.throw(
        /setCampaign argument 1 \(config\) must be a JSON array or object/
      );
      expect(() => lpTimelock.encodeOwnerCall("setCampaign", [CAMPAIGN])).to.throw(
        /setCampaign takes 2 argument\(s\)/
      );
    });

    it("knows on which contract each ApeBond call is legal", function () {
      const legal = {
        setBonusEscrow: ["LPStakingVault"],
        setStakeOperator: ["LPStakingVault"],
        setAdapter: ["BonusEscrow"],
        recoverSurplus: ["BonusEscrow"],
        recoverSurplusAmount: ["BonusEscrow", "V3BonusVault"],
        setCampaign: ["ApeBondPositionAdapter"],
        setCampaignEnabled: ["ApeBondPositionAdapter"],
        setCampaignCaller: ["ApeBondPositionAdapter"],
        setCampaignFee: ["ApeBondPositionAdapter"],
        setSoulZapCaller: ["ApeBondPositionAdapter"],
      };
      for (const [fn, kinds] of Object.entries(legal)) {
        expect(lpTimelock.OWNER_TIER[fn].kinds, fn).to.deep.equal(kinds);
      }
      // The escrow is an Ownable2Step UUPS proxy like the five; the adapter is Ownable2Step too
      // (audit L-03) but not upgradeable.
      for (const fn of ["upgradeToAndCall", "acceptOwnership", "transferOwnership"]) {
        expect(lpTimelock.OWNER_TIER[fn].kinds, fn).to.include("BonusEscrow");
      }
      expect(lpTimelock.OWNER_TIER.transferOwnership.kinds).to.include("ApeBondPositionAdapter");
      expect(lpTimelock.OWNER_TIER.acceptOwnership.kinds).to.include("ApeBondPositionAdapter");
      expect(lpTimelock.OWNER_TIER.upgradeToAndCall.kinds).to.not.include("ApeBondPositionAdapter");
      expect(lpTimelock.OWNER_TIER.setGuardian.kinds).to.include("ApeBondPositionAdapter");
      // The signature era is gone: no owner-tier entry may name it.
      expect(lpTimelock.OWNER_TIER).to.not.have.property("setPurchaseSigner");

      expect(() =>
        lpTimelock.buildBatch([
          {
            target: vaultAddr,
            kind: "BonusEscrow",
            fn: "setCampaign",
            args: [CAMPAIGN, asArray(CONFIG)],
          },
        ])
      ).to.throw(
        /setCampaign is not a function of BonusEscrow — it is legal on ApeBondPositionAdapter/
      );
    });

    /**
     * krumbgf's request of 29 Dec 2026: a campaign for which `setCampaignFee` was never sent has no
     * fee, and gap 1 is open for it. The timelock script refuses to schedule or execute anything
     * that would leave a campaign switched on without one, read from the chain and from the batch.
     */
    it("refuses to leave a campaign switched on without a fee setting", async function () {
      const Adapter = await ethers.getContractFactory("ApeBondPositionAdapter");
      const Escrow = await ethers.getContractFactory("BonusEscrow");
      const escrow = await upgrades.deployProxy(Escrow, [timelockAddr, ethers.ZeroAddress], {
        kind: "uups",
        constructorArgs: [token0Addr, vaultAddr],
        unsafeAllow: UUPS_UNSAFE_ALLOW,
      });
      const a = await Adapter.deploy(nfpmAddr, vaultAddr, await escrow.getAddress(), deployer.address, guardian.address, 300, 1800);
      const target = await a.getAddress();
      const on = { target, fn: "setCampaign", args: [CAMPAIGN, asArray({ ...CONFIG, enabled: true })] };
      const off = { target, fn: "setCampaign", args: [CAMPAIGN, asArray(CONFIG)] };
      const enable = { target, fn: "setCampaignEnabled", args: [CAMPAIGN, "true"] };
      const disable = { target, fn: "setCampaignEnabled", args: [CAMPAIGN, "false"] };
      const fee = { target, fn: "setCampaignFee", args: [CAMPAIGN, "250", other.address] };
      const noFee = { target, fn: "setCampaignFee", args: [CAMPAIGN, "0", ethers.ZeroAddress] };
      const check = (...ops) =>
        lpTimelock.refuseCampaignsWithoutFee(ethers.provider, lpTimelock.buildBatch(ops).calls);
      const refused = async (...ops) => {
        let message = "";
        await check(...ops).catch((error) => (message = error.message));
        expect(message).to.match(/would be switched on without a fee setting/);
        expect(message).to.include(CAMPAIGN);
      };

      // Nothing on the adapter yet.
      await refused(on);
      await refused(on, noFee);
      await check(off);
      await check(fee, on);
      await check(on, fee); // one operation, so the order inside it opens nothing
      await check(on, disable);

      // Configured and switched off, still without a fee.
      await a.setCampaign(CAMPAIGN, asArray(CONFIG));
      await refused(enable);
      await check(fee, enable);

      // With its fee on chain: enabling passes, taking the fee away from a live campaign does not.
      await a.setCampaignFee(CAMPAIGN, 250, other.address);
      await check(enable);
      await a.setCampaignEnabled(CAMPAIGN, true);
      await refused(noFee);
      await check(noFee, disable);

      // An adapter from before the fee has no fee setting at all: switching on is refused, off is not.
      const Old = await ethers.getContractFactory("MockPositionManager"); // answers no campaignFees()
      const old = await (await Old.deploy()).getAddress();
      await refused({ ...enable, target: old });
      await check({ ...disable, target: old });

      // An endpoint that does not answer is no answer: the run stops instead of assuming "off".
      const dead = { ...ethers.provider, call: async () => Promise.reject(new Error("endpoint down")) };
      dead.getCode = async () => "0x60";
      dead.resolveName = async (name) => name;
      let message = "";
      await lpTimelock
        .refuseCampaignsWithoutFee(dead, lpTimelock.buildBatch([noFee]).calls)
        .catch((error) => (message = error.message));
      expect(message).to.include("endpoint down");
    });

    /**
     * The operation that makes an adapter live: `setStakeOperator(adapter, true)` on the vault or
     * `setAdapter(adapter)` on the escrow. Every campaign the adapter ever set (its `CampaignSet`
     * events, and the record) is read: one that is switched on without a fee refuses the operation.
     */
    it("refuses to make an adapter live while one of its campaigns has no fee", async function () {
      const Escrow = await ethers.getContractFactory("BonusEscrow");
      const escrow = await upgrades.deployProxy(Escrow, [timelockAddr, ethers.ZeroAddress], {
        kind: "uups",
        constructorArgs: [token0Addr, vaultAddr],
        unsafeAllow: UUPS_UNSAFE_ALLOW,
      });
      const escrowAddr = await escrow.getAddress();
      const Adapter = await ethers.getContractFactory("ApeBondPositionAdapter");
      const a = await Adapter.deploy(nfpmAddr, vaultAddr, escrowAddr, deployer.address, guardian.address, 300, 1800);
      const target = await a.getAddress();
      const block = (await a.deploymentTransaction().wait()).blockNumber;
      const SECOND = ethers.id("apebond.campaign.second");

      const accept = { target, fn: "acceptOwnership", args: [] };
      const stake = { target: vaultAddr, fn: "setStakeOperator", args: [target, "true"] };
      const unstake = { target: vaultAddr, fn: "setStakeOperator", args: [target, "false"] };
      const link = { target: escrowAddr, fn: "setAdapter", args: [target] };
      const recorded = { ApeBondPositionAdapter: { address: other.address, pendingAdapter: target, pendingAdapterBlock: block } };
      const check = (ops, registry = recorded) =>
        lpTimelock.refuseCampaignsWithoutFee(ethers.provider, lpTimelock.buildBatch(ops).calls, registry);
      const messageOf = async (ops, registry) => {
        let message = "passed";
        await check(ops, registry).catch((error) => (message = error.message));
        return message;
      };

      // No campaign at all: nothing can be bought through it, and the operation passes.
      expect(await messageOf([accept, stake, link])).to.equal("passed");

      // One campaign with its fee, one switched off without: passes.
      await a.setCampaignFee(CAMPAIGN, 250, other.address);
      await a.setCampaign(CAMPAIGN, asArray({ ...CONFIG, enabled: true }));
      await a.setCampaign(SECOND, asArray(CONFIG));
      expect(await messageOf([accept, stake, link])).to.equal("passed");

      // The second one switched on: refused through either call, alone or in the batch, and by its id.
      await a.setCampaignEnabled(SECOND, true);
      for (const ops of [[accept, stake, link], [stake], [link]]) {
        const message = await messageOf(ops);
        expect(message).to.include(`campaign ${SECOND} on ${target} is switched on without a fee setting`);
        expect(message).to.not.include(CAMPAIGN);
      }
      // Taking it off the allowlist passes, and so does a batch that repairs it.
      expect(await messageOf([unstake])).to.equal("passed");
      const fee = { target, fn: "setCampaignFee", args: [SECOND, "250", other.address] };
      expect(await messageOf([accept, fee, stake, link])).to.equal("passed");
      const off = { target, fn: "setCampaignEnabled", args: [SECOND, "false"] };
      expect(await messageOf([accept, stake, link, off])).to.equal("passed");

      // The start of the event scan: the record's block for the adapter, else LP_LOG_FROM_BLOCK, else a stop.
      expect(await messageOf([link], {})).to.match(/No deployment block is recorded for the adapter .* set LP_LOG_FROM_BLOCK/);
      process.env.LP_LOG_FROM_BLOCK = String(block);
      try {
        expect(await messageOf([link], {})).to.include(SECOND);
      } finally {
        delete process.env.LP_LOG_FROM_BLOCK;
      }

      // An adapter from before the fee: its campaign is switched on and it has no fee getter.
      await a.setCampaignFee(SECOND, 250, other.address);
      expect(await messageOf([accept, stake, link])).to.equal("passed");
      const selector = ethers.id("campaignFees(bytes32)").slice(2, 10);
      const next = (parseInt(selector, 16) + 1).toString(16).padStart(8, "0");
      const code = await ethers.provider.getCode(target);
      await ethers.provider.send("hardhat_setCode", [target, code.replace(`63${selector}`, `63${next}`)]);
      expect(await messageOf([accept, stake, link])).to.include("is switched on without a fee setting");

      // An address that is no adapter has no campaigns: an account, and the zero address that closes the link.
      const account = { target: vaultAddr, fn: "setStakeOperator", args: [adapter.address, "true"] };
      const close = { target: escrowAddr, fn: "setAdapter", args: [ethers.ZeroAddress] };
      expect(await messageOf([account, close], {})).to.equal("passed");
    });

    it("round-trips a batch through the file shape the deploy scripts write", function () {
      const apebond = require("../../scripts/lib/apebond");
      const batch = lpTimelock.buildBatch([
        { target: vaultAddr, fn: "setBonusEscrow", args: [other.address] },
        { target: vaultAddr, fn: "setStakeOperator", args: [adapter.address, "true"] },
        { target: other.address, fn: "setCampaign", args: [CAMPAIGN, asArray(CONFIG)] },
      ]);
      const file = JSON.parse(JSON.stringify(apebond.batchFileContents(batch.calls)));
      expect(file[2].args[1]).to.deep.equal(asArray(CONFIG).map((value) => String(value)));

      const registry = { registryAddress: () => undefined };
      const rebuilt = lpTimelock.buildBatch(
        file.map((entry, index) => lpTimelock.resolveBatchEntry(registry, 31337, entry, index))
      );
      expect(rebuilt.id).to.equal(batch.id);
      expect(rebuilt.payloads).to.deep.equal(batch.payloads);
    });

    it("runs the ApeBond link and a campaign as ONE operation on a real timelock", async function () {
      // The pair the deploy scripts put beside the vault: the escrow born owned by the
      // timelock with its reserve path closed, the adapter already handed to the timelock.
      const Escrow = await ethers.getContractFactory("BonusEscrow");
      const escrow = await upgrades.deployProxy(Escrow, [timelockAddr, ethers.ZeroAddress], {
        kind: "uups",
        constructorArgs: [token0Addr, vaultAddr],
        unsafeAllow: UUPS_UNSAFE_ALLOW,
      });
      const escrowAddr = await escrow.getAddress();
      const Adapter = await ethers.getContractFactory("ApeBondPositionAdapter");
      const apeAdapter = await Adapter.deploy(
        nfpmAddr,
        vaultAddr,
        escrowAddr,
        timelockAddr,
        guardian.address,
        300, // the test stacks' cliff floor; CONFIG.bonusCliffSeconds sits on it
        1800 // the valuation window (audit L-02)
      );
      const apeAdapterAddr = await apeAdapter.getAddress();

      const batch = lpTimelock.buildBatch([
        { target: vaultAddr, kind: "LPStakingVault", fn: "setBonusEscrow", args: [escrowAddr] },
        {
          target: vaultAddr,
          kind: "LPStakingVault",
          fn: "setStakeOperator",
          args: [apeAdapterAddr, "true"],
        },
        { target: escrowAddr, kind: "BonusEscrow", fn: "setAdapter", args: [apeAdapterAddr] },
        {
          target: apeAdapterAddr,
          kind: "ApeBondPositionAdapter",
          fn: "setCampaign",
          args: [CAMPAIGN, asArray({ ...CONFIG, enabled: true })],
        },
      ]);

      await send("scheduleBatch", batch, MIN_DELAY);
      await expect(send("executeBatch", batch)).to.be.revertedWithCustomError(
        timelock,
        "TimelockUnexpectedOperationState"
      );
      await time.increase(Number(MIN_DELAY) + 1);
      await expect(send("executeBatch", batch))
        .to.emit(vault, "BonusEscrowSet")
        .withArgs(ethers.ZeroAddress, escrowAddr)
        .and.to.emit(vault, "StakeOperatorSet")
        .withArgs(apeAdapterAddr, true)
        .and.to.emit(escrow, "AdapterSet")
        .withArgs(ethers.ZeroAddress, apeAdapterAddr)
        .and.to.emit(apeAdapter, "CampaignSet");

      // The two link facts a wrong configuration would get wrong silently.
      expect(await vault.bonusEscrow()).to.equal(escrowAddr);
      expect(await escrow.vault()).to.equal(vaultAddr);
      expect(await vault.isStakeOperator(apeAdapterAddr)).to.equal(true);
      expect(await escrow.adapter()).to.equal(apeAdapterAddr);
      const stored = await apeAdapter.campaigns(CAMPAIGN);
      expect(stored.enabled).to.equal(true);
      expect(stored.downTicks).to.equal(BigInt(CONFIG.downTicks));
      expect(stored.upTicks).to.equal(BigInt(CONFIG.upTicks));
      expect(stored.toleranceTicks).to.equal(BigInt(CONFIG.toleranceTicks));
      expect(stored.bonusCliffSeconds).to.equal(BigInt(CONFIG.bonusCliffSeconds));
      expect(stored.bonusBps).to.equal(BigInt(CONFIG.bonusBps));
      expect(stored.minBonusAmount).to.equal(CONFIG.minBonusAmount);
    });
  });

  // Review fix of 2026-12-10: `approve` only right before `addRewards` on its spender, same amount,
  // and from a batch file only the recorded staking contract as spender on its recorded reward token.
  describe("the reward token approve", function () {
    const POOL = "0x00000000000000000000000000000000000000A1";
    const TOKEN = "0x00000000000000000000000000000000000000B2";
    const OTHER = "0x00000000000000000000000000000000000000C3";
    const approve = (spender, amount) => ({ target: TOKEN, kind: "RewardToken", fn: "approve", args: [spender, amount] });
    const addRewards = (amount, target = POOL) => ({ target, kind: "WeightedStakingPoolV3", fn: "addRewards", args: [amount] });
    const pools = {
      readRegistry: () => ({ 31337: { WeightedStakingPoolV3: { address: POOL, rewardToken: TOKEN } } }),
      registryAddress: () => undefined,
    };

    it("accepts approve directly before addRewards on its spender with the same amount", function () {
      expect(lpTimelock.buildBatch([approve(POOL, "5"), addRewards("5")]).calls).to.have.length(2);
    });

    it("refuses a lone approve, another spender, another amount, and approve as a single operation", function () {
      expect(() => lpTimelock.buildBatch([approve(POOL, "5")])).to.throw(/directly followed by addRewards/);
      expect(() => lpTimelock.buildBatch([addRewards("5"), approve(POOL, "5")])).to.throw(/directly followed/);
      expect(() => lpTimelock.buildBatch([approve(OTHER, "5"), addRewards("5")])).to.throw(/must name the addRewards target/);
      expect(() => lpTimelock.buildBatch([approve(POOL, "6"), addRewards("5")])).to.throw(/must name the addRewards target/);
      expect(() => lpTimelock.buildOperation({ target: TOKEN, fn: "approve", args: [POOL, "5"] })).to.throw(
        /only inside a batch/
      );
    });

    it("from a batch file: only the recorded reward token, only the recorded staking contract as spender", function () {
      const ok = lpTimelock.resolveBatchEntry(pools, 31337, { target: "RewardToken", fn: "approve", args: [POOL, "5"] }, 0);
      expect(ok.target).to.equal(ethers.getAddress(TOKEN));
      expect(lpTimelock.resolveBatchEntry(pools, 31337, { target: TOKEN, fn: "approve", args: [POOL, "5"] }, 0).target).to.equal(
        ethers.getAddress(TOKEN)
      );
      expect(() =>
        lpTimelock.resolveBatchEntry(pools, 31337, { target: OTHER, fn: "approve", args: [POOL, "5"] }, 0)
      ).to.throw(/only the reward token/);
      expect(() =>
        lpTimelock.resolveBatchEntry(pools, 31337, { target: TOKEN, fn: "approve", args: [OTHER, "5"] }, 0)
      ).to.throw(/only the staking contract/);
      expect(() =>
        lpTimelock.resolveBatchEntry({ readRegistry: () => ({}) }, 31337, { target: TOKEN, fn: "approve", args: [POOL, "5"] }, 0)
      ).to.throw(/needs the WeightedStakingPoolV3 entry/);
    });
  });

  // Second security review of 2026-12-10: an upgradeToAndCall aimed at the staking contract recorded
  // for the chain is refused at schedule AND at execute unless that contract is already on the reward
  // revision (reward token, reward target above zero, penalty receiver) and holds no stake.
  describe("the staking contract upgrade refusal", function () {
    const UPGRADE = (target) => ({ fn: "upgradeToAndCall", target, args: [ethers.ZeroAddress, "0x"] });
    let assetToken, usdcToken;

    before(async function () {
      const Token = await ethers.getContractFactory("MockERC20Permit", deployer);
      assetToken = await Token.deploy("Asset", "ASSET", ethers.parseEther("1000000"), 18);
      usdcToken = await Token.deploy("USDC", "USDC", 10n ** 15n, 6);
    });

    async function proxyOf(name, args) {
      const impl = await (await ethers.getContractFactory(name, deployer)).deploy();
      const init = impl.interface.encodeFunctionData("initialize", args);
      const proxy = await (await ethers.getContractFactory("LPProxy", deployer)).deploy(await impl.getAddress(), init);
      return ethers.getContractAt(name, await proxy.getAddress(), deployer);
    }

    async function window() {
      const now = BigInt((await ethers.provider.getBlock("latest")).timestamp);
      return [now, now + 90n * 86400n];
    }

    const poolsFor = (address) => ({
      registryAddress: (chainId, kind) => (kind === "WeightedStakingPoolV3" ? address : undefined),
    });

    it("refuses an empty proxy on the earlier reward revision (the reviewer's case)", async function () {
      const [s, e] = await window();
      const old = await proxyOf("WeightedStakingPoolV3WeightedMock", [
        deployer.address, await assetToken.getAddress(), await usdcToken.getAddress(), s, e, deployer.address, false,
      ]);
      const address = await old.getAddress();
      await expect(
        lpTimelock.refuseStakingPoolUpgrades(poolsFor(address), 31337, ethers.provider, [UPGRADE(address)])
      ).to.be.rejectedWith(/does not answer rewardTarget\(\).*NEW proxies/s);
    });

    it("refuses a proxy on the reward revision that holds stakes, accepts an empty one, ignores other targets", async function () {
      const [s, e] = await window();
      const fresh = await proxyOf("WeightedStakingPoolV3", [
        deployer.address, await assetToken.getAddress(), await usdcToken.getAddress(), s, e, deployer.address,
        "0xD6719Ce10F1b499Bd8FE022AB045b991b996dA6a", 75_000n * 10n ** 6n,
      ]);
      const address = await fresh.getAddress();
      const pools = poolsFor(address);
      await lpTimelock.refuseStakingPoolUpgrades(pools, 31337, ethers.provider, [UPGRADE(address)]); // empty: allowed
      // A stake that arrives during the delay: refused at execute.
      await (await fresh.setMigrator(deployer.address)).wait();
      await (await assetToken.approve(address, ethers.parseEther("1"))).wait();
      await (await fresh.stakeFor(other.address, ethers.parseEther("1"))).wait();
      await expect(
        lpTimelock.refuseStakingPoolUpgrades(pools, 31337, ethers.provider, [UPGRADE(address)])
      ).to.be.rejectedWith(/holds stakes .*NEW proxies/s);
      // Another target, or another function on the pool, is not this check's business.
      await lpTimelock.refuseStakingPoolUpgrades(pools, 31337, ethers.provider, [UPGRADE(vaultAddr)]);
      await lpTimelock.refuseStakingPoolUpgrades(pools, 31337, ethers.provider, [
        { fn: "setSigner", target: address, args: [deployer.address] },
      ]);
      await lpTimelock.refuseStakingPoolUpgrades(poolsFor(undefined), 31337, ethers.provider, [UPGRADE(address)]);
    });
  });

  // Code review of 2026-12-10: USDC that sits in the timelock goes out only as the recorded reward
  // token of the staking contract, and only to the recorded operator Safe of the chain.
  describe("the reward token transfer and setRewardTarget", function () {
    const POOL = "0x00000000000000000000000000000000000000A1";
    const TOKEN = "0x00000000000000000000000000000000000000B2";
    const SAFE = "0x00000000000000000000000000000000000000D4";
    const OTHER = "0x00000000000000000000000000000000000000C3";
    const pools = {
      readRegistry: () => ({
        31337: {
          WeightedStakingPoolV3: { address: POOL, rewardToken: TOKEN },
          LPStakingVault: { address: OTHER, operator: SAFE },
        },
      }),
      registryAddress: () => undefined,
    };
    const transfer = (target, to) => ({ target, fn: "transfer", args: [to, "5"] });

    it("knows setRewardTarget on the staking contract and transfer on the reward token", function () {
      expect(lpTimelock.OWNER_TIER.setRewardTarget.kinds).to.deep.equal(["WeightedStakingPoolV3"]);
      expect(lpTimelock.OWNER_TIER.transfer.kinds).to.deep.equal(["RewardToken"]);
      expect(lpTimelock.buildOperation({ target: POOL, fn: "setRewardTarget", args: ["75000000000"] }).data).to.equal(
        lpTimelock.OWNER_TIER_INTERFACE.encodeFunctionData("setRewardTarget", [75_000_000_000n])
      );
    });

    it("allows only the reward token to the operator Safe", function () {
      lpTimelock.refuseUnsafeTransfers(pools, 31337, [transfer(TOKEN, SAFE)]);
      const resolved = lpTimelock.resolveBatchEntry(pools, 31337, { target: "RewardToken", fn: "transfer", args: [SAFE, "5"] }, 0);
      expect(resolved.target).to.equal(ethers.getAddress(TOKEN));
      expect(() => lpTimelock.refuseUnsafeTransfers(pools, 31337, [transfer(OTHER, SAFE)])).to.throw(
        /only the reward token/
      );
      expect(() => lpTimelock.refuseUnsafeTransfers(pools, 31337, [transfer(TOKEN, OTHER)])).to.throw(
        /only to the operator Safe/
      );
      expect(() =>
        lpTimelock.resolveBatchEntry(pools, 31337, { target: TOKEN, fn: "transfer", args: [OTHER, "5"] }, 0)
      ).to.throw(/only to the operator Safe/);
      expect(() =>
        lpTimelock.refuseUnsafeTransfers({ readRegistry: () => ({}) }, 31337, [transfer(TOKEN, SAFE)])
      ).to.throw(/needs the WeightedStakingPoolV3 entry/);
      // Other calls are not this check's business.
      lpTimelock.refuseUnsafeTransfers(pools, 31337, [{ target: POOL, fn: "setRewardTarget", args: ["1"] }]);
    });
  });
});
