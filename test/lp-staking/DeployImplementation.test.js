const { expect } = require("chai");
const { deployOrderedPair } = require("./helpers/tokenOrder");
const { ethers, network, upgrades } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-toolbox/network-helpers");
const { Manifest } = require("@openzeppelin/upgrades-core");
const fs = require("fs");
const os = require("os");
const path = require("path");

const lpTimelock = require("../../scripts/lp-timelock");
const {
  IMPL_KINDS,
  UUPS_UNSAFE_ALLOW,
  resolveProxyAddress,
  pendingImplementationRecord,
  deployImplementation,
} = require("../../scripts/deploy-implementation");

/**
 * `scripts/deploy-implementation.js`, run against a stack this suite deploys itself.
 *
 * The script's one job is to put a NEW implementation of a live proxy on chain, validated
 * against that proxy's storage layout, and to hand the operator the two timelock commands
 * that activate it. Both halves are exercised here end to end, for each of the FIVE proxies
 * (vault, distributor, epoch registry, Overture token, zapper): the function deploys the
 * implementation, and the operation `scripts/lp-timelock.js` builds from the very same
 * arguments is scheduled, waited out and executed on a real `LPTimelock` — so what the
 * script PRINTS and what this suite SENDS are produced by one builder and cannot drift.
 *
 * Two things differ from a Sepolia run, and only two:
 *
 *   - the proxy address is passed in rather than looked up in `deployments.json`, because
 *     chain 31337 has no entry there. That is the script's own `IMPL_PROXY_ADDRESS` path,
 *     and the registry branch is covered by its error message below. The registry
 *     cross-check is exercised against a THROWAWAY registry file (`DEPLOYMENTS_FILE`); the
 *     tracked registry is never written to by this suite.
 *   - the "next revision" of each kind is its V2 mock (`LPStakingVaultV2Mock`,
 *     `RewardsDistributorV2Mock`, `LPEpochRegistryV2Mock`, `TokenOvertureV2Mock`,
 *     `LPZapperV2Mock`), handed in through the script's `contractName`. One Solidity source
 *     cannot be compiled at two revisions in one run, so a genuinely different implementation
 *     has to be a different contract. Each mock declares a `reinitializer(2)`, which is what
 *     `missing-initializer` in `unsafeAllowExtra` allows.
 *
 * The `hardhat-upgrades` manifest lands in the OS temp directory on a development chain
 * (os.tmpdir()/openzeppelin-upgrades/hardhat-31337-<instanceId>.json), never in the repo's
 * committed `.openzeppelin/`, so these runs leave nothing behind to clean up.
 */
