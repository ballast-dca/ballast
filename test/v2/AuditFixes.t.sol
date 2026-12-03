// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";
import { AdminTimelock } from "../../src/v2/AdminTimelock.sol";
import { LoopTest } from "./Loop.t.sol";
import { MockToken } from "./Mocks.sol";

/// Regression tests for the Dec 1, 2026 internal audit that are not covered in PlanHub.t.sol (the hub's own fixes,
/// poison intervals, listing checks, greedy pools, caps, live there).
contract AuditFixesLoopTest is LoopTest {
    function test_MissedDaysEachGetAClose() public {
        brain.setJumpBps(5000);
        _tick(75_000e8);                                     // a sample on the seed day
        vm.warp(block.timestamp + 3 * DAY);
        _tick(75_000e8);                                     // next sample three days later
        uint256 e = 61_000e8;
        for (uint256 i = 0; i < 3; i++) e = e + ((75_000e8 - e) * 2) / 21;
        assertEq(brain.ema20(), e, "three daily closes, not one");
        assertEq(brain.day(), block.timestamp / DAY);
    }

    function test_LongestIntervalStillBatchesWithOthers() public {
        address u = makeAddr("yearly");
        usdc.mint(u, 50e6);
        vm.startPrank(u);
        usdc.approve(address(hub), type(uint256).max);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 365 days, 100e6, 1, 0, 100, 0), address(0));
        vm.stopPrank();
        _openQuiet(5);
        for (uint256 t = 0; t < 3; t++) {
            vm.warp(block.timestamp + 7 days);
            _tick(BTC);
        }
        assertEq(usdc.balanceOf(u), 40e6, "the yearly plan bought once");
        assertLt(_cash(6), 100e6, "the others kept buying");
    }
}

contract AuditFixesGovernanceTest is Test {
    address constant PROXY = address(0x9A0);

    function test_GuardianCannotVetoItsOwnReplacement() public {
        address safe = makeAddr("safe");
        address g = makeAddr("guardian");
        AdminTimelock tl = new AdminTimelock(safe, g, 48 hours);
        bytes memory data = abi.encodeCall(AdminTimelock.setGuardian, (makeAddr("newGuardian")));
        vm.prank(safe);
        bytes32 qid = tl.queue(address(tl), 0, data, bytes32(0));
        vm.prank(g);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.GuardianCannotCancel.selector, qid));
        tl.cancel(qid);

        PlanHub hub = new PlanHub(IPayable(payable(PROXY)), address(new MockToken(6)));
        bytes memory roles = abi.encodeCall(PlanHub.setRoles, (address(tl), makeAddr("newGuardian")));
        vm.prank(safe);
        bytes32 rid = tl.queue(address(hub), 0, roles, bytes32(0));
        vm.prank(g);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.GuardianCannotCancel.selector, rid));
        tl.cancel(rid);

        vm.warp(block.timestamp + 48 hours);
        tl.execute(address(tl), 0, data, bytes32(0));
        assertEq(tl.guardian(), makeAddr("newGuardian"));
        vm.prank(safe);
        tl.cancel(rid);                                       // the proposer can still withdraw its own call
    }

    function test_TimelockRejectsMismatchedValue() public {
        AdminTimelock tl = new AdminTimelock(makeAddr("safe"), makeAddr("g"), 48 hours);
        vm.deal(address(this), 1 ether);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.WrongValue.selector, 1 ether, 0));
        tl.execute{ value: 1 ether }(address(1), 0, "", bytes32(0));
    }
}
