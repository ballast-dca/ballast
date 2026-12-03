// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";
import { MarketMoodLite } from "../../src/MarketMoodLite.sol";
import { MockToken, MockOracle } from "./Mocks.sol";

interface ISwapCbA {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// Pool with price impact: fills at the oracle price minus 1 bp per `depth` USDC swapped.
contract ImpactPool {
    MockToken public token0;   // USDC
    MockToken public token1;   // asset
    uint256 public price;
    uint256 public depth;

    constructor(MockToken usdc_, MockToken asset_, uint256 price_, uint256 depth_) {
        token0 = usdc_;
        token1 = asset_;
        price = price_;
        depth = depth_;
    }

    function swap(address r_, bool, int256 amt_, uint160, bytes calldata d_) external returns (int256, int256) {
        uint256 inAmt = uint256(amt_);
        uint256 out = (inAmt * (10 ** token1.decimals()) * 1e2) / price;
        uint256 impactBps = inAmt / depth;
        if (impactBps > 9000) impactBps = 9000;
        out = (out * (10000 - impactBps)) / 10000;
        token1.mint(r_, out);
        uint256 before = token0.balanceOf(address(this));
        ISwapCbA(msg.sender).uniswapV3SwapCallback(amt_, -int256(out), d_);
        require(token0.balanceOf(address(this)) >= before + inAmt, "not paid");
        return (amt_, -int256(out));
    }
}

/// Asset token whose issuer can freeze a recipient (cbBTC/USDC-style blacklist).
contract FreezableToken {
    uint8 public decimals = 8;
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public frozen;

    function mint(address to_, uint256 a_) external {
        balanceOf[to_] += a_;
    }

    function freeze(address a_) external {
        frozen[a_] = true;
    }

    function transfer(address to_, uint256 a_) external returns (bool) {
        require(!frozen[to_], "frozen");
        require(balanceOf[msg.sender] >= a_, "balance");
        balanceOf[msg.sender] -= a_;
        balanceOf[to_] += a_;
        return true;
    }
}

contract AdversarialReviewTest is Test {
    address constant PROXY = address(0x9A0);
    address constant BRAIN = address(0xB7C);
    uint256 constant BTC = 60_000e8;

    MockToken usdc;
    MockOracle oracle;
    PlanHub hub;
    address alice = makeAddr("alice");
    address attacker = makeAddr("attacker");
    address treasury = makeAddr("treasury");

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockToken(6);
        oracle = new MockOracle();
        oracle.set(int256(BTC), block.timestamp);
        hub = new PlanHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(1e6);
        hub.setTreasury(treasury);
    }

    function _fund(address who_, uint256 amt_) internal {
        usdc.mint(who_, amt_);
        vm.prank(who_);
        usdc.approve(address(hub), type(uint256).max);
    }

    function _plan(uint128 amount_, uint128 cap_) internal pure returns (PlanHub.Plan memory) {
        return PlanHub.Plan({ amount: amount_, interval: 7 days, monthlyCap: cap_, mode: 1, perPct: 5,
            maxMult: 100, overheat: 30 });
    }

    function _exec(uint32 id_, uint256 round_) internal {
        vm.prank(PROXY);
        hub.execute(BRAIN, id_, round_, 0, true, 0);
    }

    function _execAt(uint32 id_, uint256 round_, uint256 cursor_) internal {
        vm.prank(PROXY);
        hub.execute(BRAIN, id_, round_, 0, true, cursor_);
    }

