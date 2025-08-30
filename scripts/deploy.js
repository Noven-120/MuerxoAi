const hre = require("hardhat");
const { ethers } = hre;

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Deployer:", deployer.address);

  const TREASURY = process.env.TREASURY_ADDR; // multisig kamu
  if (!TREASURY) throw new Error("Set TREASURY_ADDR in .env");

  // 1) Deploy MRX
  const MRX = await ethers.getContractFactory("MRXToken");
  const mrx = await MRX.deploy(deployer.address);
  await mrx.waitForDeployment();
  console.log("MRX   :", mrx.target);

  // 2) Deploy Staking
  const Staking = await ethers.getContractFactory("Staking");
  const staking = await Staking.deploy(deployer.address, mrx.target);
  await staking.waitForDeployment();
  console.log("Stake :", staking.target);

  // 3) Deploy Gateway
  const Gateway = await ethers.getContractFactory("PaymentGateway");
  const gateway = await Gateway.deploy(deployer.address, mrx.target);
  await gateway.waitForDeployment();
  console.log("Gate  :", gateway.target);

  // 4) Deploy Policy
  const Policy = await ethers.getContractFactory("MonetaryPolicy");
  const policy = await Policy.deploy(deployer.address, mrx.target, TREASURY);
  await policy.waitForDeployment();
  console.log("Policy:", policy.target);

  // 5) Wire
  await (await policy.setGateway(gateway.target)).wait();
  await (await policy.setStaking(staking.target)).wait();
  await (await gateway.setMonetaryPolicy(policy.target)).wait();
  await (await gateway.setStaking(staking.target)).wait();

  // 6) Roles: allow policy to mint/burn
  const POLICY_ROLE = await mrx.MONETARY_POLICY_ROLE();
  if (!(await mrx.hasRole(POLICY_ROLE, policy.target))) {
    await (await mrx.grantRole(POLICY_ROLE, policy.target)).wait();
  }

  // 7) Params (whitepaper defaults): burn=1%, staking=1%, protocolFee=0%
  await (await gateway.setParams(100, 100, 0)).wait();

  // 8) Monetary params (can adjust later by governance)
  await (await policy.setParams(
    3600,                                  // epochLength: 1h
    ethers.parseEther("100000"),           // E_base/day
    1000,                                  // AIx_min
    3, 1, 2,                               // w1,w2,w3
    5000, 20000,                           // 0.5x .. 2.0x
    5                                      // B_max_bps (0.05%)
  )).wait();

  // 9) Genesis mint → Treasury (300,000,000 MRX)
  await (await policy.mintTo(TREASURY, ethers.parseEther("300000000"))).wait();

  console.log("All done.");
}

main().catch((e) => { console.error(e); process.exit(1); });
