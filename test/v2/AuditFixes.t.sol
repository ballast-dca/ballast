// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { VaultHub } from "../../src/v2/VaultHub.sol";
import { AdminTimelock } from "../../src/v2/AdminTimelock.sol";
import { LoopTest } from "./Loop.t.sol";
import { MockToken, MockOracle, MockPool } from "./VaultHub.t.sol";

interface ISwapCb {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// A pool that asks for twice what it was given to swap (Dec 1, 2026 audit, L-1).
contract GreedyPool {
    MockToken public token0;
    MockToken public token1;

    constructor(MockToken usdc_, MockToken asset_) {
        token0 = usdc_;
        token1 = asset_;
    }

    function swap(address r_, bool, int256 amt_, uint160, bytes calldata d_) external returns (int256, int256) {
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 out = (uint256(amt_) * 1e8 * 1e2) / 60_000e8;
        token1.mint(r_, out);
        // forge-lint: disable-next-line(unsafe-typecast)
        ISwapCb(msg.sender).uniswapV3SwapCallback(amt_ * 2, -int256(out), d_);
        // forge-lint: disable-next-line(unsafe-typecast)
        return (amt_, -int256(out));
    }
}

contract Oracle18 is MockOracle {
    constructor() {
        decimals = 18;
    }
}

/// Regression tests for the Dec 1, 2026 audit: each attack that worked before now fails.
contract AuditFixesLoopTest is LoopTest {
    function test_PoisonIntervalIsRejected() public {
        address atk = makeAddr("attacker");
        usdc.mint(atk, 10e6);
        vm.startPrank(atk);
        usdc.approve(address(hub), 10e6);
        vm.expectRevert(VaultHub.BadPlan.selector);
        hub.createVault(btcId, VaultHub.Plan(1e6, type(uint64).max, 0, 1, 0, 100, 0), 0, address(0));
        uint256 id = hub.createVault(btcId, VaultHub.Plan(1e6, 7 days, 0, 1, 0, 100, 0), 0, address(0));
        vm.expectRevert(VaultHub.BadPlan.selector);
        hub.updatePlan(id, VaultHub.Plan(1, type(uint64).max - uint64(block.timestamp) + 1, 0, 1, 0, 100, 0));
        vm.stopPrank();
    }

    function test_LongestIntervalStillBatchesWithOthers() public {
        address u = makeAddr("yearly");
        usdc.mint(u, 50e6);
        vm.startPrank(u);
        usdc.approve(address(hub), 50e6);
        hub.createVault(btcId, VaultHub.Plan(10e6, 365 days, 0, 1, 0, 100, 0), 50e6, address(0));
        vm.stopPrank();
        _openQuiet(5);
        for (uint256 t = 0; t < 3; t++) {
            vm.warp(block.timestamp + 7 days);
            _tick(BTC);
        }
        assertEq(hub.getVault(1).usdc, 40e6, "yearly vault bought once");
        assertLt(hub.getVault(6).usdc, 100e6, "the others kept buying");
    }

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

    function test_CreateFeeMakesSpamCostlyAndEmptyVaultsCheap() public {
        hub.setCreateFee(1e6);
        address atk = makeAddr("attacker");
        usdc.mint(atk, 100e6);
        vm.startPrank(atk);
        usdc.approve(address(hub), type(uint256).max);
        vm.expectRevert(VaultHub.BadAmount.selector);
        hub.createVault(btcId, VaultHub.Plan(1, 2 hours, 0, 1, 0, 100, 0), 0, address(0));
        for (uint256 i = 0; i < 40; i++) {
            hub.createVault(btcId, VaultHub.Plan(1, 2 hours, 0, 1, 0, 100, 0), 1e6, address(0));
        }
        vm.stopPrank();
        assertEq(hub.feesAccrued(), 40e6, "40 vaults cost 40 USDC in fees");
        assertEq(hub.getVault(1).usdc, 0, "the fee came out of the first deposit");

        while (system.pending() > 0) system.pop();
        oracle.set(int256(px), block.timestamp);
        vm.prank(PROXY);
        uint256 g = gasleft();
        hub.execute(address(brain), btcId, 999, 0, true, 0);
        uint256 used = g - gasleft();
        emit log_named_uint("gas for a 40-empty-vault batch (was 781,955)", used);
        assertLt(used, 450_000, "empty vaults are read, not written");
    }
}

contract AuditFixesHubTest is Test {
    address constant PROXY = address(0x9A0);
    address constant BRAIN = address(0xB7C);
    MockToken usdc;
    MockToken btc;
    MockOracle oracle;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockToken(6);
        btc = new MockToken(8);
        oracle = new MockOracle();
        oracle.set(60_000e8, block.timestamp);
    }

