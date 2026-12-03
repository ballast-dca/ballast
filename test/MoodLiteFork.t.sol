// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { MarketMoodLite } from "../src/MarketMoodLite.sol";

/// MarketMoodLite on a fork of Base, called exactly as Reactive's callback proxy calls it for the live BallastBrain:
/// with only the ~42,000 gas that reaches the recipient of the brain's 200,000-gas setMood callback.
contract MoodLiteForkTest is Test {
    address constant PROXY = 0xCc780DdE33f56f55dE778D42c930959374a4a068;   // Reactive callback proxy, Base
    address constant BRAIN = 0x1F013aED0ad6069aE1340Df39c95EC1d34B7A205;   // live BallastBrain (Reactive mainnet)
    uint256 constant REACHES = 42_000;                                       // gas that reaches the recipient

    MarketMoodLite mood;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC", string("https://base-rpc.publicnode.com")));
        mood = new MarketMoodLite(IPayable(payable(PROXY)), BRAIN);
    }

    function _payload(uint256 day_) internal pure returns (bytes memory) {
        // The values the brain sent for the Dec 1 close (Reactive tx 0x94c7a905...0c5d).
        return abi.encodeCall(MarketMoodLite.setMood, (address(BRAIN), day_, 5960714026992, 6311198000000,
            6933246000000, 7401377787992, 288216000000, -1946, false, 197));
    }

    function test_FitsTheGasTheBrainsCallbackLeaves() public {
        vm.prank(PROXY);
        uint256 g = gasleft();
        (bool ok,) = address(mood).call{ gas: REACHES }(_payload(20789));
        assertTrue(ok, "setMood must succeed with 42,000 gas");
        emit log_named_uint("caller-side gas, including the CALL itself", g - gasleft());

        MarketMoodLite.Mood memory m = mood.latest();
        assertEq(m.day, 20789);
        assertEq(m.close, 5960714026992);
        assertEq(m.ema200, 7401377787992);
        assertEq(m.distanceBps, -1946);
        assertEq(m.multiplierX100, 197);
        assertFalse(m.up);
        assertTrue(mood.inFear(1900));
        assertFalse(mood.inFear(2000));

        vm.prank(PROXY);
        g = gasleft();
        (ok,) = address(mood).call{ gas: REACHES }(_payload(20790));
        emit log_named_uint("gas used by a later update", g - gasleft());
        assertTrue(ok);
        assertEq(mood.latest().day, 20790);
    }

    /// The smallest gas the first (most expensive) update needs, found by bisection on fresh contracts.
    function test_MinimumGasForTheFirstUpdate() public {
        uint256 lo = 5_000;
        uint256 hi = REACHES;
        while (hi - lo > 250) {
            uint256 mid = (lo + hi) / 2;
            MarketMoodLite fresh = new MarketMoodLite(IPayable(payable(PROXY)), BRAIN);
            vm.prank(PROXY);
            (bool ok,) = address(fresh).call{ gas: mid }(_payload(20789));
            if (ok && fresh.latest().day == 20789) hi = mid;
            else lo = mid;
        }
        emit log_named_uint("minimum gas for the first update", hi);
        emit log_named_uint("margin under 42,000", REACHES - hi);
        assertLt(hi, 32_000, "at least 10,000 gas of margin");
    }

    function test_OnlyTheProxyCarryingTheBrainWrites() public {
        vm.expectRevert();
        mood.setMood(BRAIN, 20789, 1, 1, 1, 1, 1, 0, true, 100);               // not through the proxy
        vm.prank(PROXY);
        vm.expectRevert();
        mood.setMood(address(0xBAD), 20789, 1, 1, 1, 1, 1, 0, true, 100);     // another reactive contract
    }

    function test_OlderDayIsIgnored() public {
        vm.prank(PROXY);
        mood.setMood(BRAIN, 20790, 2, 2, 2, 2, 2, 0, true, 100);
        vm.prank(PROXY);
        mood.setMood(BRAIN, 20789, 1, 1, 1, 1, 1, 0, true, 100);
        assertEq(mood.latest().close, 2);
    }

    function test_BeforeTheFirstUpdateItIsNotInFear() public view {
        assertEq(mood.latest().day, 1);
        assertFalse(mood.inFear(0));
    }
}
