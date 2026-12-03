// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";
import { BallastBrainV2 } from "../../src/v2/BallastBrainV2.sol";
import { MockToken, MockOracle, MockPool } from "./Mocks.sol";

/// Stands in for the Reactive system contract: records subscriptions and queues callback requests.
contract QueueSystem {
    struct Sub {
        uint256 chainId;
        address emitter;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    Sub[] public subs;
    ISystemContract.CallbackConfiguration_V_1_0[] internal _queue;
    uint256 public head;

    function subscribe(uint256 c_, address e_, uint256 t0_, uint256 t1_, uint256 t2_, uint256 t3_) external {
        subs.push(Sub(c_, e_, t0_, t1_, t2_, t3_));
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external { }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        _queue.push(config_);
    }

    function pending() external view returns (uint256) {
        return _queue.length - head;
    }

    function pop() external returns (ISystemContract.CallbackConfiguration_V_1_0 memory c) {
        c = _queue[head++];
    }

    function subCount() external view returns (uint256) {
        return subs.length;
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }
}

/// The full Reactive loop, on one chain: brain -> callback proxy -> PlanHub -> hub events -> brain.
/// Users keep their USDC in their own wallets; bought cbBTC lands in their wallets in the same batch.
contract LoopTest is Test {
    address constant SYSTEM = 0x8888888888888888888888888888888888888888;
    address constant CRON = 0x0000000000000000000000000000000000fffFfF;
    uint256 constant CRON10000 = 0xd214e1d84db704ed42d37f538ea9bf71e44ba28bc1cc088b2f5deca654677a56;
    uint256 constant ANSWER = 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f;
    uint256 constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    address constant PROXY = address(0x9A0);
    uint256 constant BASE = 8453;
    uint256 constant DAY = 86400;
    uint256 constant BTC = 60_000e8;
    uint256 constant PROXY_OVERHEAD = 130_000;

    QueueSystem system;
    MockToken usdc;
    MockToken cbbtc;
    MockToken weth;
    MockOracle oracle;
    MockOracle ethOracle;
    MockPool pool;
    MockPool ethPool;
    PlanHub hub;
    BallastBrainV2 brain;
    uint32 btcId;
    uint32 ethId;
    uint256 px = BTC;                                  // what the Chainlink feed reports at the next tick

    function setUp() public {
        vm.warp(20_800 * DAY + 100);
        vm.etch(SYSTEM, address(new QueueSystem()).code);
        system = QueueSystem(SYSTEM);
        usdc = new MockToken(6);
        cbbtc = new MockToken(8);
        weth = new MockToken(18);
        oracle = new MockOracle();
        ethOracle = new MockOracle();
        oracle.set(int256(BTC), block.timestamp);
        ethOracle.set(int256(1_650e8), block.timestamp);
        pool = new MockPool(usdc, cbbtc, true, BTC);
        ethPool = new MockPool(weth, usdc, false, 1_650e8);
        hub = new PlanHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);                          // keeps wallet math round; the fee has its own test

        brain = new BallastBrainV2(BASE, address(0));    // default: prices come from the hub's round events
        btcId = hub.listAsset(address(cbbtc), address(pool), address(oracle), address(brain), 8, true, 100);
        ethId = hub.listAsset(address(weth), address(ethPool), address(ethOracle), address(0xE7E), 18, false, 100);
        brain.wire(address(hub), btcId, 0);
        // Late Nov 2026 shape: close 20% under the 200-day average, EMA20 under EMA50 (downtrend).
        brain.seed(block.timestamp / DAY, BTC, 61_000e8, 66_000e8, 75_000e8);
    }

    // ---------------------------------------------------------------- the relay

    /// Deliver queued callbacks through the proxy (injecting the brain's address, as Reactive does) and
    /// feed the hub's events back to the brain, until the loop goes quiet.
    function _pump() internal returns (uint256 delivered) {
        while (system.pending() > 0) {
            _deliver(system.pop());
            delivered++;
        }
    }

    function _deliver(ISystemContract.CallbackConfiguration_V_1_0 memory c_) internal {
        assertEq(c_.chainId, BASE);
        assertEq(c_.recipient, address(hub));
        bytes memory p = c_.payload;
        address rc = address(brain);
        assembly {
            mstore(add(p, 36), rc)     // first argument after the selector
        }
        vm.recordLogs();
        vm.prank(PROXY);
        // Measured on mainnet: the Base proxy keeps about 130k gas of each callback's limit for itself.
        (bool ok,) = address(hub).call{ gas: c_.gasLimit - PROXY_OVERHEAD }(p);
        assertTrue(ok, "callback reverted");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(hub)) _react(logs[i]);
        }
    }

    /// Delivers a hub log only if one of the brain's subscriptions matches it, like the network does.
    function _react(Vm.Log memory l_) internal {
        uint256[4] memory t;
        for (uint256 j = 0; j < l_.topics.length; j++) t[j] = uint256(l_.topics[j]);
        bool matched;
        for (uint256 s = 0; s < system.subCount(); s++) {
            (uint256 c, address e, uint256 t0, uint256 t1, uint256 t2, uint256 t3) = system.subs(s);
            if (c != BASE || e != l_.emitter || t0 != t[0]) continue;
            if ((t1 == IGNORE || t1 == t[1]) && (t2 == IGNORE || t2 == t[2]) && (t3 == IGNORE || t3 == t[3])) {
                matched = true;
                break;
            }
        }
        if (!matched) return;
        IReactive.LogRecord memory r;
        r.chainId = BASE;
        r.contractAddress = l_.emitter;
        r.topic0 = t[0];
        r.topic1 = t[1];
        r.topic2 = t[2];
        r.topic3 = t[3];
        r.data = l_.data;
        vm.prank(SYSTEM);
        brain.react(r);
    }

    function _log(uint256 chainId_, address from_, uint256 topic0_, uint256 topic1_, bytes memory data_) internal {
        IReactive.LogRecord memory r;
        r.chainId = chainId_;
        r.contractAddress = from_;
        r.topic0 = topic0_;
        r.topic1 = topic1_;
        r.data = data_;
        vm.prank(SYSTEM);
        brain.react(r);
    }

    function _cron() internal {
        oracle.set(int256(px), block.timestamp);      // the feed stays fresh between ticks
        pool.set(px, pool.haircutBps(), pool.fail());  // and the pool trades at it
        _log(block.chainid, CRON, CRON10000, 0, abi.encode(block.number));
    }

    function _tick(uint256 price_) internal {
        px = price_;
        _cron();
        _pump();
    }

    function _price(uint256 p_) internal {
        _log(BASE, address(oracle), ANSWER, p_, abi.encode(block.timestamp));
    }

    function _user(uint256 id_) internal returns (address) {
        return makeAddr(string(abi.encode(id_)));
    }

    /// USDC still in a plan owner's wallet, and the cbBTC that arrived there.
    function _cash(uint256 id_) internal returns (uint256) {
        return usdc.balanceOf(_user(id_));
    }

    function _coins(uint256 id_) internal returns (uint256) {
        return cbbtc.balanceOf(_user(id_));
    }

    /// Opens a plan as a user would: 100 USDC in the wallet, an allowance, no deposit. The PlanCreated log
    /// reaches the brain like any other hub event.
    function _open(uint32 asset_, uint128 amount_) internal returns (uint256 id) {
        address u = _user(hub.planCount() + 1);
        usdc.mint(u, 100e6);
        vm.startPrank(u);
        usdc.approve(address(hub), type(uint256).max);
        vm.recordLogs();
        id = hub.createPlan(asset_, PlanHub.Plan(amount_, 7 days, 1_000e6, 1, 5, 300, 30), address(0));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(hub)) _react(logs[i]);
        }
    }

    function _openQuiet(uint256 n_) internal {
        uint256 gap = brain.fastGap();
        brain.setTiming(0, 6 hours, type(uint64).max);     // no fast rounds while filling
        for (uint256 i = 0; i < n_; i++) _open(btcId, 10e6);
        while (system.pending() > 0) system.pop();          // drop anything queued while filling
        brain.setTiming(0, 6 hours, gap);
    }

    // ---------------------------------------------------------------- tests

    function test_SubscribesToItsAssetOnly() public view {
        // cron at construction (no feed by default), then four hub streams filtered by asset id.
        assertEq(system.subCount(), 5);
        (, address e,,,,) = system.subs(0);
        assertEq(e, CRON, "no feed subscription: prices come from the hub");
        (,,, uint256 t1,, uint256 t3) = system.subs(1);
        assertEq(t3, btcId, "PlanCreated filtered by asset in topic3");
        assertEq(t1, IGNORE);
        (,,, t1,,) = system.subs(2);
        assertEq(t1, btcId, "BatchDone filtered by asset in topic1");
    }

    function test_CronRoundWalksEveryBatchThroughEvents() public {
        _openQuiet(100);
        _cron();
        assertEq(_pump(), (100 + hub.batchSize() - 1) / hub.batchSize(), "one callback per batch, continued by BatchDone");
        assertFalse(brain.inProgress());
        for (uint256 id = 1; id <= 100; id++) {
            // -20% from the average, perPct 5: 2x the 10 USDC base, pulled from the wallet.
            assertEq(_cash(id), 80e6, "every plan bought once, at 2x");
            assertGt(_coins(id), 0, "cbBTC delivered to the wallet");
        }
        assertEq(usdc.balanceOf(address(hub)), 0, "the hub holds no USDC");
        assertEq(cbbtc.balanceOf(address(hub)), 0, "the hub holds no cbBTC");
        // Nothing is due again until next week: the next tick walks the list and buys nothing.
        vm.warp(block.timestamp + 3 hours);
        _cron();
        _pump();
        assertEq(_cash(1), 80e6);
    }

    function test_NewPlanIsServedFromTheEvent() public {
        _openQuiet(50);
        _cron();
        _pump();
        vm.warp(block.timestamp + 1 hours);
        uint256 id = _open(btcId, 20e6);
        assertEq(system.pending(), 1, "one fast callback from PlanCreated");
        _pump();
        assertEq(_cash(id), 60e6, "first buy without waiting for a tick");
        assertEq(_cash(1), 80e6, "older plans untouched");
    }

    function test_FastLaneIsRateLimited() public {
        _open(btcId, 10e6);
        _open(btcId, 10e6);
        assertEq(system.pending(), 1, "a second plan within fastGap waits for the batch or the tick");
        _pump();
        assertEq(_cash(1), 80e6);
        assertEq(_cash(2), 80e6, "the first fast batch covered both");
    }

    function test_OtherAssetsEventsAreIgnored() public {
        _open(ethId, 10e6);
        assertEq(system.pending(), 0);
        assertEq(brain.knownPlans(), 0);
    }

    function test_FailedSwapEndsTheRoundAndTheNextTickRetries() public {
        _openQuiet(3);
        pool.set(BTC, 0, true);
        _cron();
        _pump();
        assertFalse(brain.inProgress(), "Skipped ends the round");
        assertEq(_cash(1), 100e6, "nothing charged");
        pool.set(BTC, 0, false);
        vm.warp(block.timestamp + 2 hours);
        _cron();
        _pump();
        assertEq(_cash(1), 80e6, "retried on the next tick");
    }

    function test_PriceJumpBetweenRoundsTripsTheBreaker() public {
        _openQuiet(2);
        _tick(BTC);
        assertEq(brain.lastPrice(), BTC, "sampled from BatchDone");
        assertEq(_cash(1), 80e6);

        // Next tick the feed reads 20% lower. That round still buys (the swap is checked against the feed), its
        // BatchDone carries the new price, and the brain trips the breaker in one callback.
        vm.warp(block.timestamp + 7 days);
        _tick((BTC * 80) / 100);
        assertTrue(brain.breakerRequested());
        (,,,,, bool breaker,,,) = hub.assets(btcId);
        assertTrue(breaker, "asset stopped");

        vm.warp(block.timestamp + 7 days);
        uint256 before = _cash(1);
        _tick((BTC * 60) / 100);
        assertEq(_cash(1), before, "no buys while the breaker stands");
        assertFalse(brain.inProgress(), "Skipped ends the round");
        assertEq(brain.lastPrice(), (BTC * 60) / 100, "Skipped still carries the price");
        assertEq(system.pending(), 0, "no repeat trips while it stands");

        vm.recordLogs();
        hub.resetBreaker(btcId);                            // a human decision
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) _react(logs[i]);
        assertFalse(brain.breakerRequested(), "brain re-arms on BreakerReset");
    }

    function test_FeedModeTripsWithinSeconds() public {
        brain.setFeed(address(oracle));                     // optional direct subscription
        assertEq(brain.feed(), address(oracle));
        assertEq(system.subCount(), 6);
        _log(BASE, address(oracle), ANSWER, BTC, abi.encode(block.timestamp));
        vm.warp(block.timestamp + 30);
        _log(BASE, address(oracle), ANSWER, (BTC * 80) / 100, abi.encode(block.timestamp));
        assertTrue(brain.breakerRequested(), "tripped on the feed update itself");
        assertEq(_pump(), 1);
        brain.setFeed(address(0));
        _log(BASE, address(oracle), ANSWER, BTC / 2, abi.encode(block.timestamp + 60));
        assertEq(brain.lastPrice(), (BTC * 80) / 100, "feed ignored once removed");
    }

    function test_OldOrRepeatedSamplesAreIgnored() public {
        _tick(BTC);
        uint256 at = brain.lastSampleAt();
        // A second batch of the same round reports the same updatedAt: nothing changes.
        oracle.set(int256(BTC / 2), at);                    // same timestamp, different answer
        brain.setJumpBps(5000);
        vm.warp(block.timestamp + 3 hours);
        _log(block.chainid, CRON, CRON10000, 0, abi.encode(block.number));
        _pump();
        assertEq(brain.lastPrice(), BTC, "a sample no newer than the last is ignored");
    }

    function test_BrokenFeedStillEndsTheRound() public {
        _openQuiet(1);
        oracle.set(-1, block.timestamp);
        _log(block.chainid, CRON, CRON10000, 0, abi.encode(block.number));
        _pump();
        assertFalse(brain.inProgress(), "Skipped arrived with a zero price and ended the round");
        assertEq(brain.lastPrice(), BTC, "a zero sample is ignored");
        assertEq(_cash(1), 100e6, "nothing charged");
    }

    function test_LostCallbackIsAbandonedAfterStall() public {
        _openQuiet(1);
        _cron();
        system.pop();                                       // the callback never arrives
        assertTrue(brain.inProgress());
        vm.warp(block.timestamp + 2 hours);
        _cron();
        assertEq(system.pending(), 0, "still waiting inside stallAfter");
        vm.warp(block.timestamp + 5 hours);
        _cron();
        assertEq(system.pending(), 1, "a fresh round after the stall");
        _pump();
        assertEq(_cash(1), 80e6);
    }

    function test_DailyCloseMovesTheDial() public {
        brain.setJumpBps(5000);
        assertEq(brain.distanceBps(), -2000);
        // Samples arrive with each round. The first sample of a new UTC day closes yesterday at the last one.
        _tick(75_000e8);
        vm.warp(block.timestamp + DAY);
        _tick(76_000e8);
        assertEq(brain.prevClose(), 75_000e8);
        assertEq(brain.ema200(), 75_000e8);
        assertEq(brain.distanceBps(), 0, "back at the average: the next round buys 1x");
        assertEq(brain.ema20(), 61_000e8 + (uint256(14_000e8) * 2) / 21);
        assertFalse(brain.up(), "close equal to the average is not an uptrend");
    }

    function test_ReplacementBrainIsNotADuplicate() public {
        _openQuiet(1);
        _cron();
        _pump();
        BallastBrainV2 next = new BallastBrainV2(BASE, address(0));
        next.wire(address(hub), btcId, 1);
        next.seed(block.timestamp / DAY, BTC, 61_000e8, 66_000e8, 75_000e8);
        hub.setAssetBrain(btcId, address(next));
        brain = next;
        vm.warp(block.timestamp + 7 days);
        _cron();
        _pump();
        assertEq(_cash(1), 60e6, "round 1 of the new brain ran");
    }

    function test_OnlyTheSystemCanReact() public {
        IReactive.LogRecord memory r;
        vm.expectRevert();
        brain.react(r);
    }

    function test_OnlyOwnerConfigures() public {
        vm.startPrank(address(0xBAD));
        vm.expectRevert(abi.encodeWithSelector(BallastBrainV2.NotOwner.selector, address(0xBAD)));
        brain.setJumpBps(5000);
        vm.expectRevert(abi.encodeWithSelector(BallastBrainV2.NotOwner.selector, address(0xBAD)));
        brain.seed(0, 1, 1, 1, 1);
        vm.stopPrank();
        vm.expectRevert(BallastBrainV2.AlreadySeeded.selector);
        brain.seed(0, 1, 1, 1, 1);
        vm.expectRevert(BallastBrainV2.OutOfRange.selector);
        brain.setJumpBps(0);
        vm.expectRevert(BallastBrainV2.OutOfRange.selector);
        brain.setGasLimits(1_000_000, 150_000);
        vm.expectRevert(BallastBrainV2.AlreadyWired.selector);
        brain.wire(address(hub), ethId, 0);
    }
}
