// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { VaultHub } from "../../src/v2/VaultHub.sol";
import { AdminTimelock } from "../../src/v2/AdminTimelock.sol";
import { MockToken } from "./VaultHub.t.sol";

/// VaultHub governed by AdminTimelock: admin changes are public and delayed, the guardian stays instant.
contract AdminTimelockTest is Test {
    address constant PROXY = address(0x9A0);
    address safe = makeAddr("safe");          // the proposer: a multisig in production
    address guard = makeAddr("guardian");
    MockToken usdc;
    VaultHub hub;
    AdminTimelock tl;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockToken(6);
        hub = new VaultHub(IPayable(payable(PROXY)), address(usdc));
        tl = new AdminTimelock(safe, guard, 48 hours);
        hub.setRoles(address(tl), guard);       // the deployer hands over; from here admin is the timelock
    }

    function _fee(uint16 bps_) internal pure returns (bytes memory) {
        return abi.encodeCall(VaultHub.setFeeBps, (bps_));
    }

    function test_DeployerLosesAdmin() public {
        vm.expectRevert(abi.encodeWithSelector(VaultHub.NotAdmin.selector, address(this)));
        hub.setFeeBps(20);
    }

    function test_ChangeWaitsOutTheDelayThenAnyoneRunsIt() public {
        vm.prank(safe);
        bytes32 id = tl.queue(address(hub), 0, _fee(20), bytes32(0));
        assertEq(tl.eta(id), block.timestamp + 48 hours);

        vm.warp(block.timestamp + 48 hours - 1);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.TooEarly.selector, tl.eta(id)));
        tl.execute(address(hub), 0, _fee(20), bytes32(0));

        vm.warp(block.timestamp + 1);
        vm.prank(makeAddr("anyone"));
        tl.execute(address(hub), 0, _fee(20), bytes32(0));
        assertEq(hub.feeBps(), 20);
        assertEq(tl.eta(id), 0, "runs once");
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.NotQueued.selector, id));
        tl.execute(address(hub), 0, _fee(20), bytes32(0));
    }

    function test_OnlyTheProposerQueues() public {
        vm.prank(guard);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.NotProposer.selector, guard));
        tl.queue(address(hub), 0, _fee(20), bytes32(0));
    }

    function test_GuardianCancels() public {
        vm.prank(safe);
        bytes32 id = tl.queue(address(hub), 0, _fee(50), bytes32(0));
        vm.prank(guard);
        tl.cancel(id);
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.NotQueued.selector, id));
        tl.execute(address(hub), 0, _fee(50), bytes32(0));
        vm.prank(makeAddr("anyone"));
        vm.expectRevert();
        tl.cancel(id);
    }

    function test_QueuedCallLapsesAfterGrace() public {
        vm.prank(safe);
        bytes32 id = tl.queue(address(hub), 0, _fee(20), bytes32(0));
        vm.warp(tl.eta(id) + 14 days + 1);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.Expired.selector, tl.eta(id)));
        tl.execute(address(hub), 0, _fee(20), bytes32(0));
    }

    function test_FailingCallRevertsAndStaysQueued() public {
        vm.prank(safe);
        bytes32 id = tl.queue(address(hub), 0, _fee(51), bytes32(0));     // above MAX_FEE_BPS
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert();
        tl.execute(address(hub), 0, _fee(51), bytes32(0));
        assertGt(tl.eta(id), 0, "a failed run is not consumed");
    }

    function test_GuardianStaysInstant() public {
        vm.prank(guard);
        hub.setPaused(true);
        assertTrue(hub.paused(), "pause needs no delay");
    }

    function test_DelayAndProposerChangeOnlyThroughTheDelay() public {
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.NotSelf.selector, address(this)));
        tl.setDelay(72 hours);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.NotSelf.selector, safe));
        tl.setProposer(safe);

        bytes memory shorter = abi.encodeCall(AdminTimelock.setDelay, (1 hours));
        vm.prank(safe);
        tl.queue(address(tl), 0, shorter, bytes32(0));
        vm.warp(block.timestamp + 48 hours);
        vm.expectRevert();                                                  // below MIN_DELAY
        tl.execute(address(tl), 0, shorter, bytes32(0));

        bytes memory longer = abi.encodeCall(AdminTimelock.setDelay, (72 hours));
        vm.prank(safe);
        tl.queue(address(tl), 0, longer, bytes32(0));
        vm.warp(block.timestamp + 48 hours);
        tl.execute(address(tl), 0, longer, bytes32(0));
        assertEq(tl.delay(), 72 hours);
    }

    function test_ConstructorRejectsShortDelay() public {
        vm.expectRevert(abi.encodeWithSelector(AdminTimelock.DelayTooShort.selector, 1 days));
        new AdminTimelock(safe, guard, 1 days);
    }
}
