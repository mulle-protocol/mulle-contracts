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
};
