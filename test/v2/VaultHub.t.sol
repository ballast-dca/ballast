// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { VaultHub } from "../../src/v2/VaultHub.sol";

contract MockToken {
    uint8 public decimals;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(uint8 d_) {
        decimals = d_;
    }

    function mint(address to_, uint256 a_) external {
        balanceOf[to_] += a_;
    }

    function approve(address s_, uint256 a_) external returns (bool) {
        allowance[msg.sender][s_] = a_;
        return true;
    }

    function transfer(address to_, uint256 a_) external returns (bool) {
        require(balanceOf[msg.sender] >= a_, "balance");
        balanceOf[msg.sender] -= a_;
        balanceOf[to_] += a_;
        return true;
    }

    function transferFrom(address f_, address to_, uint256 a_) external returns (bool) {
        require(balanceOf[f_] >= a_ && allowance[f_][msg.sender] >= a_, "allowance");
        allowance[f_][msg.sender] -= a_;
        balanceOf[f_] -= a_;
        balanceOf[to_] += a_;
        return true;
    }
}

contract MockOracle {
    uint8 public decimals = 8;
    int256 public price;
    uint256 public updatedAt;

    function set(int256 p_, uint256 at_) external {
        price = p_;
        updatedAt = at_;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, price, updatedAt, updatedAt, 1);
    }
}

