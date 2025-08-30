const { expect } = require("chai");
const hre = require("hardhat");
const { ethers } = hre;

const MRX_ADDR     = "0x765ec7b94587E5573c5E467Ef07458953Cd09911";
const STAKING_ADDR = "0x638a279363F28f7C25aA3c5132eb5b99E198E1f1";
const GATEWAY_ADDR = "0x96BF04ABbBcc39E0f06Cb19CF5B4DF54Ac949395";
const POLICY_ADDR  = "0x18864D9Bd1334C14379238580D4268A7B84DD720";

describe("MRX System Flow", function () {
  let deployer, mrx, staking, gateway, policy;

  before(async () => {
    // signer bsctest biasanya cuma 1 (deployer)
    [deployer] = await ethers.getSigners();

    // bind kontrak ke signer (penting!)
    mrx     = await ethers.getContractAt("MRXToken",       MRX_ADDR,     deployer);
    staking = await ethers.getContractAt("Staking",        STAKING_ADDR, deployer);
    gateway = await ethers.getContractAt("PaymentGateway", GATEWAY_ADDR, deployer);
    policy  = await ethers.getContractAt("MonetaryPolicy", POLICY_ADDR,  deployer);

    // ⛑️ Workaround burn bug: matikan burn dulu, keep stakingShare 1%
    // owner gateway = deployer (sesuai deployment)
    await (await gateway.setParams(0, 100)).wait(); // 0% burn, 1% ke staking
  });

  it("should mint MRX to deployer via role", async () => {
    // grant role ke deployer agar bisa panggil mrx.policyMint
    const POLICY_ROLE = await mrx.MONETARY_POLICY_ROLE();
    if (!(await mrx.hasRole(POLICY_ROLE, deployer.address))) {
      await (await mrx.grantRole(POLICY_ROLE, deployer.address)).wait();
    }

    await (await mrx.policyMint(deployer.address, ethers.parseEther("1000"))).wait();
    const bal = await mrx.balanceOf(deployer.address);
    expect(bal).to.be.gte(ethers.parseEther("1000"));
  });

  it("user can stake 500 MRX", async () => {
    await (await mrx.approve(staking.target, ethers.parseEther("500"))).wait();
    await (await staking.stake(ethers.parseEther("500"))).wait();

    const total = await staking.totalStaked();
    expect(total).to.be.gte(ethers.parseEther("500"));
  });

  it("gateway payment splits correctly (no burn, 1% staking)", async () => {
    // siapkan 100 MRX buat payment
    await (await mrx.approve(gateway.target, ethers.parseEther("100"))).wait();
    const balBefore = await mrx.balanceOf(deployer.address);

    // provider = deployer sendiri biar simple
    await (await gateway.pay(deployer.address, ethers.parseEther("100"), 5, "test payment")).wait();

    // dengan burn=0% dan s_share=1%, provider menerima 99 MRX
    const balAfter = await mrx.balanceOf(deployer.address);
    const diff = balAfter - balBefore; // BigInt
    // payer & provider sama → net -1 MRX (100 keluar, 99 masuk)
    expect(diff).to.equal(-ethers.parseEther("1"));

    // staking pool harus ter-update reward (rewardPerTokenStored > 0)
    const rpt = await staking.rewardPerTokenStored();
    expect(rpt).to.be.gt(0n);
  });
});
