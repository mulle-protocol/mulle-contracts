require('@nomicfoundation/hardhat-toolbox');

/** @type import('hardhat/config').HardhatUserConfig */
module.exports = {
  solidity: {
    version: '0.8.28',
    settings: {
      evmVersion: 'cancun',
      // Smallest bytecode: the spoke and hub facets sit close to the EIP-170 limit.
      optimizer: { enabled: true, runs: 1 },
      metadata: { bytecodeHash: 'none' },
    },
  },
  networks: {
    hardhat: {
      // Run local tests on cancun like the hub chain: later hardforks cap a tx at 2^24 gas, which would hide the
      // round close tests (up to about 40M gas per tx).
      hardfork: 'cancun',
    },
  },
};
