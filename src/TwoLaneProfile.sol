// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MeteredAgentDelegate} from "./MeteredAgentDelegate.sol";

/// @notice The Metered agent delegate two-lane registration for a 10 USDC daily account.
/// @dev Ratios, unchanged from the spec table:
///      - K = W / Q = 10 on both lanes
///      - caps 2.00 and 8.00 (1:4, 20% / 80%), ceiling 10.00
///      - quanta 0.01 and 0.50 (1:50)
///      Amounts are 6-decimal base units.
library TwoLaneProfile {
    uint256 internal constant FINE_Q = 10_000;
    uint256 internal constant FINE_W = 100_000;
    uint256 internal constant FINE_CAP = 2_000_000;
    uint16 internal constant FINE_MAX_INDEX = 199;

    uint256 internal constant COARSE_Q = 500_000;
    uint256 internal constant COARSE_W = 5_000_000;
    uint256 internal constant COARSE_CAP = 8_000_000;
    uint16 internal constant COARSE_MAX_INDEX = 15;

    uint256 internal constant ACCOUNT_CEILING = FINE_CAP + COARSE_CAP;

    function lanes() internal pure returns (MeteredAgentDelegate.LaneConfig[] memory out) {
        out = new MeteredAgentDelegate.LaneConfig[](2);
        out[0] = MeteredAgentDelegate.LaneConfig({
            maxIndex: FINE_MAX_INDEX, dailyCap: FINE_CAP, quantum: FINE_Q, window: FINE_W
        });
        out[1] = MeteredAgentDelegate.LaneConfig({
            maxIndex: COARSE_MAX_INDEX, dailyCap: COARSE_CAP, quantum: COARSE_Q, window: COARSE_W
        });
    }

    function config(
        address token,
        uint64 expiry,
        uint64 maxWindow,
        uint256 reserveWei,
        address[] memory payees
    ) internal pure returns (MeteredAgentDelegate.AgentConfig memory cfg) {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        cfg = MeteredAgentDelegate.AgentConfig({
            expiry: expiry,
            maxWindow: maxWindow,
            reserveWei: reserveWei,
            tokens: tokens,
            lanes: lanes(),
            payees: payees,
            targets: new address[](0)
        });
    }
}
