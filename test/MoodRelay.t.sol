// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { MoodRelay } from "../src/MoodRelay.sol";
import { MarketMoodLite } from "../src/MarketMoodLite.sol";
import { MockSystem } from "./Ballast.t.sol";

/// The real Dec 4, 2026 daily close from the live BallastBrain (Reactive tx 0xafe90d1c...6886).
abstract contract Dec4Close {
    address constant BRAIN = 0x1F013aED0ad6069aE1340Df39c95EC1d34B7A205;
    uint256 constant DAY = 20790;
    bytes constant EVENT_DATA =
        hex"000000000000000000000000000000000000000000000000000004cffbf62a1d0000000000000000000000000000000000000000000000000000059e4fa2ec8e0000000000000000000000000000000000000000000000000000063619bd7f13000000000000000000000000000000000000000000000000000006b2e7bd7bbd0000000000000000000000000000000000000000000000000000004969b3d06d0000000000000000000000000000000000000000000000000000000000000000";
    // The setMood payload the brain itself requested for that close (rc slot still zero).
    bytes constant BRAIN_PAYLOAD =
        hex"9b0973ba00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000005136000000000000000000000000000000000000000000000000000004cffbf62a1d0000000000000000000000000000000000000000000000000000059e4fa2ec8e0000000000000000000000000000000000000000000000000000063619bd7f13000000000000000000000000000000000000000000000000000006b2e7bd7bbd0000000000000000000000000000000000000000000000000000004969b3d06dfffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff500000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000f0";

    function _closeLog(uint256 day_) internal pure returns (IReactive.LogRecord memory log) {
        log.chainId = 1597;
        log.contractAddress = BRAIN;
        log.topic0 = 0x103ecba849e1f6c7180b14d31873e7958693a43bb470a5460b7a1c239c2e5ad9;
        log.topic1 = day_;
        log.data = EVENT_DATA;
    }
}

contract MoodRelayTest is Test, Dec4Close {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant MOOD = address(0x600D);
    MockSystem system;
    MoodRelay relay;

    function setUp() public {
        vm.etch(SYSTEM, address(new MockSystem()).code);
        system = MockSystem(SYSTEM);
        relay = new MoodRelay(BRAIN, 8453);
        relay.setMood(MOOD);
    }

    function test_SendsExactlyWhatTheBrainSent() public {
        vm.prank(SYSTEM);
        relay.react(_closeLog(DAY));
        ISystemContract.CallbackConfiguration_V_1_0 memory c = system.last();
        assertEq(c.chainId, 8453);
        assertEq(c.recipient, MOOD);
        assertEq(c.gasLimit, 400000);
        assertEq(c.payload, BRAIN_PAYLOAD, "same payload as the brain's own request");
        assertEq(system.subscriptions(), 1);
    }

    function test_OneCallbackPerDay() public {
        vm.startPrank(SYSTEM);
        relay.react(_closeLog(DAY));
        relay.react(_closeLog(DAY));        // duplicate delivery
        relay.react(_closeLog(DAY - 1));    // an older day
        vm.stopPrank();
        assertEq(system.callbacks(), 1);
    }

    function test_IgnoresOtherSources() public {
        IReactive.LogRecord memory log = _closeLog(DAY);
        log.contractAddress = address(0xBAD);
        vm.prank(SYSTEM);
        relay.react(log);
        assertEq(system.callbacks(), 0);
    }

    function test_OnlySystemOnlyOwner() public {
        vm.expectRevert();
        relay.react(_closeLog(DAY));
        vm.prank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(MoodRelay.NotOwner.selector, address(0xBAD)));
        relay.stop();
        vm.expectRevert(MoodRelay.AlreadySet.selector);
        relay.setMood(address(1));
        relay.stop();
        assertEq(system.subscriptions(), 0);
    }
}

/// On a fork of Base: Reactive's relayer delivers the relay's callback through the real callback proxy, as it
/// would on mainnet. At 200,000 gas (the brain's limit) the proxy rejects it; at the relay's 400,000 it lands.
contract MoodRelayDeliveryForkTest is Test, Dec4Close {
    address constant PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068;
    address constant RELAYER = 0x15C0041B27d4Cb48160A2Bd209EAB30866411ED9;   // delivered v1's weekly buy
    bytes4 constant DELIVER = 0x8d1f0fa1;
    address constant RELAY = address(0x5E1A7);
    MarketMoodLite mood;

    struct Config {
        uint256 chainId;
        address recipient;
        uint256 gasLimit;
        bytes payload;
    }

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC", string("https://base-rpc.publicnode.com")));
        mood = new MarketMoodLite(IPayable(payable(PROXY)), RELAY);
        vm.deal(address(this), 1 ether);
        (bool ok,) = PROXY.call{ value: 0.0001 ether }(abi.encodeWithSignature("depositTo(address)", address(mood)));
        assertTrue(ok, "fund the mood at the proxy");
    }

    function _deliver(uint256 gas_) internal returns (bool ok) {
        bytes memory payload = BRAIN_PAYLOAD;
        address relay = RELAY;
        assembly { mstore(add(payload, 36), relay) }    // the network writes the sender into the rc slot
        bytes memory input = abi.encodePacked(DELIVER,
            abi.encode(uint256(0), abi.encode(Config(8453, address(mood), gas_, payload))));
        vm.prank(RELAYER, RELAYER);
        (ok,) = PROXY.call{ gas: gas_ - _intrinsic(input) }(input);   // what a transaction with this limit has left
    }

    function _intrinsic(bytes memory data_) internal pure returns (uint256 g) {
        g = 21000;
        for (uint256 i = 0; i < data_.length; i++) g += data_[i] == 0 ? 4 : 16;
    }

    function test_DeliveredAt400k() public {
        assertTrue(_deliver(400000), "proxy accepts a 400k callback");
        MarketMoodLite.Mood memory m = mood.latest();
        assertEq(m.day, DAY);
        assertEq(m.close, 0x4cffbf62a1d);
        assertEq(m.multiplierX100, 0xf0);
        assertEq(m.distanceBps, -2816);
    }

    function test_RejectedAt200k() public {
        _deliver(200000);
        assertEq(mood.latest().day, 1, "the brain's own limit never reaches the recipient");
    }
}
