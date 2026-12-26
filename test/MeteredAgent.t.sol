// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MeteredAgentFixtures, MeteredAgentHarness, MockUSDC, I3009} from "./MeteredAgentFixtures.sol";
import {MeteredAgentDelegate} from "../src/MeteredAgentDelegate.sol";
import {TwoLaneProfile} from "../src/TwoLaneProfile.sol";

contract MeteredAgentTest is MeteredAgentFixtures {
    MockUSDC internal token;
    MeteredAgentHarness internal harness;
    address internal seller = makeAddr("seller");

    function setUp() public {
        _deploy();
        token = new MockUSDC();
        harness = new MeteredAgentHarness();
    }

    function test_storageNamespace() public view {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("metered.agent.delegate.v1")) - 1))
            & ~bytes32(uint256(0xff));
        assertEq(slot, impl.STORAGE_SLOT());
    }

    function test_usdcTypehash() public view {
        assertEq(
            impl.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(),
            0x7c7c6cdb67a18743f49ec6fa9b35f50d52ed05cbed4cc592e13b44501c1a2267
        );
    }

    function test_referenceProfileRatios() public {
        assertEq(TwoLaneProfile.FINE_W / TwoLaneProfile.FINE_Q, 10);
        assertEq(TwoLaneProfile.COARSE_W / TwoLaneProfile.COARSE_Q, 10);
        assertEq(TwoLaneProfile.COARSE_Q / TwoLaneProfile.FINE_Q, 50);
        assertEq(TwoLaneProfile.FINE_CAP * 4, TwoLaneProfile.COARSE_CAP);
        assertEq(TwoLaneProfile.ACCOUNT_CEILING, 10_000_000);
        assertEq(uint256(TwoLaneProfile.FINE_MAX_INDEX) + 1, TwoLaneProfile.FINE_CAP / TwoLaneProfile.FINE_Q);
        assertEq(uint256(TwoLaneProfile.COARSE_MAX_INDEX) + 1, TwoLaneProfile.COARSE_CAP / TwoLaneProfile.COARSE_Q);
        assertLe(TwoLaneProfile.FINE_W / TwoLaneProfile.FINE_Q, impl.MAX_SWEEP());

        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        MeteredAgentDelegate account = MeteredAgentDelegate(payable(eoa));
        address agent = vm.addr(AGENT_PK);
        MeteredAgentDelegate.LaneConfig memory fine = account.getLane(agent, 0);
        MeteredAgentDelegate.LaneConfig memory coarse = account.getLane(agent, 1);
        assertEq(fine.quantum, TwoLaneProfile.FINE_Q);
        assertEq(fine.window, TwoLaneProfile.FINE_W);
        assertEq(fine.dailyCap, TwoLaneProfile.FINE_CAP);
        assertEq(coarse.quantum, TwoLaneProfile.COARSE_Q);
        assertEq(coarse.dailyCap, TwoLaneProfile.COARSE_CAP);
        assertEq(uint256(account.payeeCount(agent)), 0);
    }

    function test_rejectsBadLaneConfig() public {
        address eoa = _bind(ROOT_PK);
        MeteredAgentDelegate.LaneConfig[] memory bad = TwoLaneProfile.lanes();
        bad[0].window = TwoLaneProfile.FINE_Q * (impl.MAX_SWEEP() + 1);
        bad[0].dailyCap = bad[0].window;
        _expectRegisterRevert(eoa, bad, MeteredAgentDelegate.BadLane.selector);

        bad = TwoLaneProfile.lanes();
        bad[0].window = TwoLaneProfile.FINE_Q + 1;
        _expectRegisterRevert(eoa, bad, MeteredAgentDelegate.BadLane.selector);

        bad = TwoLaneProfile.lanes();
        bad[0].window = bad[0].dailyCap + bad[0].quantum;
        bad[0].dailyCap = bad[0].window;
        // window == cap is legal; force window above cap without resizing cap.
        bad[0].dailyCap = TwoLaneProfile.FINE_CAP;
        bad[0].window = TwoLaneProfile.FINE_CAP + TwoLaneProfile.FINE_Q;
        _expectRegisterRevert(eoa, bad, MeteredAgentDelegate.BadLane.selector);
    }

    function test_onlyRootRegisters() public {
        address eoa = _bind(ROOT_PK);
        address agent = vm.addr(AGENT_PK);
        MeteredAgentDelegate.AgentConfig memory cfg =
            TwoLaneProfile.config(address(token), uint64(vm.getBlockTimestamp() + 1 days), uint64(MAX_WINDOW), 0, new address[](0));
        vm.expectRevert(MeteredAgentDelegate.NotRoot.selector);
        MeteredAgentDelegate(payable(eoa)).registerAgent(agent, cfg);

        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).registerAgent(agent, cfg);
        vm.prank(eoa);
        vm.expectRevert(MeteredAgentDelegate.AgentExists.selector);
        MeteredAgentDelegate(payable(eoa)).registerAgent(agent, cfg);
    }

    function test_finePaymentRoundsUpAndSettlesExactValue() public {
        (address eoa, address agent) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 value = 7_000;
        uint256 beforeBal = token.balanceOf(eoa);
        bytes32 nonce = _settle(address(token), eoa, AGENT_PK, 0, 0, 0, value, seller);
        assertEq(token.balanceOf(seller), value);
        assertEq(token.balanceOf(eoa), beforeBal - value);
        assertTrue(token.authorizationState(eoa, nonce));
        assertEq(nonce, _nonce(agent, address(token), 0, 0, TwoLaneProfile.FINE_Q));
    }

    function test_coarseLaneKeepsExactValueOnACoarserGrid() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 value = 4_200_000;
        bytes32 nonce = _settle(address(token), eoa, AGENT_PK, 1, 0, 0, value, seller);
        assertEq(token.balanceOf(seller), value);
        assertEq(nonce, _nonce(vm.addr(AGENT_PK), address(token), 1, 0, 4_500_000));
    }

    function test_lanesAreIndependentChains() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);

        // Lane B has not started, so its second link is blocked, and its first is open.
        _expectSigFail(eoa, 1, 1, 0, TwoLaneProfile.COARSE_Q);
        _settle(address(token), eoa, AGENT_PK, 1, 0, 0, TwoLaneProfile.COARSE_Q, seller);

        // Lane A continues from its own cumulative.
        _settle(address(token), eoa, AGENT_PK, 0, 1, TwoLaneProfile.FINE_Q, 7_000, seller);
        assertEq(token.balanceOf(seller), 7_000 + TwoLaneProfile.COARSE_Q + 7_000);
    }

    function test_siblingWithADifferentCumulativeIsRejected() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        bytes32 first = _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        bytes32 secondNonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 0, 2 * TwoLaneProfile.FINE_Q);
        assertTrue(first != secondNonce);

        (uint256 validAfter, uint256 validBefore) = _window();
        bytes memory signature = _sign(
            address(token),
            eoa,
            seller,
            15_000,
            validAfter,
            validBefore,
            secondNonce,
            AGENT_PK,
            0,
            0,
            0
        );
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "sig"));
        token.transferWithAuthorization(eoa, seller, 15_000, validAfter, validBefore, secondNonce, signature);
        assertEq(token.balanceOf(seller), 7_000);
    }

    function test_sameNonceReplayIsUsed() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 0, TwoLaneProfile.FINE_Q);
        bytes memory signature =
            _sign(address(token), eoa, seller, 7_000, validAfter, validBefore, nonce, AGENT_PK, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "used"));
        token.transferWithAuthorization(eoa, seller, 7_000, validAfter, validBefore, nonce, signature);
    }

    function test_outOfOrderAndWrongCumulativeFail() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _expectSigFail(eoa, 0, 1, TwoLaneProfile.FINE_Q, 7_000);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        _expectSigFail(eoa, 0, 2, TwoLaneProfile.FINE_Q, 7_000);
        _expectSigFail(eoa, 0, 1, 0, 7_000);
        _settle(address(token), eoa, AGENT_PK, 0, 1, TwoLaneProfile.FINE_Q, 7_000, seller);
    }

    function test_valueZeroAndOverWindowFail() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _expectDirectFail(eoa, 0, 0, 0, 0);
        _expectDirectFail(eoa, 0, 0, 0, TwoLaneProfile.FINE_W + 1);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, TwoLaneProfile.FINE_W, seller);
        assertEq(token.balanceOf(seller), TwoLaneProfile.FINE_W);
    }

    function test_dailyCapBoundary() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        // Same K = 10, with the window equal to the cap so the last quantum is the edge.
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).setLane(
            vm.addr(AGENT_PK),
            0,
            MeteredAgentDelegate.LaneConfig({maxIndex: 20, dailyCap: 100_000, quantum: 10_000, window: 100_000})
        );
        uint256 cap = 100_000;
        uint256 q = 10_000;
        uint256 before = cap - q;
        uint256 cursor;
        for (uint16 i; cursor < before; ++i) {
            _settle(address(token), eoa, AGENT_PK, 0, i, cursor, q, seller);
            cursor += q;
        }
        uint16 last = uint16(before / q);
        _expectDirectFail(eoa, 0, last, before, q + 1);
        _settle(address(token), eoa, AGENT_PK, 0, last, before, 1, seller);
        assertEq(token.balanceOf(seller), before + 1);
        _expectDirectFail(eoa, 0, last + 1, cap, 1);
    }

    function test_stalledLinkBlocksTheSuccessorUntilItSettles() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        _expectSigFail(eoa, 0, 1, TwoLaneProfile.FINE_Q, 7_000);

        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 0, TwoLaneProfile.FINE_Q);
        bytes memory stale =
            _sign(address(token), eoa, seller, 7_000, validAfter, validBefore, nonce, AGENT_PK, 0, 0, 0);
        vm.warp(vm.getBlockTimestamp() + 20 minutes);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "expired"));
        token.transferWithAuthorization(eoa, seller, 7_000, validAfter, validBefore, nonce, stale);

        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        _settle(address(token), eoa, AGENT_PK, 0, 1, TwoLaneProfile.FINE_Q, 7_000, seller);
    }

    function test_dayBindingAndReset() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 today = vm.getBlockTimestamp() / 1 days;
        uint256 start = (today + 1) * 1 days + 12 hours;
        uint256 validAfter = start - 1;
        uint256 validBefore = validAfter + 10 minutes;
        bytes32 tomorrowNonce = impl.computeNonce(vm.addr(AGENT_PK), address(token), today + 1, 0, 0, TwoLaneProfile.FINE_Q);
        bytes memory signature = _sign(
            address(token), eoa, seller, 7_000, validAfter, validBefore, tomorrowNonce, AGENT_PK, 0, 0, 0
        );
        bytes32 digest = _digest(address(token), eoa, seller, 7_000, validAfter, validBefore, tomorrowNonce);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(digest, signature), impl.FAIL());

        vm.warp(start);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(digest, signature), impl.MAGIC());
        token.transferWithAuthorization(eoa, seller, 7_000, validAfter, validBefore, tomorrowNonce, signature);

        vm.warp((today + 2) * 1 days + 12 hours);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(digest, signature), impl.FAIL());
    }

    function test_freshChainAfterMidnight() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 dayStart = vm.getBlockTimestamp() / 1 days * 1 days;
        vm.warp(dayStart + 1 days - 30 minutes);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        vm.warp(dayStart + 1 days + 30 minutes);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        assertEq(token.balanceOf(seller), 14_000);
    }

    function test_digestMustDescribeThisTransfer() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 0, TwoLaneProfile.FINE_Q);
        bytes memory signature =
            _sign(address(token), eoa, seller, 7_000, validAfter, validBefore, nonce, AGENT_PK, 0, 0, 0);
        _expectHash(eoa, signature, _digest(address(token), eoa, seller, 7_000, validAfter, validBefore, nonce), true);
        _expectHash(eoa, signature, _digest(address(token), eoa, address(0xBEEF), 7_000, validAfter, validBefore, nonce), false);
        _expectHash(eoa, signature, _digest(address(token), eoa, seller, 7_001, validAfter, validBefore, nonce), false);
        MockUSDC other = new MockUSDC();
        other.setDomain(keccak256("other-domain"));
        _expectHash(eoa, signature, _digest(address(other), eoa, seller, 7_000, validAfter, validBefore, nonce), false);
        _expectForeignDigest(eoa, address(token), seller, validAfter, validBefore, keccak256("permit2"));
        _expectForeignDigest(eoa, address(token), seller, validAfter, validBefore, keccak256("erc7710"));
    }

    function _expectHash(address eoa, bytes memory signature, bytes32 hash, bool accept) internal view {
        bytes4 got = MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, signature);
        assertEq(got, accept ? impl.MAGIC() : impl.FAIL());
    }

    function _expectForeignDigest(
        address eoa,
        address token_,
        address to,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 foreign
    ) internal view {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, foreign);
        MeteredAgentDelegate.AgentEnvelope memory env = MeteredAgentDelegate.AgentEnvelope({
            token: token_,
            to: to,
            value: 7_000,
            validAfter: validAfter,
            validBefore: validBefore,
            lane: 0,
            index: 0,
            cumulativeBefore: 0,
            kind: 0,
            agentKey: vm.addr(AGENT_PK),
            agentSig: abi.encodePacked(r, s, v)
        });
        _expectHash(eoa, abi.encodePacked(bytes1(0x01), abi.encode(env)), foreign, false);
    }

    function test_rootSignsAnyDigest_agentDoesNot() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        bytes32 hash = keccak256("permit2-or-cancel");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, hash);
        bytes memory rootSig = abi.encodePacked(r, s, v);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, rootSig), impl.MAGIC());
        assertEq(
            MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, abi.encodePacked(bytes1(0x00), rootSig)),
            impl.MAGIC()
        );
        (v, r, s) = vm.sign(AGENT_PK, hash);
        assertEq(
            MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, abi.encodePacked(r, s, v)), impl.FAIL()
        );
    }

    function test_highSAndShortDiscriminator() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        bytes32 hash = keccak256("root");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, hash);
        uint256 highS = uint256(s) > (impl.roundUpToGrid(1, 1))
            ? uint256(s)
            : 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A1;
        // Force a non-canonical s regardless of what vm.sign returned.
        bytes32 forced = bytes32(uint256(0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A1));
        bytes memory bad = abi.encodePacked(r, forced, v);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, bad), impl.FAIL());
        assertTrue(uint256(s) <= uint256(forced) || highS > 0);

        bytes memory sixtyFive = new bytes(65);
        for (uint256 i; i < 65; ++i) {
            sixtyFive[i] = bytes1(uint8(1));
        }
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, sixtyFive), impl.FAIL());
        assertEq(
            MeteredAgentDelegate(payable(eoa)).isValidSignature(hash, abi.encodePacked(bytes1(0x02), sixtyFive)),
            impl.FAIL()
        );
    }

    function test_revokeExpiryAllowlistAndReserve() public {
        address eoa = _bind(ROOT_PK);
        address agent = vm.addr(AGENT_PK);
        address[] memory payees = new address[](1);
        payees[0] = seller;
        token.mint(eoa, 50_000_000);
        _register(eoa, agent, address(token), 49_980_000, payees);

        _expectDirectFail(eoa, 0, 0, 0, 100_000);
        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);

        address stranger = makeAddr("stranger");
        _expectDirectFailTo(eoa, stranger, 0, 1, TwoLaneProfile.FINE_Q, 7_000);

        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).setPayees(agent, new address[](0));
        _settle(address(token), eoa, AGENT_PK, 0, 1, TwoLaneProfile.FINE_Q, 7_000, stranger);

        uint256 expiry = vm.getBlockTimestamp() + 30 days;
        vm.warp(expiry);
        _expectDirectFail(eoa, 0, 2, 2 * TwoLaneProfile.FINE_Q, 7_000);

        vm.warp(expiry - 1 days);
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).revokeAgent(agent);
        _expectDirectFail(eoa, 0, 2, 2 * TwoLaneProfile.FINE_Q, 7_000);
    }

    function test_cancelOneSiblingSticksTheIndex() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        bytes32 nonce = _nonce(vm.addr(AGENT_PK), address(token), 0, 0, TwoLaneProfile.FINE_Q);
        bytes32 cancelHash = keccak256(
            abi.encodePacked(
                hex"1901",
                token.DOMAIN_SEPARATOR(),
                keccak256(abi.encode(token.CANCEL_AUTHORIZATION_TYPEHASH(), eoa, nonce))
            )
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, cancelHash);
        token.cancelAuthorization(eoa, nonce, abi.encodePacked(r, s, v));
        assertTrue(token.authorizationState(eoa, nonce));
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes memory replay =
            _sign(address(token), eoa, seller, 7_000, validAfter, validBefore, nonce, AGENT_PK, 0, 0, 0);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "used"));
        token.transferWithAuthorization(eoa, seller, 7_000, validAfter, validBefore, nonce, replay);
        // The burned grid point rejects every other sibling at this index.
        _expectSigFail(eoa, 0, 0, 0, 15_000);
        // The next index may continue: its predecessor is exactly the cancelled nonce.
        _settle(address(token), eoa, AGENT_PK, 0, 1, TwoLaneProfile.FINE_Q, 7_000, seller);
    }

    function test_rootTransferIgnoresTheAgentBudget() public {
        (address eoa,) = _open(ROOT_PK, AGENT_PK);
        token.mint(eoa, 50_000_000);
        uint256 value = 1_500_000;
        (uint256 validAfter, uint256 validBefore) = _window();
        bytes32 nonce = keccak256("root-nonce");
        bytes32 digest = _digest(address(token), eoa, seller, value, validAfter, validBefore, nonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ROOT_PK, digest);
        token.transferWithAuthorization(
            eoa, seller, value, validAfter, validBefore, nonce, abi.encodePacked(r, s, v)
        );
        assertEq(token.balanceOf(seller), value);
    }

    function test_twoAgentsAndTwoTokensDoNotShareNonces() public {
        address eoa = _bind(ROOT_PK);
        address agentA = vm.addr(AGENT_PK);
        uint256 agentBPk = 0xB0B2;
        address agentB = vm.addr(agentBPk);
        _register(eoa, agentA, address(token), 0, new address[](0));
        token.mint(eoa, 50_000_000);

        MockUSDC second = new MockUSDC();
        second.mint(eoa, 50_000_000);
        vm.prank(eoa);
        MeteredAgentDelegate(payable(eoa)).registerAgent(
            agentB,
            TwoLaneProfile.config(
                address(second), uint64(vm.getBlockTimestamp() + 30 days), uint64(MAX_WINDOW), 0, new address[](0)
            )
        );

        _settle(address(token), eoa, AGENT_PK, 0, 0, 0, 7_000, seller);
        _settle(address(second), eoa, agentBPk, 0, 0, 0, 7_000, seller);
        assertEq(token.balanceOf(seller), 7_000);
        assertEq(second.balanceOf(seller), 7_000);
    }

    function test_decoderRoundTrip() public view {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(AGENT_PK, keccak256("digest"));
        MeteredAgentDelegate.AgentEnvelope memory env = MeteredAgentDelegate.AgentEnvelope({
            token: address(token),
            to: seller,
            value: 7_000,
            validAfter: 10,
            validBefore: 20,
            lane: 1,
            index: 4,
            cumulativeBefore: 50_000,
            kind: 0,
            agentKey: vm.addr(AGENT_PK),
            agentSig: abi.encodePacked(r, s, v)
        });
        bytes memory encoded = abi.encode(env);
        assertEq(encoded.length, 512);
        (bool ok, MeteredAgentDelegate.AgentEnvelope memory back) = harness.decode(encoded);
        assertTrue(ok);
        assertEq(back.token, env.token);
        assertEq(back.to, env.to);
        assertEq(back.value, env.value);
        assertEq(back.lane, env.lane);
        assertEq(back.index, env.index);
        assertEq(back.cumulativeBefore, env.cumulativeBefore);
        assertEq(back.agentKey, env.agentKey);
        assertEq(keccak256(back.agentSig), keccak256(env.agentSig));
    }

    function testFuzz_decodeDoesNotRevert(bytes calldata junk) public view {
        harness.decode(junk);
    }

    function testFuzz_sweepSetIsTheOpenGrid(
        uint256 beforeRaw,
        uint256 valueRaw
    ) public view {
        uint256 q = TwoLaneProfile.FINE_Q;
        uint256 w = TwoLaneProfile.FINE_W;
        uint256 cap = TwoLaneProfile.FINE_CAP;
        uint256 before = bound(beforeRaw, 0, cap);
        uint256 value = bound(valueRaw, 0, w + q);

        uint256[] memory fromContract = harness.points(before, q, w, cap);
        uint256[] memory independent = _independentPoints(before, q, w, cap);
        assertEq(fromContract.length, independent.length > impl.MAX_SWEEP() ? 0 : independent.length);
        uint256 n = fromContract.length;
        for (uint256 i; i < n; ++i) {
            assertEq(fromContract[i], independent[i]);
            assertGt(fromContract[i], before);
            assertEq(fromContract[i] % q, 0);
        }

        if (n > 0) {
            assertLe(fromContract[n - 1], before + w);
            assertLe(fromContract[n - 1], cap);
        }

        bool aligned = before % q == 0;
        bool inSet;
        uint256 rounded;
        if (value > 0 && aligned && before <= type(uint256).max - value) {
            rounded = impl.roundUpToGrid(before + value, q);
            for (uint256 i; i < n; ++i) {
                if (fromContract[i] == rounded) inSet = true;
            }
        }
        bool payableOnGrid = value > 0 && aligned && rounded > before && rounded - before <= w && rounded <= cap;
        assertEq(inSet, payableOnGrid);
    }

    function testFuzz_chainSpendStaysInsideTheCap(uint256 seed) public {
        uint256 rootPk = bound(uint256(keccak256(abi.encode(seed, "root"))), 1, type(uint128).max);
        uint256 agentPk = bound(uint256(keccak256(abi.encode(seed, "agent"))), 1, type(uint128).max);
        vm.assume(rootPk != agentPk);
        address eoa = _bind(rootPk);
        _register(eoa, vm.addr(agentPk), address(token), 0, new address[](0));
        token.mint(eoa, 50_000_000);

        uint256 before;
        uint256 spent;
        for (uint16 i; i < 8; ++i) {
            uint256 value = (uint256(keccak256(abi.encode(seed, i))) % TwoLaneProfile.FINE_W) + 1;
            uint256 rounded = _projected(before, value, TwoLaneProfile.FINE_Q, TwoLaneProfile.FINE_W, TwoLaneProfile.FINE_CAP);
            if (rounded == 0 || i > TwoLaneProfile.FINE_MAX_INDEX) break;
            _settle(address(token), eoa, agentPk, 0, i, before, value, seller);
            if (value != TwoLaneProfile.FINE_W) {
                uint256 sibling = value + TwoLaneProfile.FINE_Q;
                uint256 siblingRounded =
                    _projected(before, sibling, TwoLaneProfile.FINE_Q, TwoLaneProfile.FINE_W, TwoLaneProfile.FINE_CAP);
                if (siblingRounded != 0 && siblingRounded != rounded) {
                    _expectSigFailPk(eoa, agentPk, 0, i, before, sibling);
                }
            }
            spent += value;
            before = rounded;
        }
        assertLe(spent, TwoLaneProfile.FINE_CAP);
        assertLe(before, TwoLaneProfile.FINE_CAP);
        assertLe(token.balanceOf(seller), TwoLaneProfile.FINE_CAP);
    }

    function _independentPoints(uint256 before, uint256 q, uint256 w, uint256 cap)
        internal
        pure
        returns (uint256[] memory pts)
    {
        if (q == 0 || before % q != 0 || before >= cap) return pts;
        uint256 end = before + w;
        if (end > cap) end = cap;
        if (end <= before) return pts;
        uint256 count;
        for (uint256 g = before + q; g <= end;) {
            ++count;
            if (g > type(uint256).max - q) break;
            g += q;
        }
        pts = new uint256[](count);
        uint256 j;
        for (uint256 g = before + q; j < count; g += q) {
            pts[j++] = g;
        }
    }

    function _projected(uint256 before, uint256 value, uint256 q, uint256 w, uint256 cap)
        internal
        view
        returns (uint256)
    {
        if (value == 0 || before % q != 0 || before > type(uint256).max - value) return 0;
        uint256 rounded = impl.roundUpToGrid(before + value, q);
        if (rounded <= before || rounded - before > w || rounded > cap) return 0;
        return rounded;
    }

    function _open(uint256 rootPk, uint256 agentPk) internal returns (address eoa, address agent) {
        eoa = _bind(rootPk);
        agent = vm.addr(agentPk);
        _register(eoa, agent, address(token), 0, new address[](0));
    }

    function _expectRegisterRevert(address eoa, MeteredAgentDelegate.LaneConfig[] memory bad, bytes4 sel) internal {
        address[] memory tokens = new address[](1);
        tokens[0] = address(token);
        MeteredAgentDelegate.AgentConfig memory cfg = MeteredAgentDelegate.AgentConfig({
            expiry: uint64(vm.getBlockTimestamp() + 1 days),
            maxWindow: uint64(MAX_WINDOW),
            reserveWei: 0,
            tokens: tokens,
            lanes: bad,
            payees: new address[](0),
            targets: new address[](0)
        });
        vm.prank(eoa);
        vm.expectRevert(sel);
        MeteredAgentDelegate(payable(eoa)).registerAgent(vm.addr(AGENT_PK), cfg);
    }

    function _expectSigFail(address eoa, uint8 lane, uint16 index, uint256 before, uint256 value) internal {
        _expectSigFailPk(eoa, AGENT_PK, lane, index, before, value);
    }

    function _expectSigFailPk(
        address eoa,
        uint256 agentPk,
        uint8 lane,
        uint16 index,
        uint256 before,
        uint256 value
    ) internal {
        _remember(address(token), eoa, agentPk, lane, index, before, value, seller);
        bytes memory signature = _signStaged();
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "sig"));
        token.transferWithAuthorization(
            pay.from, pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce, signature
        );
    }

    function _expectDirectFail(address eoa, uint8 lane, uint16 index, uint256 before, uint256 value) internal {
        _expectDirectFailTo(eoa, seller, lane, index, before, value);
    }

    function _expectDirectFailTo(
        address eoa,
        address to,
        uint8 lane,
        uint16 index,
        uint256 before,
        uint256 value
    ) internal {
        _expectDirectFailPk(eoa, AGENT_PK, to, lane, index, before, value);
    }

    function _expectDirectFailPk(
        address eoa,
        uint256 agentPk,
        address to,
        uint8 lane,
        uint16 index,
        uint256 before,
        uint256 value
    ) internal {
        _remember(address(token), eoa, agentPk, lane, index, before, value, to);
        bytes memory signature = _signStaged();
        bytes32 digest = _digest(pay.token, pay.from, pay.to, pay.value, pay.validAfter, pay.validBefore, pay.nonce);
        assertEq(MeteredAgentDelegate(payable(eoa)).isValidSignature(digest, signature), impl.FAIL());
    }
}
