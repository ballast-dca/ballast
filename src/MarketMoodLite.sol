// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// MarketMoodLite: the public, on-chain read of BTC's long-term trend on Base, rebuilt to fit the callback BallastBrain
// actually sends. The brain requests its daily setMood callback with a 200,000 gas limit; Reactive's callback proxy
// keeps about 130,000 of it, so about 42,000 reaches the recipient. The original MarketMood wrote ten fresh storage
// slots (about 210,000 gas) and never landed. This version packs the state into two slots that are made non-zero at
// deployment, so every daily update is a cheap overwrite, well under the limit.
//
// Same entry point and the same public reads as MarketMood, so callers do not change:
//
//     MarketMoodLite.Mood memory m = MarketMoodLite(addr).latest();
//     if (m.distanceBps < -2000) { /* BTC more than 20% below its 200-day average */ }
//
// Prices are in Chainlink's 8-decimal units.

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

contract MarketMoodLite is AbstractCallback {
    struct Mood {
        uint256 day;            // UTC day (timestamp / 86400) of the close
        uint256 close;          // daily close
        uint256 ema20;
        uint256 ema50;
        uint256 ema200;         // the 200-day average
        uint256 atr;            // 14-day average true range
        int256 distanceBps;     // (close - ema200) / ema200, in basis points
        bool up;                // close > EMA200 and EMA20 > EMA50
        uint256 multiplierX100; // Ballast's fear dial for the coming week
        uint256 updatedAt;
    }

    event MoodUpdated(uint256 indexed day_, uint256 close_, int256 distanceBps_, bool up_, uint256 multiplierX100_);

    // Slot A: day, close, ema20, ema50, distance. Slot B: ema200, atr, multiplier, up, updatedAt.
    uint32 private _day;
    uint64 private _close;
    uint64 private _ema20;
    uint64 private _ema50;
    int32 private _distanceBps;
    uint64 private _ema200;
    uint64 private _atr;
    uint16 private _mult;
    bool private _up;
    uint40 private _updatedAt;

    // `payable` so the contract can be funded at deployment (callback fees on Base).
    constructor(IPayable callbackProxy_, address callbackSender_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {
        // Non-zero placeholders (day 1, nothing real yet) so the first real update overwrites instead of allocating.
        _day = 1;
        _mult = 100;
        _updatedAt = 1;
    }

    /// @notice Entry point for BallastBrain's daily callback (same signature as MarketMood.setMood).
    function setMood(
        address rc,
        uint256 day_,
        uint256 close_,
        uint256 ema20_,
        uint256 ema50_,
        uint256 ema200_,
        uint256 atr_,
        int256 distanceBps_,
        bool up_,
        uint256 multiplierX100_
    ) external onlyServiceProvider onlyCallbackSender(rc) {
        if (day_ < _day) return;           // ignore a late duplicate of an older day
        // Clamp instead of reverting: a reverted callback is still billed and would leave nothing recorded.
        _day = uint32(_min(day_, type(uint32).max));
        _close = uint64(_min(close_, type(uint64).max));
        _ema20 = uint64(_min(ema20_, type(uint64).max));
        _ema50 = uint64(_min(ema50_, type(uint64).max));
        _distanceBps = int32(_clampInt(distanceBps_));
        _ema200 = uint64(_min(ema200_, type(uint64).max));
        _atr = uint64(_min(atr_, type(uint64).max));
        _mult = uint16(_min(multiplierX100_, type(uint16).max));
        _up = up_;
        _updatedAt = uint40(block.timestamp);
        emit MoodUpdated(day_, close_, distanceBps_, up_, multiplierX100_);
    }

    /// @notice The latest daily state. Before the first real update `day` is 1 and every price is 0.
    function latest() external view returns (Mood memory) {
        return Mood(_day, _close, _ema20, _ema50, _ema200, _atr, _distanceBps, _up, _mult, _updatedAt);
    }

    /// @notice True when BTC closed more than `bps` basis points below its 200-day average.
    function inFear(uint256 bps) external view returns (bool) {
        // forge-lint: disable-next-line(unsafe-typecast)
        return _ema200 != 0 && int256(_distanceBps) < -int256(bps);
    }

    function _min(uint256 a_, uint256 b_) private pure returns (uint256) {
        return a_ < b_ ? a_ : b_;
    }

    function _clampInt(int256 v_) private pure returns (int256) {
        if (v_ > type(int32).max) return type(int32).max;
        if (v_ < type(int32).min) return type(int32).min;
        return v_;
    }
}
