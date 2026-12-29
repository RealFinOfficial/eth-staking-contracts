// scripts/deploy-staking-v3.js and the transition (spec 01 §9.10), in-process against the math-rung
// LP vault of helpers/transitionWorld.js and a scratch registry (never the tracked deployments.json):
// the fresh deploy links the receiver while the deployer owns the migrator and nominates the timelock
// for all four proxies; a LIVE migrator that predates the transition gets one batch call,
// upgradeToAndCall(newImplementation, initializeTransition(receiver)).

const fs = require("fs");
const os = require("os");
const path = require("path");
const { expect } = require("chai");
const { ethers } = require("hardhat");
const { deployWorld, deployProxy, PENALTY_RECEIVER } = require("./helpers/transitionWorld");
const { addRewardsOps, buildAddRewards } = require("../../scripts/v3-add-rewards-batch");
const lpTimelock = require("../../scripts/lp-timelock");

const TRACKED_REGISTRY = path.join(__dirname, "..", "..", "deployments.json");

function scriptWithRegistry(registryFile) {
  const modules = ["../../scripts/lib/pools", "../../scripts/lib/proxies", "../../scripts/deploy-staking-v3"].map((m) =>
    require.resolve(m)
  );
  const previous = process.env.DEPLOYMENTS_FILE;
  process.env.DEPLOYMENTS_FILE = registryFile;
  try {
    for (const m of modules) delete require.cache[m];
    return require("../../scripts/deploy-staking-v3");
  } finally {
    if (previous === undefined) delete process.env.DEPLOYMENTS_FILE;
    else process.env.DEPLOYMENTS_FILE = previous;
    for (const m of modules) delete require.cache[m];
  }
}

