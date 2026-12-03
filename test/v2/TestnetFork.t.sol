// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";
import { TestToken, OraclePool, IFeed } from "../../script/v2/TestnetMocks.sol";

/// The testnet setup on a fork of Base Sepolia: test tokens, the oracle pool and the live Chainlink BTC/USD feed.
contract TestnetForkTest is Test {
    address constant FEED = 0x0FB99723Aee6f420beAD13e6bBB79b7E6F034298;     // Chainlink BTC/USD, Base Sepolia
    address constant PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;    // Reactive callback proxy, Base Sepolia
    address constant BRAIN = address(0xB7C);

    TestToken usdc;
    TestToken tbtc;
    OraclePool pool;
    PlanHub hub;
    uint32 btcId;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_SEPOLIA_RPC", string("https://base-sepolia-rpc.publicnode.com")));
        usdc = new TestToken("Ballast Test USDC", "tUSDC", 6);
        tbtc = new TestToken("Ballast Test BTC", "tBTC", 8);
        pool = new OraclePool(usdc, tbtc, true, IFeed(FEED));
        hub = new PlanHub(IPayable(payable(PROXY)), address(usdc));
        hub.setCreateFee(0);                          // existing balance math; the fee has its own test
        btcId = hub.listAsset(address(tbtc), address(pool), FEED, BRAIN, 8, true, 100);
    }

    function test_BuysAtTheLiveFeedPrice() public {
        address u = makeAddr("user");
        usdc.mint(u, 100e6);
        vm.startPrank(u);
        usdc.approve(address(hub), 100e6);
        hub.createPlan(btcId, PlanHub.Plan(10e6, 7 days, 100e6, 1, 5, 300, 30), address(0));
        vm.stopPrank();

        vm.prank(PROXY);
        hub.execute(BRAIN, btcId, 1, -1000, false, 0);       // 10% under the average: 1.5x
        assertEq(usdc.balanceOf(u), 85e6, "1.5x of 10 USDC pulled from the wallet");
        (, int256 answer,,,) = IFeed(FEED).latestRoundData();
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 expected = (14.985e6 * 1e10) / uint256(answer) * 9995 / 10000;
        assertApproxEqAbs(tbtc.balanceOf(u), expected, 2, "filled at the feed price less fees, into the wallet");
        assertEq(usdc.balanceOf(address(hub)) + tbtc.balanceOf(address(hub)), 0, "the hub holds nothing");
        emit log_named_decimal_uint("feed BTC/USD", uint256(answer), 8);
        emit log_named_decimal_uint("tBTC bought", tbtc.balanceOf(u), 8);
    }
}
