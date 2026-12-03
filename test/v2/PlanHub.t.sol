// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";
import { MockToken, MockOracle, MockPool } from "./Mocks.sol";

interface ISwapCb {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// A listed pool that asks for twice what it was given to swap.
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

/// PlanHub holds no user funds: USDC is pulled from each owner's wallet at buy time and the asset is paid straight
/// to each plan's payout address, in one atomic batch.
contract PlanHubTest is Test {
    address constant PROXY = address(0x9A0);
    address constant BTC_BRAIN = address(0xB7C);
    address constant ETH_BRAIN = address(0xE7E);
    uint256 constant BTC = 60_000e8;
    uint256 constant ETH = 1_650e8;
    uint256 constant FUNDS = 10_000e6;

    MockToken usdc;
    MockToken cbbtc;
    MockToken weth;
    MockOracle btcOracle;
    MockOracle ethOracle;
    MockPool btcPool;
    MockPool ethPool;
    PlanHub hub;
    uint32 btcId;
    uint32 ethId;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address treasury = makeAddr("treasury");

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockToken(6);
        cbbtc = new MockToken(8);
        weth = new MockToken(18);
        btcOracle = new MockOracle();
        ethOracle = new MockOracle();
        btcOracle.set(int256(BTC), block.timestamp);
        ethOracle.set(int256(ETH), block.timestamp);
        btcPool = new MockPool(usdc, cbbtc, true, BTC);     // USDC is token0, like cbBTC/USDC on Base
        ethPool = new MockPool(weth, usdc, false, ETH);     // WETH is token0, like WETH/USDC on Base
        hub = new PlanHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);
        hub.setTreasury(treasury);
        btcId = hub.listAsset(address(cbbtc), address(btcPool), address(btcOracle), BTC_BRAIN, 8, true, 100);
        ethId = hub.listAsset(address(weth), address(ethPool), address(ethOracle), ETH_BRAIN, 18, false, 100);
        for (uint256 i = 0; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            usdc.mint(u, FUNDS);
            vm.prank(u);
            usdc.approve(address(hub), type(uint256).max);
        }
    }

    function _plan(uint128 amount_, uint8 mode_) internal pure returns (PlanHub.Plan memory) {
        return PlanHub.Plan({ amount: amount_, interval: 7 days, monthlyCap: 1_000e6, mode: mode_, perPct: 5,
            maxMult: 300, overheat: 30 });
    }

    function _open(address who_, uint32 asset_, uint128 amount_) internal returns (uint256) {
        vm.prank(who_);
        return hub.createPlan(asset_, _plan(amount_, 1), address(0));
    }

    function _exec(uint32 asset_, uint256 round_, int256 dist_, bool trend_, uint256 cursor_) internal {
        vm.prank(PROXY);
        hub.execute(asset_ == btcId ? BTC_BRAIN : ETH_BRAIN, asset_, round_, dist_, trend_, cursor_);
    }

    function _spent(address who_) internal view returns (uint256) {
        return FUNDS - usdc.balanceOf(who_);
    }

    function _empty() internal view {
        assertEq(usdc.balanceOf(address(hub)), 0, "hub holds no USDC");
        assertEq(cbbtc.balanceOf(address(hub)), 0, "hub holds no cbBTC");
        assertEq(weth.balanceOf(address(hub)), 0, "hub holds no WETH");
    }

    // ---------------------------------------------------------------- the dial and the batch

    function test_MultiplierTable() public view {
        assertEq(hub.multiplierX100(5, 300, 30, 0), 100);
        assertEq(hub.multiplierX100(5, 300, 30, -1000), 150);
        assertEq(hub.multiplierX100(5, 300, 30, -1906), 195);
        assertEq(hub.multiplierX100(5, 300, 30, -6000), 300, "capped");
        assertEq(hub.multiplierX100(5, 300, 30, 3000), 100);
        assertEq(hub.multiplierX100(5, 300, 30, 4000), 90);
        assertEq(hub.multiplierX100(5, 300, 30, 20000), 50, "floor");
    }

    function test_PullsFromWalletsAndPaysWallets() public {
        _open(alice, btcId, 10e6);
        _open(bob, btcId, 30e6);
        _exec(btcId, 1, -2000, true, 0);                     // 2x
        assertEq(_spent(alice), 20e6, "alice paid her 2x buy from her wallet");
        assertEq(_spent(bob), 60e6);
        assertEq(usdc.balanceOf(treasury), 80_000, "0.1% of 80 USDC went straight to the treasury");
        uint256 a = cbbtc.balanceOf(alice);
        uint256 b = cbbtc.balanceOf(bob);
        assertGt(a, 0, "cbBTC delivered to alice");
        assertApproxEqAbs(b, a * 3, 3, "split pro rata");
        _empty();
    }

    function test_EthPoolWithAssetAsToken0() public {
        _open(alice, ethId, 33e6);
        _exec(ethId, 1, 0, true, 0);
        assertEq(_spent(alice), 33e6);
        assertApproxEqRel(weth.balanceOf(alice), (32.967e6 * 1e18 * 1e2) / ETH, 1e15);
        _empty();
    }

    function test_NotDuePlanIsUntouched() public {
        _open(alice, btcId, 10e6);
        _exec(btcId, 1, 0, true, 0);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 10e6, "one buy per period");
        assertEq(hub.getPlan(1).nextDue, block.timestamp + 7 days);
    }

    function test_MissedPeriodsAreNotBoughtTwice() public {
        _open(alice, btcId, 10e6);
        _exec(btcId, 1, 0, true, 0);
        vm.warp(block.timestamp + 30 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 20e6, "a missed month is one buy, not four");
    }

    function test_GatedModeHoldsInDowntrendAndPullsNothing() public {
        vm.prank(alice);
        hub.createPlan(btcId, _plan(10e6, 2), address(0));
        _exec(btcId, 1, -2000, false, 0);
        assertEq(_spent(alice), 0, "no pull while the trend is down");
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 2, -2000, true, 0);
        assertEq(_spent(alice), 10e6, "1x once the trend is up");
    }

    function test_MonthlyCapBoundsEveryPull() public {
        vm.prank(alice);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 7 days, 50e6, 1, 5, 300, 30), address(0));
        for (uint256 w = 0; w < 4; w++) {
            btcOracle.set(int256(BTC), block.timestamp);
            _exec(btcId, w + 1, -4000, true, 0);            // 3x: wants 30 a week
            vm.warp(block.timestamp + 7 days);
        }
        assertEq(_spent(alice), 50e6, "never more than the cap in a 30-day window");
    }

    function test_UnfundedPlanSkipsOnlyItself() public {
        _open(alice, btcId, 10e6);
        _open(bob, btcId, 10e6);
        vm.prank(alice);
        usdc.approve(address(hub), 0);                       // alice revokes
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0, "nothing pulled from alice");
        assertEq(_spent(bob), 10e6, "bob bought in the same batch");
        assertEq(hub.getPlan(1).nextDue, block.timestamp + 7 days, "alice's period is skipped, not retried");
        _empty();
    }

    function test_EmptyWalletSkipsOnlyItself() public {
        _open(alice, btcId, 10e6);
        _open(bob, btcId, 10e6);
        vm.prank(alice);
        usdc.transfer(makeAddr("elsewhere"), FUNDS);         // alice's wallet is empty
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(bob), 10e6);
        assertEq(cbbtc.balanceOf(alice), 0);
    }

    function test_SwapFailureTakesNothingAndRetries() public {
        _open(alice, btcId, 10e6);
        btcPool.set(BTC, 0, true);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0, "the pull reverted with the failed swap");
        assertEq(hub.getPlan(1).nextDue, block.timestamp, "still due");
        btcPool.set(BTC, 0, false);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 10e6, "retried");
    }

    function test_StaleOracleTakesNothing() public {
        _open(alice, btcId, 10e6);
        vm.warp(block.timestamp + 3 hours);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0);
    }

    function test_SlippageGuardTakesNothing() public {
        _open(alice, btcId, 10e6);
        btcPool.set(BTC, 200, false);                        // the pool fills 2% worse than Chainlink
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0);
    }

    function test_GreedyPoolTakesNothing() public {
        GreedyPool p = new GreedyPool(usdc, cbbtc);
        uint32 id = hub.listAsset(address(cbbtc), address(p), address(btcOracle), BTC_BRAIN, 8, true, 100);
        vm.prank(alice);
        hub.createPlan(id, _plan(10e6, 1), address(0));
        vm.prank(PROXY);
        hub.execute(BTC_BRAIN, id, 1, 0, true, 0);
        assertEq(_spent(alice), 0, "the batch reverted instead of overpaying");
        _empty();
    }

    function test_DuplicateBatchSkipped() public {
        _open(alice, btcId, 10e6);
        _exec(btcId, 1, 0, true, 0);
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 1, 0, true, 0);                         // same round and cursor
        assertEq(_spent(alice), 10e6);
    }

    function test_PausesSkip() public {
        _open(alice, btcId, 10e6);
        hub.setPaused(true);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0, "hub paused");
        hub.setPaused(false);
        vm.prank(alice);
        hub.setPlanPaused(1, true);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 0, "plan paused");
    }

    function test_BatchesContinueByCursor() public {
        hub.setBatchSize(10);
        for (uint256 i = 0; i < 25; i++) _open(i % 2 == 0 ? alice : bob, btcId, 1e6);
        vm.expectEmit(true, true, false, true);
        emit PlanHub.BatchDone(btcId, 1, 10, true, BTC, btcOracle.updatedAt());
        _exec(btcId, 1, 0, true, 0);
        _exec(btcId, 1, 0, true, 10);
        vm.expectEmit(true, true, false, true);
        emit PlanHub.BatchDone(btcId, 1, 25, false, BTC, btcOracle.updatedAt());
        _exec(btcId, 1, 0, true, 20);
        assertEq(_spent(alice) + _spent(bob), 25e6, "every plan bought once");
        _empty();
    }

    function test_SequencerDownOrJustRestartedTakesNothing() public {
        MockOracle seq = new MockOracle();
        hub.setSequencerFeed(address(seq));
        _open(alice, btcId, 10e6);
        seq.set(1, block.timestamp - 3 hours);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0, "down");
        seq.set(0, block.timestamp - 30 minutes);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 0, "inside the grace hour");
        seq.set(0, block.timestamp - 2 hours);
        _exec(btcId, 3, 0, true, 0);
        assertEq(_spent(alice), 10e6);
    }

    // ---------------------------------------------------------------- payouts and ownership

    function test_AssetGoesToThePayoutAddress() public {
        address cold = makeAddr("cold");
        vm.prank(alice);
        hub.createPlan(btcId, _plan(10e6, 1), cold);
        _exec(btcId, 1, 0, true, 0);
        assertEq(cbbtc.balanceOf(alice), 0);
        assertGt(cbbtc.balanceOf(cold), 0, "bought cbBTC went to the cold wallet");
        assertEq(_spent(alice), 10e6, "paid from the owner's wallet");
    }

    function test_PayoutChangeIsTimelockedAndCancellable() public {
        _open(alice, btcId, 10e6);
        address next = makeAddr("next");
        vm.startPrank(alice);
        hub.requestPayout(1, next);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.Timelocked.selector, block.timestamp + 48 hours));
        hub.applyPayout(1);
        hub.cancelPayout(1);
        hub.requestPayout(1, next);
        vm.warp(block.timestamp + 48 hours);
        hub.applyPayout(1);
        vm.stopPrank();
        assertEq(hub.getPlan(1).payout, next);
    }

    function test_OnlyTheOwnerChangesAPlan() public {
        _open(alice, btcId, 10e6);
        vm.startPrank(bob);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotPlanOwner.selector, 1, bob));
        hub.updatePlan(1, _plan(99e6, 1));
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotPlanOwner.selector, 1, bob));
        hub.setPlanPaused(1, true);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotPlanOwner.selector, 1, bob));
        hub.requestPayout(1, bob);
        vm.stopPrank();
    }

    function test_RejectsBadPlans() public {
        vm.startPrank(alice);
        vm.expectRevert(PlanHub.BadPlan.selector);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 7 days, 0, 1, 5, 300, 30), address(0));      // no cap
        vm.expectRevert(PlanHub.BadPlan.selector);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 1 hours, 100e6, 1, 5, 300, 30), address(0)); // too often
        vm.expectRevert(PlanHub.BadPlan.selector);
        hub.createPlan(btcId, PlanHub.Plan(10e6, type(uint64).max, 100e6, 1, 5, 300, 30), address(0));
        vm.expectRevert(PlanHub.BadPlan.selector);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 7 days, 100e6, 3, 5, 300, 30), address(0));  // bad mode
        vm.expectRevert(PlanHub.BadPlan.selector);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 7 days, 100e6, 1, 5, 600, 30), address(0));  // dial too big
        vm.expectRevert(abi.encodeWithSelector(PlanHub.BadAsset.selector, 9));
        hub.createPlan(9, _plan(10e6, 1), address(0));
        vm.stopPrank();
    }

    function test_CreateFeeGoesToTheTreasury() public {
        hub.setCreateFee(1e6);
        _open(alice, btcId, 10e6);
        assertEq(usdc.balanceOf(treasury), 1e6);
        _empty();
        address broke = makeAddr("broke");
        vm.prank(broke);
        vm.expectRevert();
        hub.createPlan(btcId, _plan(10e6, 1), address(0));   // no allowance, no funds: no plan
    }

    // ---------------------------------------------------------------- access and admin

    function test_OnlyProxyAndTheAssetsOwnBrainExecute() public {
        vm.expectRevert();
        hub.execute(BTC_BRAIN, btcId, 1, 0, true, 0);
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotBrain.selector, btcId, address(0xBAD)));
        hub.execute(address(0xBAD), btcId, 1, 0, true, 0);
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotBrain.selector, btcId, ETH_BRAIN));
        hub.execute(ETH_BRAIN, btcId, 1, 0, true, 0);
    }

    function test_BreakerStopsTheAssetUntilAHumanResets() public {
        _open(alice, btcId, 10e6);
        vm.prank(PROXY);
        hub.tripBreaker(BTC_BRAIN, btcId, 1, -2000);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_spent(alice), 0);
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotBrain.selector, btcId, ETH_BRAIN));
        hub.tripBreaker(ETH_BRAIN, btcId, 1, 0);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotGuardian.selector, alice));
        hub.resetBreaker(btcId);
        hub.resetBreaker(btcId);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_spent(alice), 10e6);
    }

    function test_OnlySelfRunsBatchAndOnlyTheSwapPoolCallsBack() public {
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotSelf.selector, address(this)));
        hub.runBatch(btcId, 1, 0, true, 0);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotPool.selector, address(this)));
        hub.uniswapV3SwapCallback(1, -1, "");
    }

    function test_AdminLimits() public {
        vm.expectRevert(bytes("fee"));
        hub.setFeeBps(51);
        vm.expectRevert(bytes("batch"));
        hub.setBatchSize(16);
        vm.expectRevert(bytes("fee"));
        hub.setCreateFee(5e6 + 1);
        vm.expectRevert(bytes("treasury"));
        hub.setTreasury(address(0));
        vm.expectRevert(bytes("role"));
        hub.setRoles(address(0), address(this));
        vm.expectRevert(bytes("slippage"));
        hub.setAssetSlippage(btcId, 101);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(PlanHub.NotAdmin.selector, alice));
        hub.setFeeBps(10);
    }

    function test_ListingChecksFeedDecimalsTokenDecimalsAndPoolOrder() public {
        Oracle18 o18 = new Oracle18();
        vm.expectRevert(PlanHub.BadListing.selector);
        hub.listAsset(address(cbbtc), address(btcPool), address(o18), BTC_BRAIN, 8, true, 100);
        vm.expectRevert(PlanHub.BadListing.selector);
        hub.listAsset(address(cbbtc), address(btcPool), address(btcOracle), BTC_BRAIN, 18, true, 100);
        vm.expectRevert(PlanHub.BadListing.selector);
        hub.listAsset(address(cbbtc), address(btcPool), address(btcOracle), BTC_BRAIN, 8, false, 100);
    }

    function test_SweepRecoversStrayTokens() public {
        usdc.mint(address(hub), 5e6);                        // someone sends USDC to the hub by mistake
        hub.sweep(address(usdc), makeAddr("back"));
        assertEq(usdc.balanceOf(makeAddr("back")), 5e6);
        _empty();
    }

    // ---------------------------------------------------------------- invariant

    /// Whatever the plans and the market: the hub ends every batch empty, owners pay exactly what was bought plus
    /// the fee, and every unit of the swap output reaches a payout address.
    function testFuzz_HubAlwaysEndsEmpty(uint96 a_, uint96 b_, int16 dist_, uint8 n_) public {
        uint128 a = uint128(bound(a_, 1e5, 200e6));
        uint128 b = uint128(bound(b_, 1e5, 200e6));
        uint256 n = bound(n_, 1, 12);
        for (uint256 i = 0; i < n; i++) _open(i % 2 == 0 ? alice : bob, btcId, i % 2 == 0 ? a : b);
        _exec(btcId, 1, int256(dist_) % 9000, true, 0);
        _empty();
        assertEq(_spent(alice) + _spent(bob), usdc.balanceOf(address(btcPool)) + usdc.balanceOf(treasury),
            "owners paid exactly the swap plus the fee");
        assertEq(cbbtc.balanceOf(address(btcPool)), 0, "the pool kept nothing; the hub kept nothing");
        if (_spent(alice) + _spent(bob) > 0) {
            assertGt(cbbtc.balanceOf(alice) + cbbtc.balanceOf(bob), 0, "all output delivered to the owners");
        }
    }
}
