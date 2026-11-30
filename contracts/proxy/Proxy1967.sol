// SPDX-License-Identifier: MIT
// Based on OpenZeppelin Contracts ERC1967Proxy (proxy/ERC1967/ERC1967Proxy.sol), modified to add an upgrade admin.

pragma solidity ^0.8.21;

import { Proxy } from "@openzeppelin/contracts/proxy/Proxy.sol";
import { ERC1967Utils } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";

/**
 * @dev This contract implements an upgradeable proxy. It is upgradeable because calls are delegated to an
 * implementation address that can be changed. This address is stored in storage in the location specified by
 * https://eips.ethereum.org/EIPS/eip-1967[ERC-1967], so that it doesn't conflict with the storage layout of the
 * implementation behind the proxy.
 */
contract Proxy1967 is Proxy {
    modifier onlyAdmin() {
        require(msg.sender == _admin(), "Proxy: Not admin");
        _;
    }

    constructor(address _newAdmin) {
        require(_newAdmin != address(0), "Proxy: Admin cannot be zero address");

        ERC1967Utils.changeAdmin(_newAdmin);
    }

    function transferAdmin(address _newAdmin) external onlyAdmin {
        ERC1967Utils.changeAdmin(_newAdmin);
    }

    function upgradeToAndCall(address _newImplementation, bytes memory _data) external payable onlyAdmin {
        ERC1967Utils.upgradeToAndCall(_newImplementation, _data);
    }

    function upgradeTo(address _newImplementation) external onlyAdmin {
        ERC1967Utils.upgradeToAndCall(_newImplementation, bytes(""));
    }

    function getAdmin() external view returns (address) {
        return _admin();
    }


    function getImplementation() external view returns (address) {
        return _implementation();
    }

    function _admin() internal view returns (address) {
        return ERC1967Utils.getAdmin();
    }

    /**
     * @dev Returns the current implementation address.
     */
    function _implementation() internal view override returns (address) {
        return ERC1967Utils.getImplementation();
    }

    receive() external payable {}
}