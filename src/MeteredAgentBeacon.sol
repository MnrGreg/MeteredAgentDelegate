// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Beacon read by `MeteredAgentProxy`. This contract is a normal account.
///         Its storage is not the delegated EOA's storage.
interface IMeteredAgentBeacon {
    function implementation() external view returns (address);
}

/// @title Metered agent beacon
/// @notice Owner can replace the implementation used by every wallet delegated to
///         the proxy. That owner can point those wallets at code that moves tokens.
/// @dev The constructor arguments are part of the CREATE2 init code. `implementation_`
///      and `owner_` must be the same bytes on every chain or the beacon address changes.
///      A later `transferOwnership` changes storage only and does not move the address.
contract MeteredAgentBeacon is IMeteredAgentBeacon {
    address public implementation;
    address public owner;

    event Upgraded(address indexed implementation);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error ZeroAddress();
    error EmptyCode();

    constructor(address implementation_, address owner_) {
        if (implementation_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        if (implementation_.code.length == 0) revert EmptyCode();
        implementation = implementation_;
        owner = owner_;
        emit Upgraded(implementation_);
        emit OwnershipTransferred(address(0), owner_);
    }

    function upgradeTo(address newImplementation) external {
        if (msg.sender != owner) revert NotOwner();
        if (newImplementation == address(0)) revert ZeroAddress();
        if (newImplementation.code.length == 0) revert EmptyCode();
        implementation = newImplementation;
        emit Upgraded(newImplementation);
    }

    function transferOwnership(address newOwner) external {
        if (msg.sender != owner) revert NotOwner();
        if (newOwner == address(0)) revert ZeroAddress();
        emit OwnershipTransferred(owner, newOwner);
        owner = newOwner;
    }
}