interface ISwapCallback {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// Fills USDC -> asset at a fixed price (8 decimals) minus a haircut, in either token order.
contract MockPool {
    MockToken public token0;
    MockToken public token1;
    bool public usdcIsToken0;
    uint256 public price;
    uint256 public haircutBps;
    bool public fail;

    constructor(MockToken t0_, MockToken t1_, bool usdcIsToken0_, uint256 price_) {
        token0 = t0_;
        token1 = t1_;
        usdcIsToken0 = usdcIsToken0_;
        price = price_;
    }

    function set(uint256 price_, uint256 haircutBps_, bool fail_) external {
        price = price_;
        haircutBps = haircutBps_;
        fail = fail_;
    }

    function swap(address recipient_, bool zeroForOne_, int256 amountSpecified_, uint160, bytes calldata data_)
        external
        returns (int256 d0, int256 d1)
    {
        require(!fail, "pool down");
        require(zeroForOne_ == usdcIsToken0, "only USDC in");
        uint256 inAmt = uint256(amountSpecified_);
        MockToken usdc = usdcIsToken0 ? token0 : token1;
        MockToken asset = usdcIsToken0 ? token1 : token0;
        uint256 out = (inAmt * (10 ** asset.decimals()) * 1e2) / price;
        out = (out * (10000 - haircutBps)) / 10000;
        asset.mint(address(this), out);
        asset.transfer(recipient_, out);
        uint256 before = usdc.balanceOf(address(this));
        if (usdcIsToken0) {
            d0 = int256(inAmt);
            d1 = -int256(out);
        } else {
            d0 = -int256(out);
            d1 = int256(inAmt);
        }
        ISwapCallback(msg.sender).uniswapV3SwapCallback(d0, d1, data_);
        require(usdc.balanceOf(address(this)) >= before + inAmt, "not paid");
    }
}

contract VaultHubTest is Test {
    address constant PROXY = address(0x9A0);
    address constant BTC_BRAIN = address(0xB7C);
    address constant ETH_BRAIN = address(0xE7E);
    uint256 constant BTC = 60_000e8;
    uint256 constant ETH = 1_650e8;

    MockToken usdc;
    MockToken cbbtc;
    MockToken weth;
    MockOracle btcOracle;
    MockOracle ethOracle;
    MockPool btcPool;
    MockPool ethPool;
    VaultHub hub;
    uint32 btcId;
    uint32 ethId;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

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
        hub = new VaultHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);                          // existing balance math; the fee has its own test
        btcId = hub.listAsset(address(cbbtc), address(btcPool), address(btcOracle), BTC_BRAIN, 8, true, 100);
        ethId = hub.listAsset(address(weth), address(ethPool), address(ethOracle), ETH_BRAIN, 18, false, 100);
        for (uint256 i = 0; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            usdc.mint(u, 1_000_000e6);
            vm.prank(u);
            usdc.approve(address(hub), type(uint256).max);
        }
    }

    function _plan(uint128 amount_, uint8 mode_) internal pure returns (VaultHub.Plan memory) {
        return VaultHub.Plan({ amount: amount_, interval: 7 days, monthlyCap: 0, mode: mode_, perPct: 5,
            maxMult: 300, overheat: 30 });
    }

    function _open(address who_, uint32 asset_, uint128 amount_, uint256 dep_) internal returns (uint256) {
        vm.prank(who_);
        return hub.createVault(asset_, _plan(amount_, 1), dep_, address(0));
    }

    function _exec(uint32 asset_, uint256 round_, int256 dist_, bool trend_, uint256 cursor_) internal {
        vm.prank(PROXY);
        hub.execute(asset_ == btcId ? BTC_BRAIN : ETH_BRAIN, asset_, round_, dist_, trend_, cursor_);
    }

    function _usdcIn(uint256 id_) internal view returns (uint256) {
        return hub.getVault(id_).usdc;
    }

    function _assetIn(uint256 id_) internal view returns (uint256) {
        return hub.getVault(id_).asset;
    }

    // ---------------------------------------------------------------- dial

    function test_MultiplierTable() public view {
        assertEq(hub.multiplierX100(5, 300, 30, 0), 100);
        assertEq(hub.multiplierX100(5, 300, 30, -1906), 195);       // the first live loop
        assertEq(hub.multiplierX100(5, 300, 30, -2000), 200);
        assertEq(hub.multiplierX100(5, 300, 30, -4000), 300);
        assertEq(hub.multiplierX100(5, 300, 30, -6000), 300);       // capped
        assertEq(hub.multiplierX100(5, 300, 30, 3000), 100);
        assertEq(hub.multiplierX100(5, 300, 30, 6000), 70);         // 60% above: 30 points past the threshold
        assertEq(hub.multiplierX100(5, 300, 30, 20000), 50);        // floor
        assertEq(hub.multiplierX100(10, 400, 30, -2000), 300);      // a stronger personal dial
        assertEq(hub.multiplierX100(0, 100, 30, -4000), 100);       // plain DCA
    }

    // ---------------------------------------------------------------- execution

    function test_PooledBuySizedByDialAndSplitProRata() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        uint256 b = _open(bob, btcId, 20e6, 100e6);
        _exec(btcId, 1, -1906, false, 0);
        // 1.95x: alice 19.5, bob 39.0 USDC; 0.1% fee each.
        assertEq(_usdcIn(a), 100e6 - 19.5e6);
        assertEq(_usdcIn(b), 100e6 - 39e6);
        assertEq(hub.feesAccrued(), 19_500 + 39_000);
        uint256 total = _assetIn(a) + _assetIn(b);
        assertEq(total, cbbtc.balanceOf(address(hub)), "asset balances must sum to the hub's holdings");
        assertApproxEqAbs(_assetIn(b), 2 * _assetIn(a), 1, "pro rata");
        assertEq(total, ((19.5e6 + 39e6 - 58_500) * 1e10) / BTC);
    }

    function test_EthPoolWithAssetAsToken0() public {
        uint256 a = _open(alice, ethId, 50e6, 100e6);
        _exec(ethId, 1, 0, true, 0);
        assertEq(_assetIn(a), ((50e6 - 50_000) * 1e20) / ETH);
        assertEq(weth.balanceOf(address(hub)), _assetIn(a));
    }

    function test_NotDueVaultIsUntouched() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        _exec(btcId, 1, 0, true, 0);
        uint256 afterFirst = _usdcIn(a);
        _exec(btcId, 2, 0, true, 0);                 // same week: not due
        assertEq(_usdcIn(a), afterFirst);
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 3, 0, true, 0);
        assertEq(_usdcIn(a), afterFirst - 10e6);
    }

    function test_MissedPeriodsAreNotBoughtTwice() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        _exec(btcId, 1, 0, true, 0);
        vm.warp(block.timestamp + 30 days);          // four weeks without a tick
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_usdcIn(a), 100e6 - 20e6, "one buy per execution, not a catch-up");
        assertGe(hub.getVault(a).nextDue, block.timestamp + 7 days - 1);
    }

    function test_GatedModeHoldsInDowntrend() public {
        vm.prank(alice);
        uint256 a = hub.createVault(btcId, _plan(10e6, 2), 100e6, address(0));
        _exec(btcId, 1, -3000, false, 0);
        assertEq(_usdcIn(a), 100e6, "no buy while the trend is down");
        assertEq(hub.getVault(a).nextDue, block.timestamp + 7 days, "the period is used up");
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 2, -3000, true, 0);
        assertEq(_usdcIn(a), 90e6, "gated buys are 1x, not dialed");
    }

    function test_MonthlyCapLimitsTheDial() public {
        VaultHub.Plan memory p = _plan(10e6, 1);
        p.monthlyCap = 25e6;
        vm.prank(alice);
        uint256 a = hub.createVault(btcId, p, 200e6, address(0));
        _exec(btcId, 1, -4000, true, 0);             // wants 30, cap allows 25
        assertEq(_usdcIn(a), 175e6);
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 2, -4000, true, 0);             // nothing left in this 30-day window
        assertEq(_usdcIn(a), 175e6);
        vm.warp(block.timestamp + 24 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 3, -4000, true, 0);             // new window
        assertEq(_usdcIn(a), 150e6);
    }

    function test_BuysWhatIsLeftAndSkipsDust() public {
        uint256 a = _open(alice, btcId, 10e6, 4e6);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 0, "spends the 4 USDC left");
        uint256 b = _open(bob, btcId, 10e6, 0.05e6);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_usdcIn(b), 0.05e6, "below MIN_BUY: kept");
    }

    // ---------------------------------------------------------------- failures roll back

    function test_SwapFailureChargesNothingAndRetries() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        btcPool.set(BTC, 0, true);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 100e6);
        assertEq(hub.feesAccrued(), 0);
        assertEq(hub.getVault(a).nextDue, block.timestamp, "still due");
        btcPool.set(BTC, 0, false);
        _exec(btcId, 2, 0, true, 0);
        assertEq(_usdcIn(a), 90e6);
    }

    function test_StaleOracleChargesNothing() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        btcOracle.set(int256(BTC), block.timestamp - 3 hours);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 100e6);
    }

    function test_SlippageGuardChargesNothing() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        btcPool.set(BTC, 500, false);                // pool fills 5% worse than the oracle, guard is 1%
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 100e6);
        assertEq(cbbtc.balanceOf(address(hub)), 0);
    }

    function test_DuplicateBatchSkipped() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        _exec(btcId, 1, 0, true, 0);
        vm.warp(block.timestamp + 7 days);
        btcOracle.set(int256(BTC), block.timestamp);
        _exec(btcId, 1, 0, true, 0);                 // same (asset, round, cursor) delivered twice
        assertEq(_usdcIn(a), 90e6);
    }

    function test_PausedSkipsButWithdrawWorks() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        hub.setPaused(true);
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 100e6);
        vm.prank(alice);
        hub.withdraw(a, 100e6, 0);
        assertEq(usdc.balanceOf(alice), 1_000_000e6);
    }

    // ---------------------------------------------------------------- batching

    function test_BatchesContinueByCursor() public {
        hub.setBatchSize(30);
        for (uint256 i = 0; i < 70; i++) _open(i % 2 == 0 ? alice : bob, btcId, 1e6, 10e6);
        vm.expectEmit(true, true, false, true);
        emit VaultHub.BatchDone(btcId, 1, 30, true, BTC, btcOracle.updatedAt());   // batch size 30, price sampled
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(30), 9e6);
        assertEq(_usdcIn(31), 10e6, "not in the first batch");
        _exec(btcId, 1, 0, true, 30);
        vm.expectEmit(true, true, false, true);
        emit VaultHub.BatchDone(btcId, 1, 70, false, BTC, btcOracle.updatedAt());
        _exec(btcId, 1, 0, true, 60);
        assertEq(_usdcIn(70), 9e6);
        uint256 sum;
        for (uint256 i = 1; i <= 70; i++) sum += _assetIn(i);
        assertEq(sum, cbbtc.balanceOf(address(hub)));
    }

    function test_SequencerDownOrJustRestartedChargesNothing() public {
        MockOracle seq = new MockOracle();
        hub.setSequencerFeed(address(seq));
        uint256 id = _open(alice, btcId, 10e6, 100e6);

        seq.set(1, block.timestamp - 3 hours);                   // 1 = sequencer down
        _exec(btcId, 1, 0, true, 0);
        assertEq(_usdcIn(id), 100e6, "down: batch skipped, nothing charged");

        seq.set(0, block.timestamp - 30 minutes);                // back up, but inside the grace hour
        _exec(btcId, 2, 0, true, 0);
        assertEq(_usdcIn(id), 100e6, "grace: still skipped");

        seq.set(0, block.timestamp - 2 hours);                   // up for two hours
        _exec(btcId, 3, 0, true, 0);
        assertEq(_usdcIn(id), 90e6, "bought once the sequencer is trusted again");
    }

    function test_RolesCannotBeZeroed() public {
        vm.expectRevert(bytes("role"));
        hub.setRoles(address(0), address(this));
        vm.expectRevert(bytes("role"));
        hub.setRoles(address(this), address(0));
    }

    // ---------------------------------------------------------------- access

    function test_OnlyProxyAndTheAssetsOwnBrainExecute() public {
        vm.expectRevert();
        hub.execute(BTC_BRAIN, btcId, 1, 0, true, 0);              // not through the proxy
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(VaultHub.NotBrain.selector, btcId, address(0xBAD)));
        hub.execute(address(0xBAD), btcId, 1, 0, true, 0);
        vm.prank(PROXY);
        vm.expectRevert(abi.encodeWithSelector(VaultHub.NotBrain.selector, btcId, ETH_BRAIN));
        hub.execute(ETH_BRAIN, btcId, 1, 0, true, 0);               // a brain is confined to its asset
    }

    // ---------------------------------------------------------------- security

    function test_BreakerStopsTheAssetUntilAHumanResets() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        uint256 e = _open(bob, ethId, 10e6, 100e6);
        vm.prank(PROXY);
        hub.tripBreaker(BTC_BRAIN, btcId, 1, -250);                 // e.g. pool 2.5% off Chainlink
        _exec(btcId, 1, 0, true, 0);
        _exec(ethId, 1, 0, true, 0);
        assertEq(_usdcIn(a), 100e6, "tripped asset does not trade");
        assertEq(_usdcIn(e), 90e6, "other assets keep running");
        vm.prank(bob);
        vm.expectRevert();
        hub.resetBreaker(btcId);
        hub.resetBreaker(btcId);                                    // guardian
        _exec(btcId, 2, 0, true, 0);
        assertEq(_usdcIn(a), 90e6);
    }

    function test_OnlyTheAssetsBrainTripsTheBreaker() public {
        vm.prank(PROXY);
        vm.expectRevert();
        hub.tripBreaker(ETH_BRAIN, btcId, 1, 0);
        vm.expectRevert();
        hub.tripBreaker(BTC_BRAIN, btcId, 1, 0);                    // not through the proxy
    }

    function test_WithdrawalsOnlyGoToThePayoutAddress() public {
        address cold = makeAddr("cold");
        vm.prank(alice);
        uint256 a = hub.createVault(btcId, _plan(10e6, 1), 100e6, cold);
        vm.prank(alice);
        hub.withdraw(a, 40e6, 0);
        assertEq(usdc.balanceOf(cold), 40e6);
    }

    function test_PayoutChangeIsTimelockedAndCancellable() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        address thief = makeAddr("thief");
        vm.startPrank(alice);
        hub.requestPayout(a, thief);
        vm.expectRevert();
        hub.applyPayout(a);                                         // 48 hours not passed
        hub.cancelPayout(a);
        vm.warp(block.timestamp + 3 days);
        vm.expectRevert();
        hub.applyPayout(a);                                         // nothing pending
        address next = makeAddr("next");
        hub.requestPayout(a, next);
        vm.warp(block.timestamp + 48 hours);
        hub.applyPayout(a);
        hub.withdraw(a, 100e6, 0);
        vm.stopPrank();
        assertEq(usdc.balanceOf(next), 100e6);
        assertEq(usdc.balanceOf(thief), 0);
        vm.prank(bob);
        vm.expectRevert();
        hub.requestPayout(a, bob);
    }

    function test_NoAdminPathToVaultFunds() public {
        _open(alice, btcId, 10e6, 100e6);
        hub.setFeeBps(50);
        hub.sweepFees(address(this));                               // only accrued fees, none yet
        assertEq(usdc.balanceOf(address(hub)), 100e6);
    }

    function test_OnlySelfRunsBatchAndOnlySwapPoolCallsBack() public {
        vm.expectRevert();
        hub.runBatch(btcId, 1, 0, true, 0);
        vm.prank(address(btcPool));
        vm.expectRevert();
        hub.uniswapV3SwapCallback(1e6, 0, "");
    }

    function test_OnlyOwnerChangesOrWithdraws() public {
        uint256 a = _open(alice, btcId, 10e6, 100e6);
        vm.startPrank(bob);
        vm.expectRevert();
        hub.withdraw(a, 1, 0);
        vm.expectRevert();
        hub.updatePlan(a, _plan(1e6, 1));
        hub.deposit(a, 5e6);                         // anyone may add (gift plans)
        vm.stopPrank();
        assertEq(_usdcIn(a), 105e6);
        vm.prank(alice);
        hub.updatePlan(a, _plan(2e6, 1));
        assertEq(hub.getVault(a).amount, 2e6);
    }

    function test_AdminLimits() public {
        vm.expectRevert();
        hub.setFeeBps(51);
        hub.setFeeBps(50);
        _open(alice, btcId, 10e6, 100e6);
        _exec(btcId, 1, 0, true, 0);
        hub.sweepFees(bob);
        assertEq(usdc.balanceOf(bob), 1_000_000e6 + 50_000);
        vm.prank(bob);
        vm.expectRevert();
        hub.setPaused(true);
    }

    function test_RejectsBadPlans() public {
        VaultHub.Plan memory p = _plan(10e6, 1);
        p.interval = 1 hours;
        vm.prank(alice);
        vm.expectRevert(VaultHub.BadPlan.selector);
        hub.createVault(btcId, p, 0, address(0));
        p = _plan(10e6, 3);
        vm.prank(alice);
        vm.expectRevert(VaultHub.BadPlan.selector);
        hub.createVault(btcId, p, 0, address(0));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(VaultHub.BadAsset.selector, uint32(9)));
        hub.createVault(9, _plan(10e6, 1), 0, address(0));
    }

    // ---------------------------------------------------------------- invariant

    /// Across random plans, deposits, distances and weeks, vault balances always add up to what the hub holds.
    function testFuzz_BalancesAlwaysAddUp(uint96 seed_, int16 dist_, uint8 weeks_) public {
        uint256 n = 6;
        for (uint256 i = 0; i < n; i++) {
            uint128 amt = uint128(1e6 + (uint256(keccak256(abi.encode(seed_, i))) % 50e6));
            uint256 dep = uint256(keccak256(abi.encode(seed_, i, "d"))) % 300e6;
            _open(i % 2 == 0 ? alice : bob, i % 3 == 0 ? ethId : btcId, amt, dep);
        }
        int256 dist = int256(dist_) % 9000;
        uint256 rounds = uint256(weeks_) % 12 + 1;
        for (uint256 r = 1; r <= rounds; r++) {
            _exec(btcId, r, dist, r % 2 == 0, 0);
            _exec(ethId, r, -dist, r % 3 != 0, 0);
            vm.warp(block.timestamp + 7 days);
            btcOracle.set(int256(BTC), block.timestamp);
            ethOracle.set(int256(ETH), block.timestamp);
        }
        uint256 su;
        uint256 sb;
        uint256 se;
        for (uint256 i = 1; i <= n; i++) {
            su += _usdcIn(i);
            if (hub.getVault(i).assetId == btcId) sb += _assetIn(i);
            else se += _assetIn(i);
        }
        assertEq(su + hub.feesAccrued(), usdc.balanceOf(address(hub)), "USDC");
        assertEq(sb, cbbtc.balanceOf(address(hub)), "cbBTC");
        assertEq(se, weth.balanceOf(address(hub)), "WETH");
    }
}
