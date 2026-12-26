// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MeteredAgentDelegate} from "../src/MeteredAgentDelegate.sol";
import {TwoLaneProfile} from "../src/TwoLaneProfile.sol";

interface I3009 {
    function DOMAIN_SEPARATOR() external view returns (bytes32);
    function balanceOf(address account) external view returns (uint256);
    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;
    function cancelAuthorization(address authorizer, bytes32 nonce, bytes calldata signature) external;
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external;
    function transfer(address to, uint256 amount) external returns (bool);
}

contract MockUSDC is I3009 {
    bytes32 public constant CANCEL_AUTHORIZATION_TYPEHASH =
        keccak256("CancelAuthorization(address authorizer,bytes32 nonce)");

    bytes32 public DOMAIN_SEPARATOR;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(bytes32 => bool)) public authorizationState;

    constructor() {
        DOMAIN_SEPARATOR = keccak256("mock-usdc-domain");
    }

    function setDomain(bytes32 next) external {
        DOMAIN_SEPARATOR = next;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "balance");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }

    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external {
        _settle(from, to, value, validAfter, validBefore, nonce, signature, false);
    }

    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature
    ) external {
        require(msg.sender == to, "payee");
        _settle(from, to, value, validAfter, validBefore, nonce, signature, true);
    }

    function cancelAuthorization(address authorizer, bytes32 nonce, bytes calldata signature) external {
        require(!authorizationState[authorizer][nonce], "used");
        bytes32 structHash = keccak256(abi.encode(CANCEL_AUTHORIZATION_TYPEHASH, authorizer, nonce));
        bytes32 digest = keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, structHash));
        _accept(authorizer, digest, signature);
        authorizationState[authorizer][nonce] = true;
    }

    function _settle(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bytes calldata signature,
        bool receiveAuth
    ) internal {
        require(block.timestamp > validAfter, "not yet");
        require(block.timestamp < validBefore, "expired");
        require(!authorizationState[from][nonce], "used");
        bytes32 digest = _transferDigest(from, to, value, validAfter, validBefore, nonce, receiveAuth);
        _accept(from, digest, signature);
        authorizationState[from][nonce] = true;
        require(balanceOf[from] >= value, "balance");
        balanceOf[from] -= value;
        balanceOf[to] += value;
    }

    function _accept(address signer, bytes32 digest, bytes calldata signature) internal view {
        if (signer.code.length > 0) {
            require(
                MeteredAgentDelegate(payable(signer)).isValidSignature(digest, signature) == bytes4(0x1626ba7e), "sig"
            );
            return;
        }
        require(signature.length == 65, "sig");
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly ("memory-safe") {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        require(ecrecover(digest, v, r, s) == signer, "sig");
    }

    function _transferDigest(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        bool receiveAuth
    ) internal view returns (bytes32) {
        bytes32 typehash = receiveAuth
            ? keccak256(
                "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
            )
            : keccak256(
                "TransferWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
            );
        bytes32 structHash = keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce));
        return keccak256(abi.encodePacked(hex"1901", DOMAIN_SEPARATOR, structHash));
    }
}

/// @dev Exposes the internal sweep enumerator and envelope decoder.
contract MeteredAgentHarness is MeteredAgentDelegate {
    function points(uint256 before, uint256 quantum, uint256 window, uint256 cap)
        external
        pure
        returns (uint256[] memory)
    {
        return _points(before, quantum, window, cap);
    }

    function decode(bytes calldata blob) external view returns (bool ok, AgentEnvelope memory env) {
        try this.decodeEnvelope(blob) returns (AgentEnvelope memory decoded) {
            return (true, decoded);
        } catch {
            return (false, env);
        }
    }
}

contract MultiSettle {
    function run(address token, bytes[] calldata calls) external returns (bool firstOk, bool secondOk) {
        (firstOk,) = token.call(calls[0]);
        (secondOk,) = token.call(calls[1]);
    }
}

