// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MeteredAgentFixtures, MockUSDC, I3009} from "./MeteredAgentFixtures.sol";
import {MeteredAgentDelegate} from "../src/MeteredAgentDelegate.sol";
import {TwoLaneProfile} from "../src/TwoLaneProfile.sol";

contract ApprovedTarget {
    uint256 public hits;

    function touch() external {
        hits += 1;
    }
}

contract MeteredAgentExecuteTest is MeteredAgentFixtures {
    MockUSDC internal token;
    address internal seller = makeAddr("seller");

    function setUp() public {
        _deploy();
        token = new MockUSDC();
    }

    function test_receiveTypehashAndKind() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        assertEq(
            impl.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
            keccak256(
                "ReceiveWithAuthorization(address from,address to,uint256 value,uint256 validAfter,uint256 validBefore,bytes32 nonce)"
            )
        );

        _remember(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        pay.kind = 1;
        bytes memory signature = _signStaged();
        bytes32 transferHash =
            _digest(address(token), eoa, seller, pay.value, pay.validAfter, pay.validBefore, pay.nonce);
        bytes32 receiveHash = _digestOf(
            impl.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
            address(token),
            eoa,
            seller,
            pay.value,
            pay.validAfter,
            pay.validBefore,
            pay.nonce
        );
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(transferHash, signature), impl.FAIL());
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(receiveHash, signature), impl.MAGIC());

        vm.prank(seller);
        token.receiveWithAuthorization(eoa, seller, pay.value, pay.validAfter, pay.validBefore, pay.nonce, signature);
        assertEq(token.balanceOf(seller), 7_000);
        assertTrue(token.authorizationState(eoa, pay.nonce));
    }

    function test_unknownKindIsRejected() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _remember(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        pay.kind = 2;
        bytes memory signature = _signStaged();
        bytes32 transferHash =
            _digest(address(token), eoa, seller, pay.value, pay.validAfter, pay.validBefore, pay.nonce);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(transferHash, signature), impl.FAIL());
    }

    function test_accountForwardsTransferReceiveAndCancel() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _remember(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        bytes memory signature = _signStaged();
        MeteredAgentDelegate account = MeteredAgentDelegate(payable(eoa));
        account.transferWithAuthorization(
            address(token), eoa, seller, pay.value, pay.validAfter, pay.validBefore, pay.nonce, signature
        );
        assertEq(token.balanceOf(seller), 7_000);
        assertTrue(account.authorizationState(address(token), eoa, pay.nonce));
        _forwardReceive(eoa);
        _forwardCancel(eoa);
    }

    function _forwardReceive(address eoa) internal {
        uint256 payerPk = 0xCAFE;
        address payer = vm.addr(payerPk);
        token.mint(payer, 20_000);
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 incoming = keccak256("incoming");
        bytes32 incomingHash = _digestOf(
            impl.RECEIVE_WITH_AUTHORIZATION_TYPEHASH(),
            address(token),
            payer,
            eoa,
            5_000,
            validAfter,
            validBefore,
            incoming
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(payerPk, incomingHash);
        MeteredAgentDelegate(payable(eoa))
            .receiveWithAuthorization(address(token), payer, eoa, 5_000, validAfter, validBefore, incoming, v, r, s);
        assertEq(token.balanceOf(eoa), 50_000_000 - 7_000 + 5_000);
    }

    function _forwardCancel(address eoa) internal {
        bytes32 cancelNonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 1, TwoLaneProfile.FINE_Q);
        bytes32 cancelHash = keccak256(
            abi.encodePacked(
                hex"1901",
                token.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(token.CANCEL_AUTHORIZATION_TYPEHASH(), eoa, cancelNonce))
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, cancelHash);
        MeteredAgentDelegate(payable(eoa))
            .cancelAuthorization(address(token), eoa, cancelNonce, abi.encodePacked(r, s, v));
        assertTrue(token.authorizationState(eoa, cancelNonce));
    }

    function test_executeMetersTheSameLaneRatiosIndependently() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);

        bytes memory move = abi.encodeCall(MockUSDC.transfer, (seller, 7_000));
        _executeTip(eoa, 0, 0, 7_000, move, 0, 0, TwoLaneProfile.FINE_Q, bytes4(0));
        _executeTip(eoa, 0, 0, 7_000, move, 0, 0, TwoLaneProfile.FINE_Q, MeteredAgentDelegate.BadNonce.selector);
        assertEq(token.balanceOf(seller), 14_000);
        uint256 day = vm.getBlockTimestamp() / 1 days;
        assertEq(
            MeteredAgentDelegate(payable(eoa)).executionSpent(vm.addr(AGENT_PK), address(token), 0, day),
            TwoLaneProfile.FINE_Q
        );

        _executeTip(eoa, 0, TwoLaneProfile.FINE_Q, 7_000, move, 0, 0, TwoLaneProfile.FINE_Q, bytes4(0));
        _executeTip(
            eoa,
            0,
            0,
            7_000,
            abi.encodeCall(MockUSDC.transfer, (seller, 1_001)),
            0,
            0,
            TwoLaneProfile.FINE_Q,
            MeteredAgentDelegate.BadAmount.selector
        );
        _executeTip(
            eoa,
            0,
            TwoLaneProfile.FINE_Q * 2,
            TwoLaneProfile.FINE_W + 1,
            abi.encodeCall(MockUSDC.transfer, (seller, 1)),
            0,
            0,
            TwoLaneProfile.FINE_Q,
            MeteredAgentDelegate.BadAmount.selector
        );
    }

    function test_sharedCapOnOneLane() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 first = 1_500_000;
        uint256 transfer = 4_000_000;
        uint256 second = 2_000_000;
        _settle(address(token), eoa, AGENT_PK, 1, 0, 0, first, seller);

        vm.expectRevert(MeteredAgentDelegate.BadAmount.selector);
        this.coarseBudget(eoa, 0, 0, 0);

        (uint256 spent, uint256 settled, uint256 remaining) = this.coarseBudget(eoa, 0, 0, first);
        assertEq(spent, 0);
        assertEq(settled, first);
        assertEq(remaining, TwoLaneProfile.COARSE_CAP - first);

        bytes memory move = abi.encodeCall(MockUSDC.transfer, (seller, transfer));
        _executeTip(eoa, 1, 0, transfer, move, 0, 0, first, bytes4(0));
        (spent, settled, remaining) = this.coarseBudget(eoa, 0, 0, first);
        assertEq(spent, transfer);
        assertEq(settled, first);
        assertEq(remaining, TwoLaneProfile.COARSE_CAP - first - transfer);

        _remember(address(token), eoa, AGENT_PK, 1, 1, first, 4_000_000, seller);
        bytes memory tooBig = _signStaged();
        bytes32 tooBigHash =
            _digest(address(token), eoa, seller, pay.value, pay.validAfter, pay.validBefore, pay.nonce);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(tooBigHash, tooBig), impl.FAIL());

        _settle(address(token), eoa, AGENT_PK, 1, 1, first, second, seller);
        (spent, settled, remaining) = this.coarseBudget(eoa, 1, first, first + second);
        assertEq(spent, transfer);
        assertEq(settled, first + second);
        assertEq(remaining, TwoLaneProfile.COARSE_CAP - first - transfer - second);
        assertEq(token.balanceOf(seller), first + transfer + second);
    }

    function coarseBudget(address eoa, uint16 index, uint256 before, uint256 after_)
        external
        view
        returns (uint256 spent, uint256 settled, uint256 remaining)
    {
        return MeteredAgentDelegate(payable(eoa)).laneBudget(vm.addr(AGENT_PK), address(token), 1, index, before, after_);
    }

    function test_executeRejectsApprovalSelfCallAndOverspend() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _execute(
            eoa,
            0,
            10_000,
            abi.encodeWithSelector(bytes4(0x095ea7b3), seller, uint256(1)),
            MeteredAgentDelegate.BadCall.selector
        );

        MeteredAgentDelegate.Call[] memory calls = new MeteredAgentDelegate.Call[](1);
        calls[0].target = eoa;
        calls[0].data = abi.encodeWithSelector(MeteredAgentDelegate.ping.selector);
        _executeCalls(eoa, 0, 10_000, calls, MeteredAgentDelegate.BadCall.selector);

        _execute(
            eoa,
            0,
            10_000,
            abi.encodeCall(MockUSDC.transfer, (seller, 20_000)),
            MeteredAgentDelegate.Overspend.selector
        );
        assertEq(token.balanceOf(seller), 0);

        vm.deal(eoa, 1 ether);
        MeteredAgentDelegate.Call[] memory ethCalls = new MeteredAgentDelegate.Call[](1);
        ethCalls[0].target = address(token);
        ethCalls[0].value = 1;
        _executeEth(eoa, ethCalls, 1 ether);
        assertEq(eoa.balance, 1 ether);
        assertEq(seller.balance, 0);

        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).revokeAgent(vm.addr(AGENT_PK));
        _execute(
            eoa, 0, 7_000, abi.encodeCall(MockUSDC.transfer, (seller, 7_000)), MeteredAgentDelegate.AgentRevokedErr.selector
        );
    }

    function test_executeAllowsOnlyListedTokensAndApprovedTargets() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        ApprovedTarget approved = new ApprovedTarget();

        MeteredAgentDelegate.Call[] memory calls = new MeteredAgentDelegate.Call[](1);
        calls[0].target = address(approved);
        calls[0].data = abi.encodeCall(ApprovedTarget.touch, ());
        _executeCalls(eoa, 0, 0, calls, MeteredAgentDelegate.BadCall.selector);
        assertEq(approved.hits(), 0);

        address[] memory targets = new address[](1);
        targets[0] = address(approved);
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).setTargets(vm.addr(AGENT_PK), targets);
        assertTrue(MeteredAgentDelegate(payable(eoa)).targetAllowed(vm.addr(AGENT_PK), address(approved)));
        assertTrue(MeteredAgentDelegate(payable(eoa)).targetAllowed(vm.addr(AGENT_PK), address(token)));

        _executeCalls(eoa, 0, 0, calls, bytes4(0));
        assertEq(approved.hits(), 1);

        vm.expectRevert(MeteredAgentDelegate.NotRoot.selector);
        MeteredAgentDelegate(payable(eoa)).setTargets(vm.addr(AGENT_PK), new address[](0));
    }

    function _open(uint256 rootPk, uint256 agentPk) internal returns (address eoa, address agent) {
        eoa = _bind(rootPk);
        agent = vm.addr(agentPk);
        _register(eoa, agent, address(token), 0, new address[](0));
    }

    function _execute(address eoa, uint256 cumulativeBefore, uint256 value, bytes memory data, bytes4 expect)
        internal
    {
        _executeTip(eoa, 0, cumulativeBefore, value, data, 0, 0, 0, expect);
    }

    function _executeTip(
        address eoa,
        uint8 lane,
        uint256 cumulativeBefore,
        uint256 value,
        bytes memory data,
        uint16 settledIndex,
        uint256 settledBefore,
        uint256 settledAfter,
        bytes4 expect
    ) internal {
        MeteredAgentDelegate.Call[] memory calls = new MeteredAgentDelegate.Call[](1);
        calls[0].target = address(token);
        calls[0].data = data;
        _executeCalls(eoa, lane, cumulativeBefore, value, calls, settledIndex, settledBefore, settledAfter, expect);
    }

    function _executeCalls(
        address eoa,
        uint256 cumulativeBefore,
        uint256 value,
        MeteredAgentDelegate.Call[] memory calls,
        bytes4 expect
    ) internal {
        _executeCalls(eoa, 0, cumulativeBefore, value, calls, 0, 0, 0, expect);
    }

    function _executeEth(address eoa, MeteredAgentDelegate.Call[] memory calls, uint256 ethLimit) internal {
        (uint256 validAfter, uint256 validBefore) = _window();
        MeteredAgentDelegate.ExecRequest memory request = MeteredAgentDelegate.ExecRequest({
            agentKey: vm.addr(AGENT_PK),
            token: address(token),
            lane: 0,
            nonce: keccak256(abi.encode("eth", calls, ethLimit)),
            cumulativeBefore: 0,
            value: 0,
            ethLimit: ethLimit,
            validAfter: validAfter,
            validBefore: validBefore,
            settledIndex: 0,
            settledBefore: 0,
            settledAfter: 0,
            calls: calls
        });
        bytes32 digest = MeteredAgentDelegate(payable(eoa)).executionDigest(request);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, digest);
        vm.expectRevert(MeteredAgentDelegate.EthLimit.selector);
        MeteredAgentDelegate(payable(eoa)).executeWithAgentSig(request, abi.encodePacked(r, s, v));
    }

    function _executeCalls(
        address eoa,
        uint8 lane,
        uint256 cumulativeBefore,
        uint256 value,
        MeteredAgentDelegate.Call[] memory calls,
        uint16 settledIndex,
        uint256 settledBefore,
        uint256 settledAfter,
        bytes4 expect
    ) internal {
        (uint256 validAfter, uint256 validBefore) = _window();
        MeteredAgentDelegate.ExecRequest memory request = MeteredAgentDelegate.ExecRequest({
            agentKey: vm.addr(AGENT_PK),
            token: address(token),
            lane: lane,
            nonce: keccak256(abi.encode(lane, cumulativeBefore, value, calls, settledAfter)),
            cumulativeBefore: cumulativeBefore,
            value: value,
            ethLimit: 0,
            validAfter: validAfter,
            validBefore: validBefore,
            settledIndex: settledIndex,
            settledBefore: settledBefore,
            settledAfter: settledAfter,
            calls: calls
        });
        bytes32 digest = MeteredAgentDelegate(payable(eoa)).executionDigest(request);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, digest);
        if (expect != bytes4(0)) vm.expectRevert(expect);
        MeteredAgentDelegate(payable(eoa)).executeWithAgentSig(request, abi.encodePacked(r, s, v));
    }
}

