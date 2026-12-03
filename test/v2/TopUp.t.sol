// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { VaultHub } from "../../src/v2/VaultHub.sol";
import { MockToken, MockOracle, MockPool } from "./VaultHub.t.sol";

/// Automatic top-ups: a vault pulls its shortfall from the owner's wallet at buy time.
contract TopUpTest is Test {
    address constant PROXY = address(0x9A0);
    address constant BRAIN = address(0xB7C);
    uint256 constant BTC = 60_000e8;

    MockToken usdc;
    MockToken cbbtc;
    MockOracle oracle;
    MockPool pool;
    VaultHub hub;
    uint32 btcId;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    uint256 round;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockToken(6);
        cbbtc = new MockToken(8);
        oracle = new MockOracle();
        oracle.set(int256(BTC), block.timestamp);
        pool = new MockPool(usdc, cbbtc, true, BTC);
        hub = new VaultHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);
        btcId = hub.listAsset(address(cbbtc), address(pool), address(oracle), BRAIN, 8, true, 100);
        for (uint256 i = 0; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            usdc.mint(u, 1_000e6);
            vm.prank(u);
            usdc.approve(address(hub), type(uint256).max);
        }
    }

    /// 10 USDC a week, cap 100 USDC per 30 days, opened with 15 USDC.
    function _open(address who_, uint128 cap_) internal returns (uint256 id) {
        vm.prank(who_);
        id = hub.createVault(btcId, VaultHub.Plan(10e6, 7 days, cap_, 1, 5, 300, 30), 15e6, address(0));
    }

    function _week(int256 distanceBps_) internal {
        oracle.set(int256(BTC), block.timestamp);
        vm.prank(PROXY);
        hub.execute(BRAIN, btcId, ++round, distanceBps_, true, 0);
        vm.warp(block.timestamp + 7 days);
    }

    function test_TopUpNeedsACap() public {
        uint256 id = _open(alice, 0);
        vm.prank(alice);
        vm.expectRevert(VaultHub.NeedsCap.selector);
        hub.setTopUp(id, true);
    }

    function test_OnlyTheOwnerTurnsItOn() public {
        uint256 id = _open(alice, 100e6);
        vm.prank(bob);
        vm.expectRevert();
        hub.setTopUp(id, true);
    }

    function test_PullsExactlyTheShortfallAndKeepsBuying() public {
        uint256 id = _open(alice, 100e6);
        vm.prank(alice);
        hub.setTopUp(id, true);
        uint256 wallet0 = usdc.balanceOf(alice);
        _week(-2000);                                            // 2x: wants 20, has 15, pulls 5
        assertEq(usdc.balanceOf(alice), wallet0 - 5e6, "pulled the 5 USDC shortfall only");
        assertEq(hub.getVault(id).usdc, 0);
        _week(-2000);                                            // empty vault: pulls the whole 20
        assertEq(usdc.balanceOf(alice), wallet0 - 25e6);
        assertGt(hub.getVault(id).asset, 0);
        // The books still balance: every USDC the hub holds belongs to a vault or to fees.
        assertEq(usdc.balanceOf(address(hub)), hub.getVault(id).usdc + hub.feesAccrued());
    }

    function test_TheCapBoundsEveryPull() public {
        uint256 id = _open(alice, 50e6);                         // 50 USDC per 30 days
        vm.prank(alice);
        hub.setTopUp(id, true);
        uint256 wallet0 = usdc.balanceOf(alice);
        for (uint256 w = 0; w < 4; w++) _week(-4000);            // 3x every week: wants 30 a week
        // Four weeks inside one 30-day window: at most 50 spent, 15 of it from the opening deposit.
        assertEq(wallet0 - usdc.balanceOf(alice), 35e6, "pulled 35, never more than the cap allows");
    }

    function test_RevokedAllowanceSkipsOnlyThatVault() public {
        uint256 a = _open(alice, 100e6);
        uint256 b = _open(bob, 100e6);
        vm.prank(alice);
        hub.setTopUp(a, true);
        vm.prank(bob);
        hub.setTopUp(b, true);
        vm.prank(alice);
        usdc.approve(address(hub), 0);                           // alice revokes
        _week(-2000);
        assertEq(hub.getVault(a).usdc, 0, "alice bought what she had (15)");
        assertEq(usdc.balanceOf(alice), 1_000e6 - 15e6, "nothing pulled from alice");
        assertEq(usdc.balanceOf(bob), 1_000e6 - 15e6 - 5e6, "bob was topped up in the same batch");
        _week(-2000);                                            // alice's vault is empty: no buy, no revert
        assertEq(hub.getVault(a).usdc, 0);
        assertGt(hub.getVault(b).asset, hub.getVault(a).asset, "bob kept buying");
    }

    function test_TurningItOffStopsPulls() public {
        uint256 id = _open(alice, 100e6);
        vm.startPrank(alice);
        hub.setTopUp(id, true);
        hub.setTopUp(id, false);
        vm.stopPrank();
        uint256 wallet0 = usdc.balanceOf(alice);
        _week(-2000);
        _week(-2000);
        assertEq(usdc.balanceOf(alice), wallet0, "no pulls once off");
    }
}
