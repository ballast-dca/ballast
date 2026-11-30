// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// Testnet stand-ins for the end-to-end run on Base Sepolia, where Uniswap's test pools have almost no
// liquidity. VaultHub is unchanged: it sees a Uniswap v3 style pool and a real Chainlink feed.
// Never deploy these on mainnet.

interface IFeed {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

interface ISwapCallback {
    function uniswapV3SwapCallback(int256, int256, bytes calldata) external;
}

/// Mintable test token. Anyone can mint: it is play money for the testnet run.
contract TestToken {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    function mint(address to_, uint256 amount_) external {
        totalSupply += amount_;
        balanceOf[to_] += amount_;
        emit Transfer(address(0), to_, amount_);
    }

    function approve(address spender_, uint256 amount_) external returns (bool) {
        allowance[msg.sender][spender_] = amount_;
        emit Approval(msg.sender, spender_, amount_);
        return true;
    }

    function transfer(address to_, uint256 amount_) external returns (bool) {
        _move(msg.sender, to_, amount_);
        return true;
    }

    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool) {
        uint256 a = allowance[from_][msg.sender];
        require(a >= amount_, "allowance");
        if (a != type(uint256).max) allowance[from_][msg.sender] = a - amount_;
        _move(from_, to_, amount_);
        return true;
    }

    function _move(address from_, address to_, uint256 amount_) internal {
        require(balanceOf[from_] >= amount_, "balance");
        balanceOf[from_] -= amount_;
        balanceOf[to_] += amount_;
        emit Transfer(from_, to_, amount_);
    }
}

/// Sells the asset for USDC at the live Chainlink price less a 0.05% fee, like a deep 0.05% pool would.
/// Exact-input USDC -> asset only, which is all VaultHub asks of a pool. The asset is minted on fill.
contract OraclePool {
    TestToken public immutable token0;
    TestToken public immutable token1;
    bool public immutable usdcIsToken0;
    IFeed public immutable feed;          // 8 decimals, USD per whole asset
    uint256 public constant FEE_BPS = 5;

    constructor(TestToken token0_, TestToken token1_, bool usdcIsToken0_, IFeed feed_) {
        token0 = token0_;
        token1 = token1_;
        usdcIsToken0 = usdcIsToken0_;
        feed = feed_;
    }

    function swap(address recipient_, bool zeroForOne_, int256 amountSpecified_, uint160, bytes calldata data_)
        external
        returns (int256 d0, int256 d1)
    {
        require(zeroForOne_ == usdcIsToken0 && amountSpecified_ > 0, "USDC in, exact input only");
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 usdcIn = uint256(amountSpecified_);
        TestToken usdc = usdcIsToken0 ? token0 : token1;
        TestToken asset = usdcIsToken0 ? token1 : token0;
        (, int256 answer,,,) = feed.latestRoundData();
        require(answer > 0, "feed");
        // usdc (6 dp) -> asset (decimals dp) at answer (8 dp): out = in * 10^dec * 1e2 / answer
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 out = (usdcIn * (10 ** asset.decimals()) * 1e2) / uint256(answer);
        out = (out * (10000 - FEE_BPS)) / 10000;
        asset.mint(recipient_, out);
        uint256 before = usdc.balanceOf(address(this));
        // forge-lint: disable-next-line(unsafe-typecast)
        (d0, d1) = usdcIsToken0 ? (int256(usdcIn), -int256(out)) : (-int256(out), int256(usdcIn));
        ISwapCallback(msg.sender).uniswapV3SwapCallback(d0, d1, data_);
        require(usdc.balanceOf(address(this)) >= before + usdcIn, "not paid");
    }
}