    function _hub() internal returns (VaultHub hub) {
        hub = new VaultHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);
    }

    function test_GreedyPoolCannotTakeOtherVaultsUsdc() public {
        VaultHub hub = _hub();
        GreedyPool p = new GreedyPool(usdc, btc);
        uint32 id = hub.listAsset(address(btc), address(p), address(oracle), BRAIN, 8, true, 100);
        address a = makeAddr("a");
        address b = makeAddr("b");
        usdc.mint(a, 100e6);
        usdc.mint(b, 100e6);
        vm.prank(a);
        usdc.approve(address(hub), type(uint256).max);
        vm.prank(b);
        usdc.approve(address(hub), type(uint256).max);
        vm.prank(a);
        hub.createVault(id, VaultHub.Plan(10e6, 7 days, 0, 1, 0, 100, 0), 100e6, address(0));
        vm.prank(b);
        uint256 vb = hub.createVault(id, VaultHub.Plan(10e6, 7 days, 0, 1, 0, 100, 0), 100e6, address(0));
        vm.prank(b);
        hub.setVaultPaused(vb, true);

        vm.prank(PROXY);
        hub.execute(BRAIN, id, 1, 0, true, 0);
        uint256 booked = hub.getVault(1).usdc + hub.getVault(2).usdc + hub.feesAccrued();
        assertEq(usdc.balanceOf(address(hub)), booked, "solvent: the batch reverted instead of overpaying");
        assertEq(hub.getVault(1).usdc, 100e6, "nothing charged");
    }

    function test_ListingChecksFeedDecimalsTokenDecimalsAndPoolOrder() public {
        VaultHub hub = _hub();
        MockPool good = new MockPool(usdc, btc, true, 60_000e8);
        Oracle18 o18 = new Oracle18();
        vm.expectRevert(VaultHub.BadListing.selector);
        hub.listAsset(address(btc), address(good), address(o18), BRAIN, 8, true, 100);
        vm.expectRevert(VaultHub.BadListing.selector);
        hub.listAsset(address(btc), address(good), address(oracle), BRAIN, 18, true, 100);   // wrong decimals
        vm.expectRevert(VaultHub.BadListing.selector);
        hub.listAsset(address(btc), address(good), address(oracle), BRAIN, 8, false, 100);   // wrong order
        hub.listAsset(address(btc), address(good), address(oracle), BRAIN, 8, true, 100);
    }

    function test_SlippageAndBatchCaps() public {
        VaultHub hub = _hub();
        MockPool good = new MockPool(usdc, btc, true, 60_000e8);
        vm.expectRevert(bytes("slippage"));
        hub.listAsset(address(btc), address(good), address(oracle), BRAIN, 8, true, 101);
        vm.expectRevert(bytes("batch"));
        hub.setBatchSize(46);
        hub.setBatchSize(45);
        vm.expectRevert(bytes("fee"));
        hub.setCreateFee(5e6 + 1);
    }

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

        VaultHub hub = _hub();
        bytes memory roles = abi.encodeCall(VaultHub.setRoles, (address(tl), makeAddr("newGuardian")));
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