    /// Regression for review H-1 (oversized plan). One large plan pushes its batch's swap past the slippage
    /// guard: that batch fails and nothing is taken, but the round moves on (BatchFailed, then BatchDone with
    /// `more`), so the batches after it still buy. The guardian quarantines the plan and its batch buys again.
    function test_WhalePlanCannotStallTheRound() public {
        MockToken btc = new MockToken(8);
        ImpactPool pool = new ImpactPool(usdc, btc, BTC, 10_000e6);   // 1 bp of impact per 10k USDC
        uint32 id = hub.listAsset(address(btc), address(pool), address(oracle), BRAIN, 8, true, 100);
        hub.setBatchSize(1);
        address bob = makeAddr("bob");
        _fund(alice, 1_000e6);
        _fund(bob, 1_000e6);
        _fund(attacker, 2_000_000e6);
        vm.prank(alice);
        hub.createPlan(id, _plan(100e6, 1_000e6), address(0));                 // plan 1, batch 0
        vm.prank(attacker);
        uint256 whale = hub.createPlan(id, _plan(1_500_000e6, 2_000_000e6), address(0));   // batch 1
        vm.prank(bob);
        hub.createPlan(id, _plan(100e6, 1_000e6), address(0));                 // plan 3, batch 2

        uint256 attackerBefore = usdc.balanceOf(attacker);
        _execAt(id, 1, 0);
        vm.expectEmit(true, true, false, true, address(hub));
        emit PlanHub.BatchFailed(id, 1, 1, PlanHub.TooLittleOut.selector);
        vm.expectEmit(true, true, false, false, address(hub));
        emit PlanHub.BatchDone(id, 1, 2, true, 0, 0);
        _execAt(id, 1, 1);
        _execAt(id, 1, 2);
        assertGt(btc.balanceOf(alice), 0, "alice bought");
        assertGt(btc.balanceOf(bob), 0, "bob, after the failing batch, bought");
        assertEq(usdc.balanceOf(attacker), attackerBefore, "the failed batch took nothing");
        assertTrue(hub.getPlan(whale).nextDue <= block.timestamp, "the whale stays due");

        // Quarantined, the whale's batch is empty and succeeds; its owner keeps every cent.
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotGuardian.selector, attacker));
        vm.prank(attacker);
        hub.setPlanQuarantined(whale, false);
        hub.setPlanQuarantined(whale, true);
        vm.expectEmit(true, true, false, false, address(hub));
        emit PlanHub.BatchDone(id, 2, 2, true, 0, 0);
        _execAt(id, 2, 1);
        assertEq(usdc.balanceOf(attacker), attackerBefore);
        assertEq(usdc.balanceOf(address(hub)), 0);
        assertEq(btc.balanceOf(address(hub)), 0);
    }

    /// Regression for review H-1 (frozen payout). A payout the asset's issuer has frozen no longer fails the
    /// batch: that plan's share goes to its owner instead and every other plan buys as usual.
    function test_FrozenPayoutIsRedirectedToOwner() public {
        FreezableToken btc = new FreezableToken();
        ImpactPool pool = new ImpactPool(usdc, MockToken(address(btc)), BTC, type(uint128).max);
        uint32 id = hub.listAsset(address(btc), address(pool), address(oracle), BRAIN, 8, true, 100);
        address frozenSink = makeAddr("frozen");
        btc.freeze(frozenSink);
        _fund(alice, 1_000e6);
        _fund(attacker, 1e6 + 1e5);
        vm.prank(alice);
        hub.createPlan(id, _plan(100e6, 1_000e6), address(0));
        vm.prank(attacker);
        uint256 bad = hub.createPlan(id, _plan(1e5, 1e5), frozenSink);

        vm.expectEmit(true, true, true, false, address(hub));
        emit PlanHub.PayoutRedirected(bad, frozenSink, attacker);
        _exec(id, 1);
        assertGt(btc.balanceOf(alice), 0, "alice bought");
        assertGt(btc.balanceOf(attacker), 0, "the frozen payout's share went to its owner");
        assertEq(btc.balanceOf(frozenSink), 0);
        assertEq(btc.balanceOf(address(hub)), 0, "the hub ends empty");
        assertEq(usdc.balanceOf(attacker), 1e5 - 1e5, "the buy was pulled");
    }

    /// Review info: the hub itself cannot be a payout, so no plan can make it hold the asset.
    function test_HubCannotBeAPayout() public {
        MockToken btc = new MockToken(8);
        ImpactPool pool = new ImpactPool(usdc, btc, BTC, type(uint128).max);
        uint32 id = hub.listAsset(address(btc), address(pool), address(oracle), BRAIN, 8, true, 100);
        _fund(alice, 10e6);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.BadPayout.selector, address(hub)));
        hub.createPlan(id, _plan(1e6, 10e6), address(hub));
        vm.prank(alice);
        uint256 pid = hub.createPlan(id, _plan(1e6, 10e6), address(0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.BadPayout.selector, address(hub)));
        hub.requestPayout(pid, address(hub));
    }

    /// Documented behavior (review L-1): the cap is per fixed 30-day window, so up to 2x monthlyCap can be
    /// pulled within a few hours across a window boundary.
    function test_CapIsPerFixedWindow() public {
        MockToken btc = new MockToken(8);
        ImpactPool pool = new ImpactPool(usdc, btc, BTC, type(uint128).max);
        uint32 id = hub.listAsset(address(btc), address(pool), address(oracle), BRAIN, 8, true, 100);
        _fund(alice, 10_000e6);
        vm.prank(alice);
        hub.createPlan(id, PlanHub.Plan({ amount: 1_000e6, interval: 2 hours, monthlyCap: 1_000e6, mode: 1,
            perPct: 5, maxMult: 100, overheat: 30 }), address(0));
        vm.warp(block.timestamp + 30 days - 2 hours);
        oracle.set(int256(BTC), block.timestamp);
        _exec(id, 1);
        vm.warp(block.timestamp + 2 hours);
        oracle.set(int256(BTC), block.timestamp);
        _exec(id, 2);
        assertEq(10_000e6 - 1e6 - usdc.balanceOf(alice), 2_000e6, "2x cap pulled within 2 hours");
    }

    /// MarketMoodLite under the 42k gas that reaches it, compiled locally (no fork).
    function test_MoodLiteFitsGasAndClamps() public {
        address mproxy = address(0xCAFE);
        address brain = address(0xBEEF);
        MarketMoodLite m = new MarketMoodLite(IPayable(payable(mproxy)), brain);
        vm.prank(mproxy);
        (bool ok,) = address(m).call{ gas: 42_000 }(abi.encodeCall(MarketMoodLite.setMood,
            (brain, 20789, 5960714026992, 6311198000000, 6933246000000, 7401377787992, 288216000000, -1946, false,
            197)));
        assertTrue(ok);
        // Known limit (review L-3): a single bad day value (e.g. a timestamp sent as the day) would wedge every
        // later real update. The live brain derives the day from the block time, so it never sends one.
        vm.prank(mproxy);
        m.setMood(brain, 1_800_000_000, 1, 1, 1, 1, 1, 0, true, 100);
        vm.prank(mproxy);
        m.setMood(brain, 20790, 2, 2, 2, 2, 2, 0, true, 100);
        assertEq(m.latest().day, 1_800_000_000, "real day 20790 ignored after one bad day");
        assertEq(m.latest().close, 1);
    }
}