describe("deploy-staking-v3.js: the transition receiver", function () {
  let w;
  let scratch;
  let script;
  let config;
  const trackedBefore = fs.readFileSync(TRACKED_REGISTRY, "utf8");

  beforeEach(async function () {
    w = await deployWorld();
    scratch = fs.mkdtempSync(path.join(os.tmpdir(), "deploy-transition-"));
    script = scriptWithRegistry(path.join(scratch, "deployments.json"));
    const now = BigInt((await ethers.provider.getBlock("latest")).timestamp);
    config = {
      activationEpoch: Number(now + 60n),
      endEpoch: Number(now + 60n + 90n * 86400n),
      stakeSigner: w.signer.address,
      migratorSigner: w.signer.address,
      penaltyReceiver: PENALTY_RECEIVER,
      asset: await w.asset.getAddress(),
      usdc: await w.usdc.getAddress(),
      rewardToken: await w.usdc.getAddress(),
      rewardTarget: "75000",
      lpVault: await w.vault.getAddress(),
      timelock: w.carol.address, // a plain account stands in for the timelock
      twapWindow: 300,
      maxDeviationTicks: 953,
      valuationWindow: 1800,
      bonusHookGas: 400000,
      bonusListenerGas: 1000000,
      vaultImplementation: null,
      deliverer: w.deliverer.address,
      migratorImplementation: null,
    };
  });

  after(function () {
    expect(fs.readFileSync(TRACKED_REGISTRY, "utf8")).to.equal(trackedBefore, "the tracked registry is untouched");
  });

  it("a fresh deploy links the receiver, records it and hands all four proxies to the timelock", async function () {
    const result = await script.deployStakingV3({ config, deployer: w.owner, batchFile: path.join(scratch, "b.json") });
    const migrator = await ethers.getContractAt("StakingMigrator", result.addresses.migrator);
    const receiver = await ethers.getContractAt("TransitionReceiver", result.addresses.receiver);
    expect(await migrator.transitionReceiver()).to.equal(result.addresses.receiver);
    expect(await migrator.swapLimitBps()).to.equal(300n);
    expect(await receiver.migrator()).to.equal(result.addresses.migrator);
    expect(await receiver.deliverer()).to.equal(w.deliverer.address);
    expect(await receiver.pendingOwner()).to.equal(w.carol.address);

    const fns = result.batch.calls.map((c) => `${c.fn}@${c.target}`);
    expect(fns.slice(0, 4)).to.deep.equal([
      `acceptOwnership@${result.addresses.pool}`,
      `acceptOwnership@${result.addresses.bonusVault}`,
      `acceptOwnership@${result.addresses.migrator}`,
      `acceptOwnership@${result.addresses.receiver}`,
    ]);
    expect(result.batch.calls.some((c) => c.fn === "upgradeToAndCall" && c.target === result.addresses.migrator)).to.equal(
      false
    );

    const recorded = JSON.parse(fs.readFileSync(path.join(scratch, "deployments.json"), "utf8"))["31337"];
    expect(recorded.TransitionReceiver.address).to.equal(result.addresses.receiver);
    expect(recorded.TransitionReceiver.deliverer).to.equal(w.deliverer.address);
    expect(recorded.TransitionReceiver.holderInitCodeHash).to.equal(await receiver.HOLDER_INIT_CODE_HASH());
    expect(recorded.TransitionReceiver.block).to.be.a("number");
    expect(recorded.TransitionReceiver.implementation).to.match(/^0x[0-9a-fA-F]{40}$/);

    // The timelock (here carol) runs the batch: every owner is the timelock afterwards. The world's LP
    // vault is owned by `owner`, not by this stand-in timelock, so its own calls go from there.
    const vaultAddr = await w.vault.getAddress();
    for (const c of result.batch.calls) {
      const from = c.target === vaultAddr ? w.owner : w.carol;
      await (await from.sendTransaction({ to: c.target, data: c.data })).wait();
    }
    for (const a of Object.values(result.addresses)) {
      expect(await (await ethers.getContractAt("TransitionReceiver", a)).owner()).to.equal(w.carol.address);
    }
    // A second run finds nothing left for the receiver.
    const again = await script.timelockOps({ addresses: result.addresses, lpVault: config.lpVault, timelock: config.timelock });
    expect(again).to.have.length(0);

    // Road to Mainnet Staking (2026-12-10): the pool was initialized with the reward token and the
    // penalty receiver, and the timelock funds the reward pool with the add-rewards batch.
    const pool = await ethers.getContractAt("WeightedStakingPoolV3", result.addresses.pool);
    expect(await pool.rewardToken()).to.equal(config.rewardToken);
    expect(await pool.penaltyReceiver()).to.equal(PENALTY_RECEIVER);
    const recordedPool = JSON.parse(fs.readFileSync(path.join(scratch, "deployments.json"), "utf8"))["31337"]
      .WeightedStakingPoolV3;
    expect(recordedPool.rewardToken).to.equal(config.rewardToken);
    expect(recordedPool.penaltyReceiver).to.equal(PENALTY_RECEIVER);
    expect(recordedPool.rewardTarget).to.equal((75_000n * 10n ** 6n).toString());
    expect(await pool.rewardTarget()).to.equal(75_000n * 10n ** 6n);

    const carolUsdc = await w.usdc.balanceOf(w.carol.address);
    if (carolUsdc > 0n) await (await w.usdc.connect(w.carol).transfer(w.owner.address, carolUsdc)).wait();
    const short = await buildAddRewards({ poolAddress: result.addresses.pool, timelockAddress: w.carol.address, wholeAmount: "75000" });
    expect(short.amount).to.equal(75_000n * 10n ** 6n);
    expect(short.timelock).to.equal(w.carol.address);
    expect(short.warnings.join(" ")).to.match(/less than 75000/);
    expect(short.batch.calls.map((c) => `${c.fn}@${c.target}`)).to.deep.equal([
      `approve@${config.rewardToken}`,
      `addRewards@${result.addresses.pool}`,
    ]);
    expect(short.target).to.equal(75_000n * 10n ** 6n);
    expect(short.missing).to.equal(75_000n * 10n ** 6n);
    await (await w.usdc.connect(w.owner).transfer(w.carol.address, short.amount)).wait();
    // The owner's rule: the pool is funded in parts, up to the target and never above it.
    const part = await buildAddRewards({ poolAddress: result.addresses.pool, timelockAddress: w.carol.address, wholeAmount: "74999" });
    expect(part.warnings.join(" ")).to.match(/1\.0 is still missing to the target/);
    for (const c of part.batch.calls) await (await w.carol.sendTransaction({ to: c.target, data: c.data })).wait();
    expect(await pool.rewardsFunded()).to.equal(false);
    await expect(
      buildAddRewards({ poolAddress: result.addresses.pool, timelockAddress: w.carol.address, wholeAmount: "2" })
    ).to.be.rejectedWith(/above what is still missing to the reward target.*missing 1\.0/s);
    const funded = await buildAddRewards({ poolAddress: result.addresses.pool, timelockAddress: w.carol.address, wholeAmount: "1" });
    expect(funded.warnings).to.have.length(0);
    for (const c of funded.batch.calls) await (await w.carol.sendTransaction({ to: c.target, data: c.data })).wait();
    expect(await pool.totalRewards()).to.equal(75_000n * 10n ** 6n);
    expect(await pool.rewardsFunded()).to.equal(true);
    expect(await w.usdc.balanceOf(result.addresses.pool)).to.equal(75_000n * 10n ** 6n);

    // Review fixes of 2026-12-10: the owner must be the recorded timelock, with no pending handover,
    // and after the end only the first funding is possible.
    const poolAddress = result.addresses.pool;
    await expect(buildAddRewards({ poolAddress, timelockAddress: w.bob.address, wholeAmount: "1" })).to.be.rejectedWith(
      /owned by .*not by the timelock/
    );
    await expect(buildAddRewards({ poolAddress, timelockAddress: undefined, wholeAmount: "1" })).to.be.rejectedWith(
      /V3_TIMELOCK/
    );
    await (await pool.connect(w.carol).transferOwnership(w.bob.address)).wait();
    await expect(buildAddRewards({ poolAddress, timelockAddress: w.carol.address, wholeAmount: "1" })).to.be.rejectedWith(
      /pending owner/
    );
    await (await pool.connect(w.carol).transferOwnership(ethers.ZeroAddress)).wait();
    await expect(buildAddRewards({ poolAddress, timelockAddress: w.carol.address, wholeAmount: "1" })).to.be.rejectedWith(
      /missing 0\.0/
    );
  });

  it("the add-rewards batch is approve then addRewards, and refuses a zero amount", async function () {
    const ops = addRewardsOps({ pool: w.alice.address, rewardToken: w.bob.address, amount: 5n });
    expect(ops.map((o) => o.fn)).to.deep.equal(["approve", "addRewards"]);
    expect(ops[0].args).to.deep.equal([w.alice.address, "5"]);
    expect(lpTimelock.buildBatch(ops, "v3-add-rewards").calls).to.have.length(2);
    expect(() => addRewardsOps({ pool: w.alice.address, rewardToken: w.bob.address, amount: 0n })).to.throw(/above zero/);
  });

  it("a live migrator without the transition gets upgradeToAndCall(impl, initializeTransition(receiver))", async function () {
    // The world's v3 pool stands in for a contract without transitionReceiver(), owned by the timelock.
    const addresses = {
      pool: await w.poolV3.getAddress(),
      bonusVault: await w.bonusVault.getAddress(),
      migrator: await w.poolV3.getAddress(),
      receiver: await w.receiver.getAddress(),
    };
    await expect(
      script.timelockOps({ addresses, lpVault: config.lpVault, timelock: w.owner.address })
    ).to.be.rejectedWith(/predates the transition/);
    const impl = w.stranger.address;
    const ops = await script.timelockOps({
      addresses,
      lpVault: config.lpVault,
      timelock: w.owner.address,
      migratorImplementation: impl,
    });
    const upgrade = ops.find((o) => o.fn === "upgradeToAndCall" && o.target === addresses.migrator);
    expect(upgrade.args[0]).to.equal(impl);
    expect(upgrade.args[1]).to.equal(w.migrator.interface.encodeFunctionData("initializeTransition", [addresses.receiver]));
  });

  // V3BonusVault.initialize refuses a pool that cannot serve the 30-minute mean, after the staking
  // contract is already deployed and recorded. The script asks the pool before it sends anything.
  describe("the pool oracle, before the first transaction", function () {
    let uniPool;

    beforeEach(async function () {
      uniPool = await ethers.getContractAt("MockUniswapV3Pool", await w.vault.pool());
    });

    async function refused(pattern) {
      const nonce = await ethers.provider.getTransactionCount(w.owner.address);
      await expect(script.deployStakingV3({ config, deployer: w.owner })).to.be.rejectedWith(pattern);
      expect(await ethers.provider.getTransactionCount(w.owner.address), "nothing was sent").to.equal(nonce);
      expect(fs.existsSync(path.join(scratch, "deployments.json")), "nothing was recorded").to.equal(false);
    }

    it("refuses a pool with too few slots, naming the pool, its cardinality and the needed one", async function () {
      const address = await uniPool.getAddress();
      for (const slots of [301, 1800]) {
        await uniPool.setObservationCardinality(slots);
        await refused(new RegExp(`pool ${address} has ${slots} observation slots.*needs at least 1801.*nothing was sent`, "s"));
      }
    });

    it("refuses a pool whose history is shorter than 30 minutes", async function () {
      await uniPool.setObservationCardinality(1801);
      await uniPool.setHistorySeconds(1799);
      await refused(/observe\(\[1800, 0\]\) reverts.*nothing was sent/s);
    });

    it("deploys at exactly 1,801 slots and 1,800 seconds, and does not ask again for a recorded set", async function () {
      await uniPool.setObservationCardinality(1801);
      await uniPool.setHistorySeconds(1800);
      const first = await script.deployStakingV3({ config, deployer: w.owner });
      await uniPool.setObservationCardinality(301);
      const again = await script.deployStakingV3({ config, deployer: w.owner });
      expect(again.addresses).to.deep.equal(first.addresses);
    });
  });

  it("refuses to relink a migrator already linked to another receiver", async function () {
    const addresses = {
      pool: await w.poolV3.getAddress(),
      bonusVault: await w.bonusVault.getAddress(),
      migrator: await w.migrator.getAddress(),
      receiver: await w.bonusVault.getAddress(), // a contract, but not the receiver the migrator knows
    };
    await expect(script.timelockOps({ addresses, lpVault: config.lpVault, timelock: w.owner.address })).to.be.rejectedWith(
      /is linked to the receiver/
    );
  });

  it("a rerun refuses a recorded receiver whose migrator is not this run's migrator", async function () {
    const registry = path.join(scratch, "deployments.json");
    const first = await script.deployStakingV3({ config, deployer: w.owner });
    // The migrator entry is removed, so the rerun deploys a NEW migrator, while the receiver entry,
    // bound for ever to the OLD migrator by its immutable migrator(), is still recorded.
    const json = JSON.parse(fs.readFileSync(registry, "utf8"));
    delete json["31337"].StakingMigrator;
    fs.writeFileSync(registry, JSON.stringify(json, null, 2));
    await expect(script.deployStakingV3({ config, deployer: w.owner })).to.be.rejectedWith(
      new RegExp(`TransitionReceiver ${first.addresses.receiver}.*migrator ${first.addresses.migrator}`)
    );
  });

  // Review fix of 2026-12-10: a recorded staking contract is reused only when it runs Road to Mainnet
  // Staking with this run's reward token and penalty receiver; anything else stops the run.
  it("a rerun reuses a recorded staking contract only with the same reward token and penalty receiver", async function () {
    const first = await script.deployStakingV3({ config, deployer: w.owner });
    const again = await script.deployContracts({ chainId: 31337, deployer: w.owner, config });
    expect(again.pool.address).to.equal(first.addresses.pool, "the same values: reused");
    await expect(
      script.deployContracts({ chainId: 31337, deployer: w.owner, config: { ...config, penaltyReceiver: w.alice.address } })
    ).to.be.rejectedWith(new RegExp(`${first.addresses.pool} has the reward token .*not this run's.*NEW staking contract`, "s"));
    await expect(
      script.deployContracts({ chainId: 31337, deployer: w.owner, config: { ...config, rewardToken: w.alice.address } })
    ).to.be.rejectedWith(/not this run's/);
    await expect(
      script.deployContracts({ chainId: 31337, deployer: w.owner, config: { ...config, rewardTarget: "74999" } })
    ).to.be.rejectedWith(/rewardTarget\(\): on chain 75000000000 base units.*this run 74999000000 base units/s);
  });

  // Fix of 2026-12-15: a rerun with moved dates, another stake signer or another reward target used to
  // reuse the recorded contract and print this run's values as if they applied. Each difference stops it.
  describe("a rerun compares the dates, the signer and the reward target with the recorded contract", function () {
    const iso = (s) => new Date(Number(s) * 1000).toISOString();
    let first;

    beforeEach(async function () {
      first = await script.deployStakingV3({ config, deployer: w.owner });
    });

    it("an equal rerun still passes", async function () {
      await script.checkRecordedPool(first.addresses.pool, config);
      const again = await script.deployContracts({ chainId: 31337, deployer: w.owner, config });
      expect(again.pool.address).to.equal(first.addresses.pool);
    });

    it("a moved activation date stops the run and asks for new proxies", async function () {
      const moved = config.activationEpoch + 3600;
      const rejection = expect(
        script.checkRecordedPool(first.addresses.pool, { ...config, activationEpoch: moved })
      ).to.be.rejectedWith(
        new RegExp(
          `activationEpoch\\(\\): on chain ${config.activationEpoch} \\(${iso(config.activationEpoch)}\\), ` +
            `this run ${moved} \\(${iso(moved)}\\).*cannot change.*NEW proxies.*WeightedStakingPoolV3, ` +
            "V3BonusVault, StakingMigrator, TransitionReceiver",
          "s"
        )
      );
      await rejection;
    });

    it("a moved end date stops the run", async function () {
      const moved = config.endEpoch + 86400;
      await expect(
        script.deployContracts({ chainId: 31337, deployer: w.owner, config: { ...config, endEpoch: moved } })
      ).to.be.rejectedWith(
        new RegExp(`endEpoch\\(\\): on chain ${config.endEpoch} \\(${iso(config.endEpoch)}\\), this run ${moved}`)
      );
    });

    it("another stake signer stops the run and names setSigner", async function () {
      await expect(
        script.checkRecordedPool(first.addresses.pool, { ...config, stakeSigner: w.alice.address })
      ).to.be.rejectedWith(
        new RegExp(`signer\\(\\): on chain ${w.signer.address}, this run ${w.alice.address}.*timelock.*setSigner`, "s")
      );
    });

    it("another reward target stops the run and names setRewardTarget", async function () {
      await expect(
        script.checkRecordedPool(first.addresses.pool, { ...config, rewardTarget: "80000" })
      ).to.be.rejectedWith(
        /rewardTarget\(\): on chain 75000000000 base units.*this run 80000000000 base units.*timelock.*setRewardTarget/s
      );
    });

    it("several differences are all named in one error", async function () {
      const err = await script
        .checkRecordedPool(first.addresses.pool, {
          ...config,
          activationEpoch: config.activationEpoch + 1,
          endEpoch: config.endEpoch + 1,
          stakeSigner: w.alice.address,
          rewardTarget: "1",
        })
        .then(
          () => null,
          (e) => e
        );
      expect(err, "the run stops").to.be.an("error");
      for (const field of ["activationEpoch()", "endEpoch()", "signer()", "rewardTarget()"]) {
        expect(err.message).to.include(field);
      }
      expect(err.message).to.match(/NEW proxies/);
      expect(err.message).to.match(/setRewardTarget/);
      expect(err.message).to.match(/setSigner/);
    });
  });

  it("a rerun refuses a recorded staking contract that is not on the reward revision", async function () {
    const registry = path.join(scratch, "deployments.json");
    // The world's LP vault stands in for an earlier staking contract: no rewardToken().
    fs.writeFileSync(
      registry,
      JSON.stringify({ 31337: { WeightedStakingPoolV3: { address: config.lpVault } } }, null, 2)
    );
    await expect(script.deployStakingV3({ config, deployer: w.owner })).to.be.rejectedWith(
      /does not answer rewardToken\(\) \/ penaltyReceiver\(\) \/ rewardTarget\(\).*NEW staking contract/s
    );
    await expect(script.checkRecordedPool(config.lpVault, config)).to.be.rejectedWith(/earlier implementation/);
  });

  it("a migrator unlinked with setTransitionReceiver(0) is relinked with setTransitionReceiver", async function () {
    // w.migrator ran initializeTransition (reinitializer 2) and is owned by w.owner (the timelock here).
    await (await w.migrator.connect(w.owner).setTransitionReceiver(ethers.ZeroAddress)).wait();
    const addresses = {
      pool: await w.poolV3.getAddress(),
      bonusVault: await w.bonusVault.getAddress(),
      migrator: await w.migrator.getAddress(),
      receiver: await w.receiver.getAddress(),
    };
    const ops = await script.timelockOps({ addresses, lpVault: config.lpVault, timelock: w.owner.address });
    const link = ops.filter((o) => o.target === addresses.migrator);
    expect(link.map((o) => o.fn)).to.deep.equal(["setTransitionReceiver"]);
    expect(link[0].args).to.deep.equal([addresses.receiver]);
    // The op really runs: the owner sends it and the migrator is linked again.
    await (await w.migrator.connect(w.owner).setTransitionReceiver(addresses.receiver)).wait();
    expect(await w.migrator.transitionReceiver()).to.equal(addresses.receiver);
  });

  it("a migrator that never ran initializeTransition is linked with initializeTransition", async function () {
    const fresh = await deployProxy(
      "StakingMigrator",
      [config.lpVault, config.usdc, config.asset],
      [w.owner.address, await w.poolV3.getAddress(), await w.bonusVault.getAddress(), w.signer.address, 300, 953, 1800],
      w.owner
    );
    const addresses = {
      pool: await w.poolV3.getAddress(),
      bonusVault: await w.bonusVault.getAddress(),
      migrator: await fresh.getAddress(),
      receiver: await w.receiver.getAddress(),
    };
    const ops = await script.timelockOps({ addresses, lpVault: config.lpVault, timelock: w.owner.address });
    const link = ops.filter((o) => o.target === addresses.migrator);
    expect(link.map((o) => o.fn)).to.deep.equal(["initializeTransition"]);
    expect(link[0].args).to.deep.equal([addresses.receiver]);
  });

  it("reads V3_PENALTY_RECEIVER (required), V3_REWARD_TOKEN (default V3_USDC), V3_TRANSITION_DELIVERER and V3_MIGRATOR_IMPLEMENTATION", function () {
    const env = { ...process.env };
    try {
      Object.assign(process.env, {
        V3_ACTIVATION_EPOCH: "100",
        V3_END_EPOCH: "200",
        V3_STAKE_SIGNER: w.signer.address,
        V3_ASSET: config.asset,
        V3_USDC: config.usdc,
        V3_LP_VAULT: config.lpVault,
        V3_TIMELOCK: config.timelock,
      });
      delete process.env.V3_TRANSITION_DELIVERER;
      delete process.env.V3_MIGRATOR_IMPLEMENTATION;
      delete process.env.V3_PENALTY_RECEIVER;
      delete process.env.V3_REWARD_TOKEN;
      delete process.env.V3_REWARD_TARGET;
      expect(() => script.readConfig(31337)).to.throw(/V3_PENALTY_RECEIVER/);
      process.env.V3_PENALTY_RECEIVER = PENALTY_RECEIVER;
      expect(() => script.readConfig(31337)).to.throw(/Set V3_REWARD_TARGET/);
      process.env.V3_REWARD_TARGET = "0";
      expect(() => script.readConfig(31337)).to.throw(/positive amount/);
      process.env.V3_REWARD_TARGET = "75000";
      expect(script.readConfig(31337).rewardTarget).to.equal("75000");
      expect(script.readConfig(31337).rewardToken).to.equal(config.usdc, "the reward token defaults to V3_USDC");
      expect(script.readConfig(31337).penaltyReceiver).to.equal(PENALTY_RECEIVER);
      process.env.V3_REWARD_TOKEN = config.asset;
      expect(() => script.readConfig(31337)).to.throw(/must not be the staking token/);
      process.env.V3_REWARD_TOKEN = config.usdc;
      expect(script.readConfig(31337).deliverer).to.equal(ethers.ZeroAddress);
      expect(script.readConfig(31337).migratorImplementation).to.equal(null);
      process.env.V3_TRANSITION_DELIVERER = w.deliverer.address;
      process.env.V3_MIGRATOR_IMPLEMENTATION = w.stranger.address;
      expect(script.readConfig(31337).deliverer).to.equal(w.deliverer.address);
      expect(script.readConfig(31337).migratorImplementation).to.equal(w.stranger.address);
    } finally {
      for (const k of Object.keys(process.env)) if (!(k in env)) delete process.env[k];
      Object.assign(process.env, env);
    }
  });
});
