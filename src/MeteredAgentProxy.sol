// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IMeteredAgentBeacon} from "./MeteredAgentBeacon.sol";

/// @title Metered agent proxy
/// @notice EIP-7702 delegation target. The beacon address is an immutable in this
///         bytecode. A delegated EOA does not have this contract's storage, so an
///         ERC-1967 slot would be empty there.
/// @dev Wallets authorize this address, not the implementation and not the beacon.
///      The constructor argument is part of the CREATE2 init code and must be the
///      same beacon address on every chain.
contract MeteredAgentProxy {
    address private immutable _beacon;

    error ZeroAddress();
    error EmptyCode();

    constructor(address beacon_) {
        if (beacon_ == address(0)) revert ZeroAddress();
        if (beacon_.code.length == 0) revert EmptyCode();
        _beacon = beacon_;
    }

    function beacon() external view returns (address) {
        return _beacon;
    }

    fallback() external payable {
        _delegate();
    }

    receive() external payable {
        _delegate();
    }

    function _delegate() internal {
        address impl = IMeteredAgentBeacon(_beacon).implementation();
        assembly {
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}
