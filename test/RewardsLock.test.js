const { expect } = require("chai");
const { ethers } = require("hardhat");
const { time } = require("@nomicfoundation/hardhat-network-helpers");
const TOKENS = (n) => ethers.parseEther(String(n));
describe("addRewards lock after first unstake", function () {
  it("reverts top-up after first unstake so equal stakers stay equal", async function () {
    const [owner, alice, bob] = await ethers.getSigners();
    const Mock = await ethers.getContractFactory("MockERC20");
    const token = await Mock.deploy("ASSET", "ASSET", TOKENS(100000));
    const reward = await Mock.deploy("USDC", "USDC", TOKENS(100000));
    const now = await time.latest();
    const Pool = await ethers.getContractFactory("StakingPool");
    const pool = await Pool.deploy(await token.getAddress(), await reward.getAddress(), now + 100, now + 100 + 86400);
    for (const u of [alice, bob]) {
      await token.transfer(u.address, TOKENS(100));
      await token.connect(u).approve(await pool.getAddress(), TOKENS(100));
      await pool.connect(u).stake(TOKENS(100));
    }
    
    await reward.approve(await pool.getAddress(), TOKENS(2000));
    await pool.addRewards(TOKENS(1000));
    await time.increaseTo(now + 100 + 86400 + 1);
    await pool.connect(alice).unstake();
    const aliceReward = await reward.balanceOf(alice.address);
    await expect(pool.addRewards(TOKENS(1000))).to.be.revertedWith("Rewards locked after first unstake");
    await pool.connect(bob).unstake();
    const bobReward = await reward.balanceOf(bob.address);
    console.log("alice", ethers.formatEther(aliceReward), "bob", ethers.formatEther(bobReward));
    expect(aliceReward).to.equal(TOKENS(500));
    expect(bobReward).to.equal(TOKENS(500));
  });
});
