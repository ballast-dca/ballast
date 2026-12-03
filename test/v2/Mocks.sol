// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// Shared test doubles: a mintable ERC-20, a settable Chainlink feed and a Uniswap v3 style pool.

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
