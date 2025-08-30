// scripts/estimate.js
require("dotenv").config();
const hre = require("hardhat");
const { ethers, network } = hre;

const BNB_PRICE = Number(process.env.BNB_PRICE || "861");

function fmtBNB(num) {
  return Number(num).toFixed(6);
}

async function main() {
  const [deployer] = await ethers.getSigners();
  console.log("Estimator signer:", deployer.address);
  console.log("Network:", network.name);

  const MRX = await ethers.getContractFactory("MRXToken");
  const Staking = await ethers.getContractFactory("Staking");
  const Gateway = await ethers.getContractFactory("PaymentGateway");
  const Policy = await ethers.getContractFactory("MonetaryPolicy");

  let gasPrice;
  try {
    gasPrice = await ethers.provider.getGasPrice();
  } catch {
    gasPrice = ethers.parseUnits("5", "gwei");
  }
  console.log("Gas price:", ethers.formatUnits(gasPrice, "gwei"), "gwei");

  // === Deploy tx objects ===
  const txMRX     = MRX.getDeployTransaction(deployer.address);
  const txStaking = Staking.getDeployTransaction(deployer.address, ethers.ZeroAddress);
  const txGateway = Gateway.getDeployTransaction(deployer.address, ethers.ZeroAddress);
  const txPolicy  = Policy.getDeployTransaction(deployer.address, ethers.ZeroAddress, deployer.address);

  // === Estimate gas ===
  const gasMRX     = await ethers.provider.estimateGas({ ...txMRX, from: deployer.address });
  const gasStaking = await ethers.provider.estimateGas({ ...txStaking, from: deployer.address });
  const gasGateway = await ethers.provider.estimateGas({ ...txGateway, from: deployer.address });
  const gasPolicy  = await ethers.provider.estimateGas({ ...txPolicy, from: deployer.address });

  const gasDeployTotal = gasMRX + gasStaking + gasGateway + gasPolicy;

  // Wiring estimates (pakai angka konservatif, bukan full simulation)
  const wiringDetail = {
    setGateway:    80000n,
    setStakingPol: 80000n,
    setMonPol:     80000n,
    setStakingGat: 80000n,
    grantRole:     120000n,
    setParamsG:    140000n,
    setParamsP:    200000n,
    genesisMint:   80000n,
  };
  const gasWiringTotal = Object.values(wiringDetail).reduce((a,b)=>a+b,0n);

  const totalGas = gasDeployTotal + gasWiringTotal;

  // Costs
  const costBNB = (Number(totalGas) * Number(ethers.formatUnits(gasPrice, "gwei"))) / 1e9;
  console.log("\n== Gas Estimates ==");
  console.log("Deploy MRXToken      :", gasMRX.toString());
  console.log("Deploy Staking       :", gasStaking.toString());
  console.log("Deploy PaymentGateway:", gasGateway.toString());
  console.log("Deploy MonetaryPolicy:", gasPolicy.toString());
  console.log("Deploy TOTAL         :", gasDeployTotal.toString());

  console.log("\n-- Wiring (conservative est.) --");
  for (const [k,v] of Object.entries(wiringDetail)) {
    console.log(k.padEnd(16), ":", v.toString());
  }
  console.log("Wiring TOTAL         :", gasWiringTotal.toString());

  console.log("\n------------------------------");
  console.log("ALL-IN TOTAL GAS     :", totalGas.toString());
  console.log("Gas Price            :", ethers.formatUnits(gasPrice, "gwei"), "gwei");
  console.log("TOTAL COST           :", fmtBNB(costBNB), "BNB");

  if (BNB_PRICE > 0) {
    console.log("TOTAL COST (USD)     : $", (costBNB * BNB_PRICE).toFixed(2));
  }
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
