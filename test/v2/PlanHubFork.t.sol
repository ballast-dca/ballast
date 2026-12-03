// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PlanHub } from "../../src/v2/PlanHub.sol";

interface IERC20F {
    function balanceOf(address) external view returns (uint256);
    function approve(address, uint256) external returns (bool);
}

/// PlanHub against a fork of Base mainnet: the real Uniswap v3 pools, Chainlink feeds and USDC. Owners pay from their
/// own wallets and receive the asset there; the hub ends every batch empty.
contract PlanHubForkTest is Test {
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant BTC_POOL = 0xfBB6Eed8e7aa03B138556eeDaF5D271A5E1e43ef;   // cbBTC/USDC 0.05%, USDC token0
    address constant ETH_POOL = 0xd0b53D9277642d899DF5C87A3966A349A798F224;   // WETH/USDC 0.05%, WETH token0
    address constant BTC_USD = 0x64c911996D3c6aC71f9b455B1E8E7266BcbD848F;
    address constant ETH_USD = 0x71041dddad3595F9CEd3DcCFBe3D1F4b0a16Bb70;
    address constant SEQUENCER = 0xBCF85224fc0756B9Fa45aA7892530B47e10b6433;   // Chainlink L2 uptime, Base
    address constant PROXY = address(0x9A0);
    address constant RC = address(0x5C4E);

    PlanHub hub;
    uint32 btcId;
    uint32 ethId;

    function setUp() public {
        vm.createSelectFork(vm.envOr("BASE_RPC", string("https://base-rpc.publicnode.com")));
        hub = new PlanHub(IPayable(payable(PROXY)), USDC);
        hub.setCreateFee(0);                          // existing balance math; the fee has its own test
        btcId = hub.listAsset(CBBTC, BTC_POOL, BTC_USD, RC, 8, true, 100);
        ethId = hub.listAsset(WETH, ETH_POOL, ETH_USD, RC, 18, false, 100);
        hub.setSequencerFeed(SEQUENCER);                    // live Base uptime feed: every fork test checks it
    }

    function _open(uint32 asset_, uint128 amount_, uint256 dep_) internal returns (uint256 id) {
        address u = makeAddr(string(abi.encode(asset_, hub.planCount())));
        deal(USDC, u, dep_);
        vm.startPrank(u);
        IERC20F(USDC).approve(address(hub), dep_);
        id = hub.createPlan(asset_, PlanHub.Plan(amount_, 7 days, 1_000e6, 1, 5, 300, 30), address(0));
        vm.stopPrank();
    }

    function _owner(uint256 id_) internal view returns (address) {
        return hub.getPlan(id_).owner;
    }

    function _exec(uint32 asset_, uint256 round_, int256 dist_) internal returns (uint256 gasUsed) {
        vm.prank(PROXY);
        uint256 g = gasleft();
        hub.execute{ gas: 3_000_000 }(RC, asset_, round_, dist_, true, 0);
        gasUsed = g - gasleft();
    }

    function test_BtcBatchOnTheLivePool() public {
        uint256 a = _open(btcId, 10e6, 100e6);
        uint256 b = _open(btcId, 25e6, 100e6);
        _exec(btcId, 1, -1906);
        uint256 btc = IERC20F(CBBTC).balanceOf(_owner(a)) + IERC20F(CBBTC).balanceOf(_owner(b));
        assertGt(btc, 0, "no cbBTC bought");
        assertEq(IERC20F(CBBTC).balanceOf(address(hub)), 0, "delivered to the owners' wallets");
        assertEq(IERC20F(USDC).balanceOf(address(hub)), 0, "the hub holds no USDC");
        emit log_named_decimal_uint("cbBTC for 1.95x of $35 (after the 0.1% fee)", btc, 8);
        emit log_named_decimal_uint("effective USD per BTC", ((68.25e6 - 68_250) * 1e8) / btc, 6);
    }

    function test_EthBatchOnTheLivePool() public {
        uint256 a = _open(ethId, 50e6, 100e6);
        _exec(ethId, 1, 0);
        uint256 weth = IERC20F(WETH).balanceOf(_owner(a));
        assertGt(weth, 0, "no WETH bought");
        assertEq(IERC20F(WETH).balanceOf(address(hub)), 0);
        emit log_named_decimal_uint("WETH for $50 (after the 0.1% fee)", weth, 18);
        emit log_named_decimal_uint("effective USD per ETH", ((50e6 - 50_000) * 1e18) / weth, 6);
    }

    function test_FullBatchGas() public {
        hub.setBatchSize(hub.MAX_BATCH());                // the largest batch the hub allows must fit
        uint256 n = hub.batchSize();
        for (uint256 i = 0; i < n; i++) _open(btcId, 10e6, 50e6);
        uint256 used = _exec(btcId, 1, -1906);
        emit log_named_uint("plans in the batch", n);
        emit log_named_uint("gas for the batch and one pooled swap", used);
        emit log_named_uint("gas per plan (pull, sizing, share of the swap, payout)", used / n);
        assertLt(used, 1_870_000, "a default batch must fit a 2M callback after the proxy's ~130k");
        assertEq(IERC20F(USDC).balanceOf(address(hub)), 0, "the hub holds no USDC");
        assertEq(IERC20F(CBBTC).balanceOf(address(hub)), 0, "the hub holds no cbBTC");
    }
}