abstract contract MeteredAgentFixtures is Test {
    uint256 internal constant ROOT_PK = 0xA11CE;
    uint256 internal constant AGENT_PK = 0xB0B;
    uint256 internal constant MAX_WINDOW = 15 minutes;

    MeteredAgentDelegate internal impl;

    function _deploy() internal {
        impl = new MeteredAgentDelegate();
        uint256 dayStart = vm.getBlockTimestamp() / 1 days;
        vm.warp(dayStart * 1 days + 12 hours);
    }

    function _bind(uint256 pk) internal returns (address eoa) {
        eoa = vm.addr(pk);
        vm.signAndAttachDelegation(address(impl), pk);
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).ping();
        if (eoa.code.length != 23) {
            vm.etch(eoa, bytes.concat(hex"ef0100", bytes20(address(impl))));
        }
        require(eoa.code.length == 23, "delegation missing");
        require(
            MeteredAgentDelegate(payable(eoa)).ping() == MeteredAgentDelegate.ping.selector, "delegation inert"
        );
    }

    function _register(address eoa, address agent, address token, uint256 reserveWei, address[] memory payees)
        internal
    {
        MeteredAgentDelegate.AgentConfig memory cfg = TwoLaneProfile.config(
            token, uint64(vm.getBlockTimestamp() + 30 days), uint64(MAX_WINDOW), reserveWei, payees
        );
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).registerAgent(agent, cfg);
    }

    function _window() internal view returns (uint256 validAfter, uint256 validBefore) {
        validAfter = vm.getBlockTimestamp() - 1;
        validBefore = validAfter + 10 minutes;
    }

    function _rounded(uint256 before, uint256 value, uint256 quantum) internal view returns (uint256) {
        if (value == 0 || before % quantum != 0) return 0;
        if (before > type(uint256).max - value) return 0;
        uint256 rounded = impl.roundUpToGrid(before + value, quantum);
        return rounded;
    }

    function _sign(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint256 agentPk,
        uint8 lane,
        uint16 index,
        uint256 cumulativeBefore
    ) internal returns (bytes memory) {
        pay.token = token;
        pay.from = from;
        pay.to = to;
        pay.value = value;
        pay.validAfter = validAfter;
        pay.validBefore = validBefore;
        pay.nonce = nonce;
        pay.pk = agentPk;
        pay.lane = lane;
        pay.index = index;
        pay.cumulativeBefore = cumulativeBefore;
        pay.kind = 0;
        return _signStaged();
    }

    function _signStaged() internal view returns (bytes memory) {
        bytes32 typehash = pay.kind == 1
            ? impl.RECEIVE_WITH_AUTHORIZATION_TYPEHASH()
            : impl.TRANSFER_WITH_AUTHORIZATION_TYPEHASH();
        bytes32 digest = _digestOf(
            typehash, pay.token, pay.from, pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pay.pk, digest);
        MeteredAgentDelegate.AgentEnvelope memory env;
        env.token = pay.token;
        env.to = pay.to;
        env.value = pay.value;
        env.validAfter = pay.validAfter;
        env.validBefore = pay.validBefore;
        env.lane = pay.lane;
        env.index = pay.index;
        env.cumulativeBefore = pay.cumulativeBefore;
        env.kind = pay.kind;
        env.agentKey = vm.addr(pay.pk);
        env.agentSig = abi.encodePacked(r, s, v);
        return abi.encodePacked(bytes1(0x01), abi.encode(env));
    }

    function _digest(
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce
    ) internal view returns (bytes32) {
        return _digestOf(
            impl.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), token, from, to, value, validAfter, validBefore, nonce
        );
    }

    function _digestOf(
        bytes32 typehash,
        address token,
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce
    ) internal view returns (bytes32) {
        bytes32 structHash = keccak256(abi.encode(typehash, from, to, value, validAfter, validBefore, nonce));
        return keccak256(abi.encodePacked(hex"1901", I3009(token).DOMAIN_SEPARATOR(), structHash));
    }

    function _nonce(address agent, address token, uint8 lane, uint16 index, uint256 cumulativeAfter)
        internal
        view
        returns (bytes32)
    {
        return impl.computeNonce(agent, token, vm.getBlockTimestamp() / 1 days, lane, index, cumulativeAfter);
    }

    struct Pay {
        address token;
        address from;
        uint256 pk;
        uint8 lane;
        uint16 index;
        uint256 cumulativeBefore;
        uint256 value;
        address to;
        bytes32 nonce;
        uint256 validAfter;
        uint256 validBefore;
        uint8 kind;
    }

    Pay internal pay;

    function _remember(
        address token,
        address from,
        uint256 pk,
        uint8 lane,
        uint16 index,
        uint256 cumulativeBefore,
        uint256 value,
        address to
    ) internal {
        pay.token = token;
        pay.from = from;
        pay.pk = pk;
        pay.lane = lane;
        pay.index = index;
        pay.cumulativeBefore = cumulativeBefore;
        pay.value = value;
        pay.to = to;
        pay.kind = 0;
        uint256 quantum = lane == 0 ? TwoLaneProfile.FINE_Q : TwoLaneProfile.COARSE_Q;
        uint256 cumulativeAfter = impl.roundUpToGrid(cumulativeBefore + value, quantum);
        pay.nonce = _nonce(vm.addr(pk), token, lane, index, cumulativeAfter);
        (pay.validAfter, pay.validBefore) = _window();
    }

    function _settle(
        address token,
        address eoa,
        uint256 agentPk,
        uint8 lane,
        uint16 index,
        uint256 cumulativeBefore,
        uint256 value,
        address to
    ) internal returns (bytes32 nonce) {
        _remember(token, eoa, agentPk, lane, index, cumulativeBefore, value, to);
        nonce = pay.nonce;
        bytes memory signature = _signRemembered();
        I3009(pay.token)
            .transferWithAuthorization(
                pay.from, pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce, signature
            );
    }

    function _transferCall(
        address token,
        address eoa,
        uint256 agentPk,
        uint8 lane,
        uint16 index,
        uint256 cumulativeBefore,
        uint256 value,
        address to
    ) internal returns (bytes memory) {
        _remember(token, eoa, agentPk, lane, index, cumulativeBefore, value, to);
        bytes memory signature = _signRemembered();
        return abi.encodeCall(
            I3009.transferWithAuthorization,
            (pay.from, pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce, signature)
        );
    }

    function _signRemembered() internal view returns (bytes memory) {
        return _signStaged();
    }
}
