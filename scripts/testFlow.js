// scripts/testFlow.js
require("dotenv").config();
const hre = require("hardhat");
const { ethers } = hre;

const ADDR = {
  MRX:     process.env.MRX_ADDR,
  STAKING: process.env.STAKING_ADDR,
  GATEWAY: process.env.GATEWAY_ADDR,
  POLICY:  process.env.POLICY_ADDR,
};

const PROVIDER_ADDR = process.env.PROVIDER_ADDR; // opsional, kalau kosong pakai deployer
const WITH_BURN = process.env.WITH_BURN === "1"; // set 1 kalau kamu sudah patch policyBurnFrom()

function fmt(bn) {
  return Number(ethers.formatEther(bn)).toLocaleString("en-US", { maximumFractionDigits: 6 });
}

async function main() {
  let [deployer] = await ethers.getSigners();

  // ⚡ fix: override getNonce agar selalu sync dengan provider
  deployer = deployer.connect(ethers.provider);
  deployer.getNonce = async () => {
    return await ethers.provider.getTransactionCount(deployer.address, "latest");
  };

  console.log("Runner (deployer):", deployer.address);

  // sanity check
  for (const [k, v] of Object.entries(ADDR)) {
    if (!v) throw new Error(`ENV ${k}_ADDR belum diisi`);
  }

  // bind contracts ke signer
  const mrx     = await ethers.getContractAt("MRXToken",       ADDR.MRX,     deployer);
  const staking = await ethers.getContractAt("Staking",        ADDR.STAKING, deployer);
  const gateway = await ethers.getContractAt("PaymentGateway", ADDR.GATEWAY, deployer);
  const policy  = await ethers.getContractAt("MonetaryPolicy", ADDR.POLICY,  deployer);

  const providerAddr = PROVIDER_ADDR || deployer.address;

  console.log("\n== Addresses ==");
  console.log("MRX     :", ADDR.MRX);
  console.log("Staking :", ADDR.STAKING);
  console.log("Gateway :", ADDR.GATEWAY);
  console.log("Policy  :", ADDR.POLICY);
  console.log("Provider:", providerAddr);

  // set params: burn off (untuk deployment sekarang), staking-share 1%
  if (WITH_BURN) {
    console.log("\nSetting gateway params: burn=1%, staking=1%");
    await (await gateway.setParams(100, 100)).wait();
  } else {
    console.log("\nSetting gateway params: burn=0%, staking=1% (safe mode)");
    await (await gateway.setParams(0, 100)).wait();
  }

  // grant role ke deployer agar bisa policyMint langsung dari MRX
  const POLICY_ROLE = await mrx.MONETARY_POLICY_ROLE();
  if (!(await mrx.hasRole(POLICY_ROLE, deployer.address))) {
    console.log("Granting MONETARY_POLICY_ROLE to deployer…");
    await (await mrx.grantRole(POLICY_ROLE, deployer.address)).wait();
  }

  // balances awal
  const bal0 = await mrx.balanceOf(deployer.address);
  console.log("\n== Balances (awal) ==");
  console.log("Deployer MRX:", fmt(bal0));

  // 1) Mint 1000 MRX ke deployer
  console.log("\n1) Mint 1000 MRX ke deployer");
  await (await mrx.policyMint(deployer.address, ethers.parseEther("1000"))).wait();
  const bal1 = await mrx.balanceOf(deployer.address);
  console.log("Deployer MRX:", fmt(bal1));

  // 2) Stake 500 MRX
  console.log("\n2) Stake 500 MRX");
  await (await mrx.approve(staking.target, ethers.parseEther("500"))).wait();
  await (await staking.stake(ethers.parseEther("500"))).wait();
  const totalStaked = await staking.totalStaked();
  console.log("Total Staked:", fmt(totalStaked));

  // 3) Pay 100 MRX via Gateway
  console.log("\n3) Gateway.pay 100 MRX (apiCalls=5)");
  const beforePayer = await mrx.balanceOf(deployer.address);
  const beforeProv  = await mrx.balanceOf(providerAddr);
  await (await mrx.approve(gateway.target, ethers.parseEther("100"))).wait();
  await (await gateway.pay(providerAddr, ethers.parseEther("100"), 5, "test payment")).wait();
  const afterPayer = await mrx.balanceOf(deployer.address);
  const afterProv  = await mrx.balanceOf(providerAddr);

  if (WITH_BURN) {
    console.log(`Payer Δ: ${fmt(afterPayer - beforePayer)} MRX (ekspektasi ~ -2 MRX kalau payer=provider)`);
    console.log(`Prov  Δ: ${fmt(afterProv - beforeProv)} MRX (ekspektasi ~ +98 MRX)`);
  } else {
    console.log(`Payer Δ: ${fmt(afterPayer - beforePayer)} MRX (ekspektasi ~ -1 MRX kalau payer=provider)`);
    console.log(`Prov  Δ: ${fmt(afterProv - beforeProv)} MRX (ekspektasi ~ +99 MRX)`);
  }

  // 4) Jalankan 1 epoch emission
  console.log("\n4) policy.runEpoch()");
  await (await policy.runEpoch()).wait();
  console.log("Epoch minted. rewardPerTokenStored:", (await staking.rewardPerTokenStored()).toString());

  // 5) Claim reward staking
  console.log("\n5) staking.claim()");
  const beforeClaim = await mrx.balanceOf(deployer.address);
  await (await staking.claim()).wait();
  const afterClaim = await mrx.balanceOf(deployer.address);
  console.log("Reward claimed:", fmt(afterClaim - beforeClaim), "MRX");

  // Ringkasan akhir
  const balEnd = await mrx.balanceOf(deployer.address);
  const totalStakedEnd = await staking.totalStaked();
  console.log("\n== Summary ==");
  console.log("Deployer MRX akhir :", fmt(balEnd));
  console.log("Total Staked akhir :", fmt(totalStakedEnd));
  console.log("Done ✅");
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