describe("deploy-implementation.js", function () {
  let deployer, multisig, guardian, operatorSafe, voucherSigner, alice;
  let timelock, timelockAddr;
  let vault, vaultAddr, distributor, distributorAddr, registry, registryAddr;
  let overture, overtureAddr, zapper, zapperAddr;
  let assetToken, assetAddr, usdc, usdcAddr;
  let pool, poolAddr, nfpm, nfpmAddr, router, routerAddr;
  let token0, token1, token0Addr, token1Addr;

  const FEE = 3000;
  const TWAP_WINDOW = 600;
  const MAX_DEVIATION_TICKS = 500;
  const TICK_LOWER = -600;
  const TICK_UPPER = 600;
  const LIQUIDITY = 1_000_000n;
  const MIN_DELAY = 60n;
  const TOKENS = (n) => ethers.parseEther(String(n));
  const FAR_DEADLINE = 10n ** 12n;
  /// The pinned ERC-7201 base of `real.lp.storage.RewardsDistributor`; `asset` sits at base + 6.
  const DISTRIBUTOR_NAMESPACE = "0x111abb03172b09f746748b28040854f0c669e7caa9373080b8bbaa7c3af02e00";

  /// The V2 mocks are upgrades of an ALREADY-initialized proxy, so they declare no
  /// `initializer` of their own. Everything else is the script's own fixed flag list.
  const V2_UNSAFE_ALLOW_EXTRA = ["missing-initializer"];

  /// The one voucher type, for every reward token.
  const REWARD_CLAIM_TYPES = {
    RewardClaim: [
      { name: "token", type: "address" },
      { name: "user", type: "address" },
      { name: "cumulativeAmount", type: "uint256" },
      { name: "deadline", type: "uint256" },
    ],
  };

  /// One owner-tier operation, built by scripts/lp-timelock.js and sent by the multisig.
  /// The salt is the derived one, so this is byte-for-byte the call the printed command makes.
  async function scheduleAndExecute(target, fn, args) {
    const op = lpTimelock.buildOperation({ target, fn, args });
    await timelock
      .connect(multisig)
      .schedule(op.target, op.value, op.data, op.predecessor, op.salt, MIN_DELAY);
    await time.increase(Number(MIN_DELAY) + 1);
    return timelock
      .connect(multisig)
      .execute(op.target, op.value, op.data, op.predecessor, op.salt);
  }

  /// Fabricates a position NFT for `holder` and stakes it, so the vault has a ledger entry
  /// that has to survive the upgrade.
  async function stakePosition(holder) {
    await nfpm.mintFake(
      holder.address,
      token0Addr,
      token1Addr,
      FEE,
      TICK_LOWER,
      TICK_UPPER,
      LIQUIDITY,
      0n,
      0n
    );
    const tokenId = await nfpm.lastMintedId();
    await nfpm.connect(holder).approve(vaultAddr, tokenId);
    await vault.connect(holder).stake(tokenId);
    return tokenId;
  }

  /// A `RewardClaim` voucher for `token` signed by the distributor's signer, redeemed by
  /// `user`, so the per-token claim ledger has an entry that has to survive the upgrade.
  async function claim(user, token, cumulativeAmount) {
    const signature = await voucherSigner.signTypedData(
      {
        name: "RealLPRewards",
        version: "1",
        chainId: (await ethers.provider.getNetwork()).chainId,
        verifyingContract: distributorAddr,
      },
      REWARD_CLAIM_TYPES,
      { token, user: user.address, cumulativeAmount, deadline: FAR_DEADLINE }
    );
    return distributor.connect(user).claim(token, cumulativeAmount, FAR_DEADLINE, signature);
  }

  /**
   * A fresh copy of the script whose `deployments.json` is `registryFile`.
   *
   * `scripts/lib/pools.js` fixes its registry path when it is first required, from
   * `DEPLOYMENTS_FILE`. Re-requiring both modules with the variable set gives this one test
   * its own instance pointed at a throwaway file; the cache entries are dropped again
   * afterwards, so every other `require` in the run still gets the default path.
   */
  function scriptWithRegistry(registryFile) {
    const modules = ["../../scripts/lib/pools", "../../scripts/deploy-implementation"].map((m) =>
      require.resolve(m)
    );
    const previous = process.env.DEPLOYMENTS_FILE;
    process.env.DEPLOYMENTS_FILE = registryFile;
    try {
      for (const m of modules) delete require.cache[m];
      return require("../../scripts/deploy-implementation");
    } finally {
      if (previous === undefined) delete process.env.DEPLOYMENTS_FILE;
      else process.env.DEPLOYMENTS_FILE = previous;
      for (const m of modules) delete require.cache[m];
    }
  }

  beforeEach(async function () {
    [deployer, multisig, guardian, operatorSafe, voucherSigner, alice] = await ethers.getSigners();

    const Token = await ethers.getContractFactory("MockERC20Decimals");
    // The pair sorts in the order LP_TOKEN_ORDER names (helpers/tokenOrder.js).
    ({ usdc, asset: assetToken } = await deployOrderedPair(
      () => Token.deploy("Asset", "ASSET", 1_000_000n * 10n ** 18n, 18),
      () => Token.deploy("USD Coin", "USDC", 1_000_000n * 10n ** 6n, 6)
    ));
    usdcAddr = await usdc.getAddress();
    assetAddr = await assetToken.getAddress();

    // Uniswap sorts the pair ascending by address, so which of the two ends up as token0 is
    // an accident of deployment order; the vault and the zapper only ever see the sorted pair.
    const sorted = usdcAddr.toLowerCase() < assetAddr.toLowerCase() ? [usdc, assetToken] : [assetToken, usdc];
    [token0, token1] = sorted;
    token0Addr = await token0.getAddress();
    token1Addr = await token1.getAddress();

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
    // is its own admin — the production shape, and the one deploy-lp-staking.js deploys.
    const Timelock = await ethers.getContractFactory("LPTimelock");
    timelock = await Timelock.deploy(
      MIN_DELAY,
      [multisig.address],
      [multisig.address],
      ethers.ZeroAddress
    );
    timelockAddr = await timelock.getAddress();

    // All five proxies are born owned by the timelock, exactly as deploy-lp-staking.js leaves
    // them: no key ever holds the owner tier, so an upgrade can only be a scheduled operation.
    const Overture = await ethers.getContractFactory("TokenOverture");
    overture = await upgrades.deployProxy(
      Overture,
      ["Overture", "OVTR", timelockAddr, operatorSafe.address],
      { kind: "uups", unsafeAllow: UUPS_UNSAFE_ALLOW }
    );
    overtureAddr = await overture.getAddress();

    const Distributor = await ethers.getContractFactory("RewardsDistributor");
    distributor = await upgrades.deployProxy(
      Distributor,
      [
        timelockAddr,
        guardian.address,
        operatorSafe.address,
        voucherSigner.address,
        assetAddr, // the $ASSET mintRewardToken refuses
        [
          [assetAddr, true, true],
          [overtureAddr, false, true],
        ],
      ],
      { kind: "uups", unsafeAllow: UUPS_UNSAFE_ALLOW }
    );
    distributorAddr = await distributor.getAddress();

    const Registry = await ethers.getContractFactory("LPEpochRegistry");
    registry = await upgrades.deployProxy(Registry, [timelockAddr, operatorSafe.address], {
      kind: "uups",
      constructorArgs: [distributorAddr],
      unsafeAllow: UUPS_UNSAFE_ALLOW,
    });
    registryAddr = await registry.getAddress();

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
      {
        kind: "uups",
        constructorArgs: [nfpmAddr, poolAddr, token0Addr, token1Addr, FEE, routerAddr],
        unsafeAllow: UUPS_UNSAFE_ALLOW,
      }
    );
    vaultAddr = await vault.getAddress();

    const Zapper = await ethers.getContractFactory("LPZapper");
    zapper = await upgrades.deployProxy(
      Zapper,
      [timelockAddr, operatorSafe.address, TWAP_WINDOW, MAX_DEVIATION_TICKS],
      {
        kind: "uups",
        constructorArgs: [
          vaultAddr,
          nfpmAddr,
          poolAddr,
          token0Addr,
          token1Addr,
          FEE,
          routerAddr,
          usdcAddr,
          assetAddr,
        ],
        unsafeAllow: UUPS_UNSAFE_ALLOW,
      }
    );
    zapperAddr = await zapper.getAddress();

    // The token above is born the way Sepolia stack #6 was — the operator as its minter — and
    // the timelock now moves the minter to the distributor PROXY: the second operation of the
    // 2026-10-07 activation (scripts/README.md, "Activating mintRewardToken on a live stack").
    // From here on the operator mints only through RewardsDistributor.mintRewardToken.
    await scheduleAndExecute(overtureAddr, "setMinter", [distributorAddr]);

    // Funding, the way the operator does it: $OVTR minted INTO the distributor through
    // mintRewardToken, $ASSET transferred into it. Claims pay out of these balances.
    await distributor.connect(operatorSafe).mintRewardToken(overtureAddr, distributorAddr, TOKENS(1_000_000));
    await assetToken.transfer(distributorAddr, TOKENS(100_000));
  });

  // ─────────────────────────────────────────────────────────────
  describe("deploying a new implementation", function () {
    it("deploys a vault implementation the timelock upgrades onto, ledger intact", async function () {
      const tokenId = await stakePosition(alice);
      const before = await upgrades.erc1967.getImplementationAddress(vaultAddr);

      const result = await deployImplementation({
        kind: "LPStakingVault",
        proxyAddress: vaultAddr,
        contractName: "LPStakingVaultV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      // A real deploy, at a new address, with code on it.
      expect(result.reused).to.equal(false);
      expect(result.currentImplementation).to.equal(ethers.getAddress(before));
      expect(result.implementation).to.not.equal(result.currentImplementation);
      expect(await ethers.provider.getCode(result.implementation)).to.not.equal("0x");
      expect(result.codeSize).to.be.greaterThan(0);
      expect(result.deployTxHash).to.match(/^0x[0-9a-f]{64}$/);
      expect(result.blockNumber).to.be.a("number");

      // Read back off the live proxy, in constructor order, not from a hardcoded list.
      expect(result.constructorArgs).to.deep.equal([
        nfpmAddr,
        poolAddr,
        token0Addr,
        token1Addr,
        FEE,
        routerAddr,
      ]);

      // Nothing is live yet: the script sends the deploy and NOTHING else.
      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(before);
      expect(await vault.owner()).to.equal(timelockAddr);

      await expect(scheduleAndExecute(vaultAddr, "upgradeToAndCall", [result.implementation, "0x"]))
        .to.emit(vault, "Upgraded")
        .withArgs(result.implementation);

      expect(await upgrades.erc1967.getImplementationAddress(vaultAddr)).to.equal(
        result.implementation
      );

      const upgraded = await ethers.getContractAt("LPStakingVaultV2Mock", vaultAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.stakerOf(tokenId)).to.equal(alice.address);
      expect(await nfpm.ownerOf(tokenId)).to.equal(vaultAddr);
      expect(await upgraded.owner()).to.equal(timelockAddr);
      expect(await upgraded.guardian()).to.equal(guardian.address);
      expect(await upgraded.operator()).to.equal(operatorSafe.address);
      expect(await upgraded.twapWindow()).to.equal(TWAP_WINDOW);
      expect(await upgraded.maxTwapDeviationTicks()).to.equal(MAX_DEVIATION_TICKS);
      // The escrow link is ordinary proxy storage too, and it ships off.
      expect(await upgraded.bonusEscrow()).to.equal(ethers.ZeroAddress);

      // And the exit still works against the new code.
      await vault.connect(alice).unstake(tokenId);
      expect(await nfpm.ownerOf(tokenId)).to.equal(alice.address);
    });

    it("deploys a distributor implementation the timelock upgrades onto, per-token ledgers kept", async function () {
      await claim(alice, overtureAddr, TOKENS(100));
      await claim(alice, assetAddr, TOKENS(40));
      const before = await upgrades.erc1967.getImplementationAddress(distributorAddr);

      const result = await deployImplementation({
        kind: "RewardsDistributor",
        proxyAddress: distributorAddr,
        contractName: "RewardsDistributorV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      expect(result.reused).to.equal(false);
      expect(result.currentImplementation).to.equal(ethers.getAddress(before));
      expect(result.implementation).to.not.equal(result.currentImplementation);
      expect(await ethers.provider.getCode(result.implementation)).to.not.equal("0x");
      // No immutables: every reward token is proxy storage.
      expect(result.constructorArgs).to.deep.equal([]);
      expect(await upgrades.erc1967.getImplementationAddress(distributorAddr)).to.equal(before);

      await expect(
        scheduleAndExecute(distributorAddr, "upgradeToAndCall", [result.implementation, "0x"])
      )
        .to.emit(distributor, "Upgraded")
        .withArgs(result.implementation);

      expect(await upgrades.erc1967.getImplementationAddress(distributorAddr)).to.equal(
        result.implementation
      );

      const upgraded = await ethers.getContractAt("RewardsDistributorV2Mock", distributorAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.claimed(overtureAddr, alice.address)).to.equal(TOKENS(100));
      expect(await upgraded.claimed(assetAddr, alice.address)).to.equal(TOKENS(40));
      expect(await overture.balanceOf(alice.address)).to.equal(TOKENS(100));
      expect(await assetToken.balanceOf(alice.address)).to.equal(TOKENS(40));
      expect(await upgraded.rewardTokens()).to.deep.equal([assetAddr, overtureAddr]);
      const assetState = await upgraded.rewardToken(assetAddr);
      expect(assetState.registered).to.equal(true);
      expect(assetState.conditional).to.equal(true);
      expect(assetState.claimsEnabled).to.equal(true);
      expect(await upgraded.signer()).to.equal(voucherSigner.address);
      expect(await upgraded.owner()).to.equal(timelockAddr);
      expect(await upgraded.guardian()).to.equal(guardian.address);
      expect(await upgraded.operator()).to.equal(operatorSafe.address);

      // The EIP-712 domain is the proxy's own address, so a voucher signed after the upgrade
      // still spends against the same per-token ledger, and an old voucher stays a no-op.
      await claim(alice, overtureAddr, TOKENS(150));
      expect(await upgraded.claimed(overtureAddr, alice.address)).to.equal(TOKENS(150));
      await expect(claim(alice, assetAddr, TOKENS(40))).to.be.revertedWithCustomError(
        distributor,
        "NothingToClaim"
      );
    });

    it("activates mintRewardToken on a v1-state distributor: upgradeToAndCall(impl, initializeV2(asset)) through the timelock", async function () {
      // The live stack #6 shape before the activation: v1 never wrote the appended `asset` field
      // (ERC-7201 base + 6). Emulated by clearing that one slot — the only layout difference.
      const assetSlot = ethers.toBeHex(BigInt(DISTRIBUTOR_NAMESPACE) + 6n, 32);
      await network.provider.send("hardhat_setStorageAt", [distributorAddr, assetSlot, ethers.ZeroHash]);
      expect(await distributor.asset()).to.equal(ethers.ZeroAddress);

      // The reinitializer call travels as the upgrade's `data`, and the printed commands carry it.
      const upgradeData = distributor.interface.encodeFunctionData("initializeV2", [assetAddr]);
      const result = await deployImplementation({
        kind: "RewardsDistributor",
        proxyAddress: distributorAddr,
        contractName: "RewardsDistributorV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        upgradeData,
        deployer,
        quiet: true,
      });
      for (const command of [result.scheduleCommand, result.executeCommand]) {
        expect(command).to.include(`TIMELOCK_ARGS=${result.implementation},${upgradeData}`);
      }

      // `onlyOwner` holds inside the upgrade: the delegatecall keeps msg.sender = the timelock.
      const executed = scheduleAndExecute(distributorAddr, "upgradeToAndCall", [result.implementation, upgradeData]);
      await expect(executed).to.emit(distributor, "Upgraded").withArgs(result.implementation);
      await expect(executed).to.emit(distributor, "AssetSet").withArgs(assetAddr);

      // The post-checks of the runbook.
      expect(await upgrades.erc1967.getImplementationAddress(distributorAddr)).to.equal(result.implementation);
      expect(await distributor.asset()).to.equal(assetAddr);
      expect(await overture.minter()).to.equal(distributorAddr);
      expect(await distributor.owner()).to.equal(timelockAddr);
      expect(await distributor.operator()).to.equal(operatorSafe.address);
      await distributor.connect(operatorSafe).mintRewardToken(overtureAddr, alice.address, TOKENS(1));
      expect(await overture.balanceOf(alice.address)).to.equal(TOKENS(1));
      await expect(distributor.connect(operatorSafe).mintRewardToken(assetAddr, alice.address, TOKENS(1)))
        .to.be.revertedWithCustomError(distributor, "AssetNotMintable")
        .withArgs(assetAddr);

      // The reinitializer is spent: the same upgrade scheduled again (a fresh salt tag, so it is a
      // new operation) is refused by OpenZeppelin's reinitializer when it executes.
      const again = lpTimelock.buildOperation({
        target: distributorAddr,
        fn: "upgradeToAndCall",
        args: [result.implementation, upgradeData],
        tag: "again",
      });
      await timelock
        .connect(multisig)
        .schedule(again.target, again.value, again.data, again.predecessor, again.salt, MIN_DELAY);
      await time.increase(Number(MIN_DELAY) + 1);
      await expect(
        timelock.connect(multisig).execute(again.target, again.value, again.data, again.predecessor, again.salt)
      ).to.be.revertedWithCustomError(distributor, "InvalidInitialization");
    });

    it("deploys a registry implementation bound to the same distributor, schedule kept", async function () {
      const now = await time.latest();
      const startsAt = BigInt(Math.ceil((now + 3600) / 900) * 900);
      const endsAt = startsAt + 7n * 24n * 3600n;
      await registry
        .connect(operatorSafe)
        .scheduleEpoch(1n, startsAt, endsAt, [overtureAddr, assetAddr], [TOKENS(1000), TOKENS(30)]);

      const result = await deployImplementation({
        kind: "LPEpochRegistry",
        proxyAddress: registryAddr,
        contractName: "LPEpochRegistryV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      expect(result.reused).to.equal(false);
      // The one immutable, read back off the live proxy.
      expect(result.constructorArgs).to.deep.equal([distributorAddr]);

      await scheduleAndExecute(registryAddr, "upgradeToAndCall", [result.implementation, "0x"]);

      const upgraded = await ethers.getContractAt("LPEpochRegistryV2Mock", registryAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.distributor()).to.equal(distributorAddr);
      expect(await upgraded.epochCount()).to.equal(1n);
      expect(await upgraded.lastLiveId()).to.equal(1n);
      const epoch = await upgraded.epoch(1n);
      expect(epoch.startsAt).to.equal(startsAt);
      expect(epoch.endsAt).to.equal(endsAt);
      expect(await upgraded.epochAmount(1n, overtureAddr)).to.equal(TOKENS(1000));
      expect(await upgraded.epochAmount(1n, assetAddr)).to.equal(TOKENS(30));
      expect(await upgraded.epochTokens(1n)).to.deep.equal([overtureAddr, assetAddr]);
      expect(await upgraded.operator()).to.equal(operatorSafe.address);
      expect(await upgraded.owner()).to.equal(timelockAddr);
    });

    it("deploys an Overture token implementation the timelock upgrades onto, balances kept", async function () {
      await distributor.connect(operatorSafe).mintRewardToken(overtureAddr, alice.address, TOKENS(7));

      const result = await deployImplementation({
        kind: "TokenOverture",
        proxyAddress: overtureAddr,
        contractName: "TokenOvertureV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      expect(result.reused).to.equal(false);
      expect(result.constructorArgs).to.deep.equal([]);

      await scheduleAndExecute(overtureAddr, "upgradeToAndCall", [result.implementation, "0x"]);

      const upgraded = await ethers.getContractAt("TokenOvertureV2Mock", overtureAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.name()).to.equal("Overture");
      expect(await upgraded.symbol()).to.equal("OVTR");
      expect(await upgraded.balanceOf(alice.address)).to.equal(TOKENS(7));
      expect(await upgraded.balanceOf(distributorAddr)).to.equal(TOKENS(1_000_000));
      expect(await upgraded.minter()).to.equal(distributorAddr);
      expect(await upgraded.owner()).to.equal(timelockAddr);
    });

    it("deploys a zapper implementation carrying the nine immutables of the live one", async function () {
      const result = await deployImplementation({
        kind: "LPZapper",
        proxyAddress: zapperAddr,
        contractName: "LPZapperV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      expect(result.reused).to.equal(false);
      // Read back off the live proxy, in constructor order.
      expect(result.constructorArgs).to.deep.equal([
        vaultAddr,
        nfpmAddr,
        poolAddr,
        token0Addr,
        token1Addr,
        FEE,
        routerAddr,
        usdcAddr,
        assetAddr,
      ]);

      await scheduleAndExecute(zapperAddr, "upgradeToAndCall", [result.implementation, "0x"]);

      const upgraded = await ethers.getContractAt("LPZapperV2Mock", zapperAddr);
      expect(await upgraded.version()).to.equal(2n);
      expect(await upgraded.vault()).to.equal(vaultAddr);
      expect(await upgraded.usdc()).to.equal(usdcAddr);
      expect(await upgraded.asset()).to.equal(assetAddr);
      expect(await upgraded.owner()).to.equal(timelockAddr);
      expect(await upgraded.operator()).to.equal(operatorSafe.address);
      expect(await upgraded.twapWindow()).to.equal(TWAP_WINDOW);
      expect(await upgraded.maxTwapDeviationTicks()).to.equal(MAX_DEVIATION_TICKS);
    });

    it("cross-checks the zapper's immutables against its deployments.json entry", async function () {
      const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "lp-deployimpl-"));
      const registryFile = path.join(scratch, "deployments.json");
      const write = (entry) =>
        fs.writeFileSync(registryFile, JSON.stringify({ 31337: { LPZapper: entry } }, null, 2) + "\n");

      // A registry entry that agrees with the chain: the run reads the same nine values and,
      // with the same contract, resolves to the implementation the proxy already runs.
      write({ address: zapperAddr, vault: vaultAddr, usdc: usdcAddr, asset: assetAddr });
      const agreeing = scriptWithRegistry(registryFile);
      const result = await agreeing.deployImplementation({ kind: "LPZapper", deployer, quiet: true });
      expect(result.proxyAddress).to.equal(zapperAddr);
      expect(result.reused).to.equal(true);

      // A registry entry that names another USDC describes a different deployment: fatal.
      write({ address: zapperAddr, vault: vaultAddr, usdc: assetAddr, asset: assetAddr });
      const disagreeing = scriptWithRegistry(registryFile);
      await expect(
        disagreeing.deployImplementation({ kind: "LPZapper", deployer, quiet: true })
      ).to.be.rejectedWith(/disagrees with the LPZapper entry in deployments\.json[\s\S]*usdc/);

      fs.rmSync(scratch, { recursive: true, force: true });
    });

    it("prints the two timelock commands for the address it deployed", async function () {
      const result = await deployImplementation({
        kind: "LPStakingVault",
        proxyAddress: vaultAddr,
        contractName: "LPStakingVaultV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      for (const command of [result.scheduleCommand, result.executeCommand]) {
        expect(command).to.include("scripts/lp-timelock.js");
        expect(command).to.include("TIMELOCK_TARGET=LPStakingVault");
        expect(command).to.include("TIMELOCK_FN=upgradeToAndCall");
        expect(command).to.include(`TIMELOCK_ARGS=${result.implementation},0x`);
      }
      expect(result.scheduleCommand).to.include("TIMELOCK_ACTION=schedule");
      expect(result.executeCommand).to.include("TIMELOCK_ACTION=execute");

      // The operands in those commands are the ones lp-timelock.js turns into the operation,
      // so the printed line and the call this suite sends are the same operation id.
      const fromCommand = lpTimelock.buildOperation({
        target: vaultAddr,
        fn: "upgradeToAndCall",
        args: [result.implementation, "0x"],
      });
      expect(fromCommand.data).to.equal(
        vault.interface.encodeFunctionData("upgradeToAndCall", [result.implementation, "0x"])
      );
    });

    it("defaults the vault upgrade to initializeV2() on a pre-fix vault, which writes the hook gas defaults", async function () {
      // A vault on the 746b22c code (no gas fields): the live stack #6 / mainnet shape.
      const OldVault = await ethers.getContractFactory("LPStakingVaultPreListenerMock");
      const old = await upgrades.deployProxy(
        OldVault,
        [timelockAddr, guardian.address, operatorSafe.address, ethers.ZeroAddress, TWAP_WINDOW, MAX_DEVIATION_TICKS],
        {
          kind: "uups",
          constructorArgs: [nfpmAddr, poolAddr, token0Addr, token1Addr, FEE, routerAddr],
          unsafeAllow: UUPS_UNSAFE_ALLOW,
        }
      );
      const oldAddr = await old.getAddress();

      const result = await deployImplementation({ kind: "LPStakingVault", proxyAddress: oldAddr, deployer, quiet: true });
      const initV2 = vault.interface.encodeFunctionData("initializeV2", []);
      expect(result.upgradeData).to.equal(initV2);
      for (const command of [result.scheduleCommand, result.executeCommand]) {
        expect(command).to.include(`TIMELOCK_ARGS=${result.implementation},${initV2}`);
      }

      await scheduleAndExecute(oldAddr, "upgradeToAndCall", [result.implementation, initV2]);
      const upgraded = await ethers.getContractAt("LPStakingVault", oldAddr);
      expect(await upgraded.bonusHookGas()).to.equal(400_000n);
      expect(await upgraded.bonusListenerGas()).to.equal(1_000_000n);

      // A vault that already holds the allowances keeps the plain 0x default.
      const again = await deployImplementation({ kind: "LPStakingVault", proxyAddress: vaultAddr, deployer, quiet: true });
      expect(again.upgradeData).to.equal("0x");
    });

    it("records the implementation in the manifest with no transaction hash", async function () {
      const result = await deployImplementation({
        kind: "LPStakingVault",
        proxyAddress: vaultAddr,
        contractName: "LPStakingVaultV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      });

      // The committed `.openzeppelin/sepolia.json` is opened as the PARENT manifest by every
      // suite that forks Sepolia, and there an `impls` entry carrying a `txHash` is validated
      // with `eth_getTransactionByHash` against a chain pinned at an older block, which fails
      // the whole run. An entry without one is checked with `getCode` and, on a development
      // network, quietly redeployed. So the script strips the hash the plugin writes.
      const manifest = await Manifest.forNetwork(network.provider);
      const data = await manifest.read();
      const entries = Object.values(data.impls).filter(
        (impl) => impl && impl.address.toLowerCase() === result.implementation.toLowerCase()
      );

      expect(entries).to.have.lengthOf(1);
      expect(entries[0]).to.not.have.property("txHash");
      // Only the hash goes: the layout this file exists to archive is still there.
      expect(entries[0].layout.storage).to.be.an("array");

      // And the hash itself is not lost — the script still hands it back, which is what the
      // runbook records in deployments.json as `implementationTx`.
      expect(result.deployTxHash).to.match(/^0x[0-9a-f]{64}$/);
      expect(result.deployTxHash).to.have.lengthOf(66);
      expect(await ethers.provider.getTransaction(result.deployTxHash)).to.not.equal(null);
    });

    it("reuses an identical implementation instead of deploying a second copy, for all five", async function () {
      for (const [kind, proxyAddress] of [
        ["LPStakingVault", vaultAddr],
        ["RewardsDistributor", distributorAddr],
        ["LPEpochRegistry", registryAddr],
        ["TokenOverture", overtureAddr],
        ["LPZapper", zapperAddr],
      ]) {
        // Same contract, same constructor arguments, so the plugin's (bytecode, args) key
        // resolves to the implementation the proxy already runs: nothing is deployed, and the
        // script says there is nothing to upgrade to.
        const result = await deployImplementation({ kind, proxyAddress, deployer, quiet: true });

        expect(result.reused, kind).to.equal(true);
        expect(result.implementation, kind).to.equal(result.currentImplementation);
        expect(await upgrades.erc1967.getImplementationAddress(proxyAddress), kind).to.equal(
          result.implementation
        );
      }
    });

    it("deploys once for a second run of the same new implementation", async function () {
      const options = {
        kind: "LPStakingVault",
        proxyAddress: vaultAddr,
        contractName: "LPStakingVaultV2Mock",
        unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
        deployer,
        quiet: true,
      };

      const first = await deployImplementation(options);
      const second = await deployImplementation(options);

      expect(first.reused).to.equal(false);
      expect(second.reused).to.equal(true);
      expect(second.implementation).to.equal(first.implementation);
      expect(second.currentImplementation).to.equal(first.currentImplementation);
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("inputs", function () {
    it("knows exactly the five LP proxies, the ApeBond escrow, the three staking v3 proxies and the transition receiver", function () {
      expect(IMPL_KINDS).to.deep.equal([
        "LPStakingVault",
        "RewardsDistributor",
        "LPEpochRegistry",
        "TokenOverture",
        "LPZapper",
        "BonusEscrow",
        "WeightedStakingPoolV3",
        "V3BonusVault",
        "StakingMigrator",
        "TransitionReceiver",
      ]);
      expect(require("../../scripts/deploy-implementation").CONSTRUCTOR_SOURCES.TransitionReceiver).to.deep.equal({
        getters: ["migrator"],
        registryKeys: ["migrator"],
      });
      // The escrow's two immutables are read back off the live proxy, in constructor order,
      // and both are cross-checked against its registry entry.
      const { CONSTRUCTOR_SOURCES } = require("../../scripts/deploy-implementation");
      expect(CONSTRUCTOR_SOURCES.BonusEscrow).to.deep.equal({
        getters: ["bonusToken", "vault"],
        registryKeys: ["bonusToken", "vault"],
      });
    });

    it("rejects a target that is not one of the five proxies", async function () {
      await expect(
        deployImplementation({ kind: "LPTimelock", proxyAddress: vaultAddr, deployer, quiet: true })
      ).to.be.rejectedWith(`IMPL_TARGET must be one of ${IMPL_KINDS.join(", ")}`);
    });

    it("names the override when the chain has no entry in deployments.json", async function () {
      // Chain 31337 is in no registry, which is the lookup's whole failure mode: say which
      // variable answers it rather than carrying an undefined address forward.
      await expect(
        deployImplementation({ kind: "LPStakingVault", deployer, quiet: true })
      ).to.be.rejectedWith(/No LPStakingVault recorded for chain 31337 .*IMPL_PROXY_ADDRESS/s);

      expect(() => resolveProxyAddress(31337, "RewardsDistributor", undefined)).to.throw(
        /IMPL_PROXY_ADDRESS/
      );
      expect(resolveProxyAddress(31337, "RewardsDistributor", distributorAddr)).to.equal(
        distributorAddr
      );
    });

    // BonusEscrow's constructor refuses a pool that cannot serve its 30-minute mean.
    it("refuses a BonusEscrow implementation on a pool that cannot serve 30 minutes, before sending anything", async function () {
      const escrow = await upgrades.deployProxy(
        await ethers.getContractFactory("BonusEscrow"),
        [timelockAddr, ethers.ZeroAddress],
        { kind: "uups", constructorArgs: [assetAddr, vaultAddr], unsafeAllow: UUPS_UNSAFE_ALLOW }
      );
      const run = async () =>
        deployImplementation({
          kind: "BonusEscrow",
          proxyAddress: await escrow.getAddress(),
          contractName: "BonusEscrowV2Mock",
          unsafeAllowExtra: V2_UNSAFE_ALLOW_EXTRA,
          deployer,
          quiet: true,
        });

      const nonce = await ethers.provider.getTransactionCount(deployer.address);
      await pool.connect(alice).setObservationCardinality(301);
      await expect(run()).to.be.rejectedWith(
        new RegExp(`pool ${poolAddr} has 301 observation slots.*needs at least 1801.*nothing was sent`, "s")
      );
      await pool.connect(alice).setObservationCardinality(1801);
      await pool.connect(alice).setHistorySeconds(1799);
      await expect(run()).to.be.rejectedWith(/observe\(\[1800, 0\]\) reverts.*nothing was sent/s);
      expect(await ethers.provider.getTransactionCount(deployer.address), "nothing was sent").to.equal(nonce);

      await pool.connect(alice).setHistorySeconds(1800);
      expect((await run()).reused).to.equal(false);
    });

    // Review fix of 2026-12-10: Road to Mainnet Staking needs NEW proxies. A staking contract is
    // refused when it is not on the reward revision or when it holds stakes.
    async function freshStakingPool() {
      const now = BigInt((await ethers.provider.getBlock("latest")).timestamp);
      const impl = await (await ethers.getContractFactory("WeightedStakingPoolV3", deployer)).deploy();
      const init = impl.interface.encodeFunctionData("initialize", [
        deployer.address,
        assetAddr,
        usdcAddr,
        now,
        now + 90n * 86400n,
        voucherSigner.address,
        "0xD6719Ce10F1b499Bd8FE022AB045b991b996dA6a",
        75_000n * 10n ** 6n,
      ]);
      const proxy = await (await ethers.getContractFactory("LPProxy", deployer)).deploy(await impl.getAddress(), init);
      return ethers.getContractAt("WeightedStakingPoolV3", await proxy.getAddress(), deployer);
    }

    it("refuses the staking contract kind on a proxy that is not on the reward revision", async function () {
      // The LP vault stands in for an earlier implementation: it has no rewardToken().
      await expect(
        deployImplementation({ kind: "WeightedStakingPoolV3", proxyAddress: vaultAddr, deployer, quiet: true })
      ).to.be.rejectedWith(/does not answer rewardToken\(\).*NEW proxies/s);
    });

    // Second security review of 2026-12-10: an EMPTY proxy on the earlier reward revision (the
    // db26a15 code, `WeightedStakingPoolV3WeightedMock`) answers rewardToken() with USDC and holds no
    // stake, but has no reward target and no penalty receiver: it is refused too.
    it("refuses an empty staking contract on the earlier reward revision (no target, no penalty receiver)", async function () {
      const now = BigInt((await ethers.provider.getBlock("latest")).timestamp);
      const impl = await (await ethers.getContractFactory("WeightedStakingPoolV3WeightedMock", deployer)).deploy();
      const init = impl.interface.encodeFunctionData("initialize", [
        deployer.address,
        assetAddr,
        usdcAddr,
        now,
        now + 90n * 86400n,
        voucherSigner.address,
        false,
      ]);
      const proxy = await (await ethers.getContractFactory("LPProxy", deployer)).deploy(await impl.getAddress(), init);
      await expect(
        deployImplementation({ kind: "WeightedStakingPoolV3", proxyAddress: await proxy.getAddress(), deployer, quiet: true })
      ).to.be.rejectedWith(/does not answer rewardTarget\(\).*NEW proxies/s);
    });

    it("refuses the staking contract kind on a proxy that holds stakes", async function () {
      const stakingPool = await freshStakingPool();
      const { refuseStakingPoolUpgrade } = require("../../scripts/deploy-implementation");
      await refuseStakingPoolUpgrade(await stakingPool.getAddress()); // empty: allowed
      await (await stakingPool.setMigrator(deployer.address)).wait();
      await (await assetToken.connect(deployer).approve(await stakingPool.getAddress(), TOKENS(1))).wait();
      await (await stakingPool.stakeFor(alice.address, TOKENS(1))).wait();
      await expect(
        deployImplementation({
          kind: "WeightedStakingPoolV3",
          proxyAddress: await stakingPool.getAddress(),
          deployer,
          quiet: true,
        })
      ).to.be.rejectedWith(/holds stakes \(totalStaked\(\) = 1000000000000000000\).*NEW proxies/s);
    });

    it("refuses a proxy with no code", async function () {
      await expect(
        deployImplementation({
          kind: "LPStakingVault",
          proxyAddress: alice.address,
          deployer,
          quiet: true,
        })
      ).to.be.rejectedWith(/No contract code at LPStakingVault proxy/);
    });
  });

  // ─────────────────────────────────────────────────────────────
  describe("RECORD=1", function () {
    // The writer itself is `pools.recordDeployment`, which REPLACES an entry rather than
    // merging into it; this is the shape handed to it, and the only thing that decides
    // whether the rest of deployments.json survives the write.
    const entry = {
      address: "0x6Ed8b565A61807591616e42263D91eBfA67Ddd56",
      deployTx: "0x04c37e8dd0581542ef5e7b29b37cb710a58f0b2ccc723feb77d04209cb5d6d01",
      block: 11680396,
      implementation: "0xdA1FF637E277087404f08b26cc376Daf9C551aD8",
      owner: "0x591c51A6EE2ef571C44dF2339A7c92b57850C082",
    };

    it("appends the two pending keys and leaves every other field alone", function () {
      const { address, extra } = pendingImplementationRecord(entry, {
        implementation: "0x1111111111111111111111111111111111111111",
        block: 11700000,
      });

      expect(address).to.equal(entry.address);
      expect(extra.deployTx).to.equal(entry.deployTx);
      expect(extra.block).to.equal(entry.block);
      expect(extra.owner).to.equal(entry.owner);
      // The live implementation is NOT moved: the proxy still runs it until the timelock has
      // executed.
      expect(extra.implementation).to.equal(entry.implementation);
      expect(extra.pendingImplementation).to.equal("0x1111111111111111111111111111111111111111");
      expect(extra.pendingImplementationBlock).to.equal(11700000);

      // What `recordDeployment` writes is `{address, ...extra}` — the entry plus two keys,
      // and nothing removed.
      expect(Object.keys({ address, ...extra })).to.deep.equal([
        ...Object.keys(entry),
        "pendingImplementation",
        "pendingImplementationBlock",
      ]);
      // The caller's entry is never mutated.
      expect(entry).to.not.have.property("pendingImplementation");
    });

    it("overwrites a pending implementation in place on a second run", function () {
      const first = pendingImplementationRecord(entry, {
        implementation: "0x1111111111111111111111111111111111111111",
        block: 11700000,
      });
      const second = pendingImplementationRecord(
        { address: first.address, ...first.extra },
        { implementation: "0x2222222222222222222222222222222222222222", block: 11700100 }
      );

      expect(second.extra.pendingImplementation).to.equal(
        "0x2222222222222222222222222222222222222222"
      );
      expect(second.extra.pendingImplementationBlock).to.equal(11700100);
      expect(Object.keys({ address: second.address, ...second.extra })).to.deep.equal(
        Object.keys({ address: first.address, ...first.extra })
      );
    });
  });
});
