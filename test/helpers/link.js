const { ethers, artifacts } = require("hardhat");

// Contract factory for contracts that link external libraries (e.g. MorphoLoopLib). Deploys and links the needed
// libraries on each call, so it still works after a fork test switches chains with helpers.reset.
// Without libraries it is the same as getContractFactory.
async function linkedFactory(name, signer) {
  const art = await artifacts.readArtifact(name);
  const libraries = {};
  for (const file of Object.values(art.linkReferences || {}))
    for (const lib of Object.keys(file)) {
      const c = await (await ethers.getContractFactory(lib, signer)).deploy();
      await c.waitForDeployment();
      libraries[lib] = await c.getAddress();
    }
  return ethers.getContractFactory(name, signer ? { signer, libraries } : { libraries });
}

module.exports = { linkedFactory };
