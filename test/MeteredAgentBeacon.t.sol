// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MeteredAgentFixtures, MockUSDC} from "./MeteredAgentFixtures.sol";
import {MeteredAgentDelegate} from "../src/MeteredAgentDelegate.sol";
import {MeteredAgentBeacon} from "../src/MeteredAgentBeacon.sol";
import {MeteredAgentProxy} from "../src/MeteredAgentProxy.sol";

contract ReplacementDelegate {
    function ping() external pure returns (bytes4) {
        return bytes4(hex"12345678");
    }

    receive() external payable {}
}

contract MeteredAgentBeaconTest is MeteredAgentFixtures {
    address internal constant FACTORY = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address internal constant OWNER = 0x0889eaC513517720F31486649830369A2EAa887F;
    address internal constant EXPECTED_IMPL = 0x05C09d0aD232718c8db28f1B6b92669382F73160;
    address internal constant EXPECTED_BEACON = 0xaAfab8ECf743C2102B7a3De3A7aAc7f1415ab96c;
    address internal constant EXPECTED_PROXY = 0xCA9F40B3B21fA0a8e853b615FD1A7D30cDBFa4E9;

    bytes32 internal constant IMPL_SALT = keccak256("Metered agent delegate.v1");
    bytes32 internal constant BEACON_SALT = keccak256("Metered agent delegate.beacon.v1");
    bytes32 internal constant PROXY_SALT = keccak256("Metered agent delegate.proxy.v1");

    MockUSDC internal token;
    MeteredAgentBeacon internal beacon;
    MeteredAgentProxy internal proxy;

    function setUp() public {
        _deploy();
        token = new MockUSDC();
        beacon = new MeteredAgentBeacon(address(impl), OWNER);
        proxy = new MeteredAgentProxy(address(beacon));
    }

    function test_create2AddressesMatchPinnedSalts() public view {
        assertEq(IMPL_SALT, 0x2505db055df3be58cb63764288afea1da349f2cf0ab19b2c2058aa1ea0bb5429);
        assertEq(BEACON_SALT, 0x9b4b09af30d93488d8e7a55d8d9ae8e6a0c69c2dbed95e23854f98dafedc0459);
        assertEq(PROXY_SALT, 0xd85d77038f3c63099526c363a5bd31c18e806484d4042bb87ff4a521f6a4af91);

        bytes memory implInit = vm.parseBytes(vm.readLine("deploy/initcode.hex"));
        assertEq(keccak256(implInit), 0xb015fd1d116116f0ed19ec8bb9d7296b63f5028556536a3108c5234edf969f3b);
        assertEq(vm.computeCreate2Address(IMPL_SALT, keccak256(implInit), FACTORY), EXPECTED_IMPL);

        bytes32 v2Salt = keccak256("Metered agent delegate.v2");
        assertEq(v2Salt, 0xf610b0dd80b704ec8557418c5efdc0dafd26414491402a918f42f8a7b48267d6);
        assertEq(
            vm.computeCreate2Address(
                v2Salt, 0xe4cd372c45944ddf80f96f444ab6b3118bbad4ce152c8c667da2d17e65df6ad4, FACTORY
            ),
            0x49a7251b7445C59BD1B5e194982347dad65dFf7F
        );

        bytes32 v3Salt = keccak256("Metered agent delegate.v3");
        assertEq(v3Salt, 0x2af3401795db3b614b14caf5757a63b1f65e5dea59eadc21f926ff8da79ee07a);
        bytes memory v3Init = type(MeteredAgentDelegate).creationCode;
        assertEq(keccak256(v3Init), 0x66a9a117b6c3f8affd1ac9f241924ec35c660a2b8f68848e87d75a92ff171663);
        assertEq(
            vm.computeCreate2Address(v3Salt, keccak256(v3Init), FACTORY),
            0x42e3Ea69C08D6a72f1fC098D08760b0Cd51E74BB
        );

        bytes memory beaconCreation = type(MeteredAgentBeacon).creationCode;
        assertEq(keccak256(beaconCreation), 0xce662aae27a48c81d60f222a3c9812040f036d52e691a502f7c3a5e4365a42df);
        bytes memory beaconInit = abi.encodePacked(beaconCreation, abi.encode(EXPECTED_IMPL, OWNER));
        assertEq(keccak256(beaconInit), 0xaae216a26057858ac34af45cb931f74493b0f469d14335c4ca1809207c006d5d);
        assertEq(vm.computeCreate2Address(BEACON_SALT, keccak256(beaconInit), FACTORY), EXPECTED_BEACON);

        bytes memory proxyCreation = type(MeteredAgentProxy).creationCode;
        assertEq(keccak256(proxyCreation), 0x64e222dcf8fb9c71df13fa4f2365e82adbd79f43f2494f3540f98cfd8e1262b3);
        bytes memory proxyInit = abi.encodePacked(proxyCreation, abi.encode(EXPECTED_BEACON));
        assertEq(keccak256(proxyInit), 0xd79db3ed8a5f8cbbece815b1548adf38edb2d42ba24e0b040e3adb3102daa9df);
        assertEq(vm.computeCreate2Address(PROXY_SALT, keccak256(proxyInit), FACTORY), EXPECTED_PROXY);
    }

    function test_proxyDelegatesPingAndRegistration() public {
        address eoa = _bindProxy(ROOT_PK);
        assertEq(MeteredAgentProxy(payable(eoa)).beacon(), address(beacon));
        assertEq(vm.load(eoa, bytes32(0)), bytes32(0));
        assertEq(address(uint160(uint256(vm.load(address(beacon), bytes32(0))))), address(impl));

        address agent = vm.addr(AGENT_PK);
        _register(eoa, agent, address(token), 0, new address[](0));
        (bool exists,,,,,) = MeteredAgentDelegate(payable(eoa)).getAgent(agent);
        assertTrue(exists);
    }

    function test_delegatedEoaAcceptsEth() public {
        address eoa = _bindProxy(ROOT_PK);
        vm.deal(address(this), 1 ether);
        (bool ok,) = eoa.call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(eoa.balance, 1 ether);
    }

    function test_ownerUpgradeChangesDelegatedCode() public {
        address eoa = _bindProxy(ROOT_PK);
        ReplacementDelegate next = new ReplacementDelegate();
        vm.prank(OWNER);
        beacon.upgradeTo(address(next));
        assertEq(beacon.implementation(), address(next));
        assertEq(ReplacementDelegate(payable(eoa)).ping(), bytes4(hex"12345678"));
    }

    function test_strangerCannotUpgradeOrTakeOwner() public {
        ReplacementDelegate next = new ReplacementDelegate();
        vm.expectRevert(MeteredAgentBeacon.NotOwner.selector);
        beacon.upgradeTo(address(next));

        vm.prank(OWNER);
        vm.expectRevert(MeteredAgentBeacon.ZeroAddress.selector);
        beacon.upgradeTo(address(0));

        vm.prank(OWNER);
        vm.expectRevert(MeteredAgentBeacon.EmptyCode.selector);
        beacon.upgradeTo(address(0xdead));

        vm.expectRevert(MeteredAgentBeacon.NotOwner.selector);
        beacon.transferOwnership(address(0x1234));

        vm.prank(OWNER);
        vm.expectRevert(MeteredAgentBeacon.ZeroAddress.selector);
        beacon.transferOwnership(address(0));
    }

    function test_ownershipTransferMovesUpgradeRight() public {
        address nextOwner = makeAddr("next-owner");
        ReplacementDelegate next = new ReplacementDelegate();
        vm.prank(OWNER);
        beacon.transferOwnership(nextOwner);
        assertEq(beacon.owner(), nextOwner);

        vm.prank(OWNER);
        vm.expectRevert(MeteredAgentBeacon.NotOwner.selector);
        beacon.upgradeTo(address(next));

        vm.prank(nextOwner);
        beacon.upgradeTo(address(next));
        assertEq(beacon.implementation(), address(next));
    }

    function test_constructorsRejectEmptyTargets() public {
        vm.expectRevert(MeteredAgentBeacon.ZeroAddress.selector);
        new MeteredAgentBeacon(address(0), OWNER);

        vm.expectRevert(MeteredAgentBeacon.ZeroAddress.selector);
        new MeteredAgentBeacon(address(impl), address(0));

        vm.expectRevert(MeteredAgentBeacon.EmptyCode.selector);
        new MeteredAgentBeacon(address(0xdead), OWNER);

        vm.expectRevert(MeteredAgentProxy.ZeroAddress.selector);
        new MeteredAgentProxy(address(0));

        vm.expectRevert(MeteredAgentProxy.EmptyCode.selector);
        new MeteredAgentProxy(address(0xdead));
    }

    function _bindProxy(uint256 pk) internal returns (address eoa) {
        eoa = vm.addr(pk);
        vm.etch(eoa, bytes.concat(hex"ef0100", bytes20(address(proxy))));
        require(eoa.code.length == 23, "delegation missing");
        require(
            MeteredAgentDelegate(payable(eoa)).ping() == MeteredAgentDelegate.ping.selector, "delegation inert"
        );
    }
}
