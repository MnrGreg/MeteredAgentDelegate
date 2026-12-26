// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/console2.sol";
import {MeteredAgentFixtures, MultiSettle, I3009} from "./MeteredAgentFixtures.sol";
import {MeteredAgentDelegate} from "../src/MeteredAgentDelegate.sol";
import {TwoLaneProfile} from "../src/TwoLaneProfile.sol";

/// @notice Settlement against Circle's Base Sepolia USDC.
contract MeteredAgentForkTest is MeteredAgentFixtures {
    address internal constant USDC = 0x036CbD53842c5426634e7929541eC2318f3dCF7e;
    bytes32 internal constant DOMAIN = 0x71f17a3b2ff373b803d70a5a07c046c1a2bc8e89c09ef722fcb047abe94c9818;

    address internal seller = makeAddr("seller");

    function setUp() public {
        vm.createSelectFork("base_sepolia");
        _deploy();
        assertEq(block.chainid, 84532);
        assertEq(I3009(USDC).DOMAIN_SEPARATOR(), DOMAIN);
        (bool nameOk, bytes memory nameRet) = USDC.staticcall(abi.encodeWithSignature("name()"));
        (bool verOk, bytes memory verRet) = USDC.staticcall(abi.encodeWithSignature("version()"));
        require(nameOk && verOk, "usdc metadata");
        assertEq(abi.decode(nameRet, (string)), "USDC");
        assertEq(abi.decode(verRet, (string)), "2");
    }

    function test_fork_fineAndCoarseLanesSettleExactAmounts() public {
        (address eoa,) = _funded(ROOT_PK, AGENT_PK);
        bytes32 fineNonce = _settle(USDC, eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        assertEq(I3009(USDC).balanceOf(seller), 7_000);
        assertTrue(I3009(USDC).authorizationState(eoa, fineNonce));
        assertEq(fineNonce, _nonce(vm.addr(AGENT_PK), USDC, 0, 0, TwoLaneProfile.FINE_Q));

        uint256 coarseValue = 4_200_000;
        bytes32 coarseNonce = _settle(USDC, eoa, AGENT_PK, 1, 0, 0, coarseValue, seller);
        assertEq(I3009(USDC).balanceOf(seller), 7_000 + coarseValue);
        assertEq(coarseNonce, _nonce(vm.addr(AGENT_PK), USDC, 1, 0, 4_500_000));
    }

    function test_fork_siblingRejectedInOneBlockAndMulticall() public {
        (address eoa,) = _funded(ROOT_PK, AGENT_PK);
        _settle(USDC, eoa, AGENT_PK, 0, 0, 0, 7_000, seller);

        bytes memory second = _transferCall(USDC, eoa, AGENT_PK, 0, 0, 0, 15_000, seller);
        (bool ok,) = USDC.call(second);
        assertFalse(ok);
        assertEq(I3009(USDC).balanceOf(seller), 7_000);

        (address eoa2,) = _funded(0xA11C2, 0xB0C);
        bytes[] memory calls = new bytes[](2);
        calls[0] = _transferCall(USDC, eoa2, 0xB0C, 0, 0, 0, 7_000, seller);
        calls[1] = _transferCall(USDC, eoa2, 0xB0C, 0, 0, 0, 15_000, seller);
        MultiSettle multi = new MultiSettle();
        (bool firstOk, bool secondOk) = multi.run(USDC, calls);
        assertTrue(firstOk);
        assertFalse(secondOk);
        assertEq(I3009(USDC).balanceOf(seller), 14_000);
    }

    function test_fork_rootIsUnconstrainedAndCancelSticksTheLane() public {
        (address eoa,) = _funded(ROOT_PK, AGENT_PK);
        _rootSettle(eoa, ROOT_PK, 1_500_000);
        _cancelIndexZero(eoa);
        (bool settled,) = USDC.call(_transferCall(USDC, eoa, AGENT_PK, 0, 0, 0, 7_000, seller));
        assertFalse(settled);
    }

    function test_fork_agentSettlementGas() public {
        (address rootEoa,) = _funded(0xA11C5, 0xB0F);
        uint256 rootGas = _rootSettle(rootEoa, 0xA11C5, 1_500_000);
        (address agentEoa,) = _funded(0xA11C4, 0xB0E);
        bytes memory callData = _transferCall(USDC, agentEoa, 0xB0E, 0, 0, 0, 7_000, seller);
        uint256 gasBefore = gasleft();
        (bool agentOk,) = USDC.call(callData);
        uint256 agentGas = gasBefore - gasleft();
        assertTrue(agentOk);
        console2.log("root settlement gas", rootGas);
        console2.log("agent settlement gas", agentGas);
        assertLt(agentGas, 300_000);
        assertLt(agentGas, rootGas + 150_000);
    }

    function _rootSettle(address eoa, uint256 rootPk, uint256 value) internal returns (uint256 used) {
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = keccak256(abi.encode("root-on-fork", eoa, value));
        bytes32 digest = _digest(USDC, eoa, seller, value, validAfter, validBefore, nonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rootPk, digest);
        uint256 gasBefore = gasleft();
        I3009(USDC)
            .transferWithAuthorization(eoa, seller, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v));
        used = gasBefore - gasleft();
    }

    function _cancelIndexZero(address eoa) internal {
        bytes32 agentNonce = _nonce(vm.addr(AGENT_PK), USDC, 0, 0, TwoLaneProfile.FINE_Q);
        bytes32 cancelStruct = keccak256(
            abi.encode(keccak256("CancelAuthorization(address authorizer,bytes32 nonce)"), eoa, agentNonce)
        );
        bytes32 cancelDigest = keccak256(abi.encodePacked(hex"1901", DOMAIN, cancelStruct));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, cancelDigest);
        I3009(USDC).cancelAuthorization(eoa, agentNonce, abi.encodePacked(r, s, v));
        assertTrue(I3009(USDC).authorizationState(eoa, agentNonce));
    }

    function test_fork_reserveFloorDoesNotRevertTheSignatureCheck() public {
        address eoa = _bind(ROOT_PK);
        address agent = vm.addr(AGENT_PK);
        deal(USDC, eoa, 20_000_000);
        _register(eoa, agent, USDC, 19_950_000, new address[](0));

        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = _nonce(agent, USDC, 0, 0, 100_000);
        bytes memory signature =
            _sign(USDC, eoa, seller, 100_000, validAfter, validBefore, nonce, AGENT_PK, 0, 0, 0);
        bytes32 digest = _digest(USDC, eoa, seller, 100_000, validAfter, validBefore, nonce);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(digest, signature), impl.FAIL());
        (bool ok,) = USDC.call(
            abi.encodeCall(
                I3009.transferWithAuthorization, (eoa, seller, 100_000, validAfter, validBefore, nonce, signature)
            )
        );
        assertFalse(ok);

        _settle(USDC, eoa, AGENT_PK, 0, 0, 0, 10_000, seller);
        assertEq(I3009(USDC).balanceOf(seller), 10_000);
        assertGe(I3009(USDC).balanceOf(eoa), 19_950_000);
    }

    function _funded(uint256 rootPk, uint256 agentPk) internal returns (address eoa, address agent) {
        eoa = _bind(rootPk);
        agent = vm.addr(agentPk);
        deal(USDC, eoa, 30_000_000);
        _register(eoa, agent, USDC, 0, new address[](0));
        assertEq(I3009(USDC).balanceOf(eoa), 30_000_000);
    }
}