contract MeteredAgentPathForkTest is MeteredAgentFixtures {
    address internal constant USDC = 0x036CbD53842c5426634e7929541eC2318f3dCF7e;
    address internal seller = makeAddr("seller");

    function setUp() public {
        vm.createSelectFork("base_sepolia");
        _deploy();
        assertEq(block.chainid, 84532);
    }

    function test_fork_receiveAndExecuteOnUsdc() public {
        (address eoa,) = _funded(ROOT_PK, AGENT_PK);
        _receive(eoa, 7_000);
        assertEq(I3009(USDC).balanceOf(seller), 7_000);

        _executeUsdc(eoa, 0, 7_000);
        assertEq(I3009(USDC).balanceOf(seller), 14_000);
        uint256 day = vm.getBlockTimestamp() / 1 days;
        assertEq(
            MeteredAgentDelegate(payable(eoa)).executionSpent(vm.addr(AGENT_PK), USDC, 0, day), TwoLaneProfile.FINE_Q
        );

        _executeUsdc(eoa, TwoLaneProfile.FINE_Q, TwoLaneProfile.FINE_W + 1);
    }

    function _receive(address eoa, uint256 value) internal {
        _remember(USDC, eoa, AGENT_PK, 0, 0, 0, value, seller);
        pay.kind = 1;
        bytes memory signature = _signStaged();
        vm.prank(seller);
        I3009(USDC)
            .receiveWithAuthorization(eoa, seller, value, pay.validAfter, pay.validBefore, pay.nonce, signature);
    }

    function _executeUsdc(address eoa, uint256 cumulativeBefore, uint256 value) internal {
        MeteredAgentDelegate.Call[] memory calls = new MeteredAgentDelegate.Call[](1);
        calls[0].target = USDC;
        calls[0].data = abi.encodeWithSelector(bytes4(0xa9059cbb), seller, value > TwoLaneProfile.FINE_W ? 1 : value);
        (uint256 validAfter, uint256 validBefore) = _window();
        MeteredAgentDelegate.ExecRequest memory request = MeteredAgentDelegate.ExecRequest({
            agentKey: vm.addr(AGENT_PK),
            token: USDC,
            lane: 0,
            nonce: keccak256(abi.encode("fork-exec", cumulativeBefore, value)),
            cumulativeBefore: cumulativeBefore,
            value: value,
            ethLimit: 0,
            validAfter: validAfter,
            validBefore: validBefore,
            settledIndex: 0,
            settledBefore: 0,
            settledAfter: TwoLaneProfile.FINE_Q,
            calls: calls
        });
        bytes32 digest = MeteredAgentDelegate(payable(eoa)).executionDigest(request);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, digest);
        if (value > TwoLaneProfile.FINE_W) vm.expectRevert(MeteredAgentDelegate.BadAmount.selector);
        MeteredAgentDelegate(payable(eoa)).executeWithAgentSig(request, abi.encodePacked(r, s, v));
    }

    function _funded(uint256 rootPk, uint256 agentPk) internal returns (address eoa, address agent) {
        eoa = _bind(rootPk);
        agent = vm.addr(agentPk);
        deal(USDC, eoa, 30_000_000);
        _register(eoa, agent, USDC, 0, new address[](0));
        assertEq(I3009(USDC).balanceOf(eoa), 30_000_000);
    }
}
