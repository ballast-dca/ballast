// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// MoodRelay: delivers v1's daily market mood to Base with enough gas to land.
//
// BallastBrain (v1, Reactive mainnet) requests its daily setMood callback with a 200,000 gas limit, fixed in
// its code. Reactive's callback proxy on Base needs about 220,000 to forward a callback, so that request is
// rejected before it reaches any recipient. Rather than redeploy the live brain during judging, this contract
// listens to the brain's public DailyClose event on Reactive itself and sends the same setMood callback with a
// 400,000 gas limit to a MarketMoodLite on Base that accepts only this relay.
//
// Every value comes from the event: distance and multiplier use the brain's own formulas on the close and the
// 200-day average, so the mood on Base is exactly what the brain would have published.

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

contract MoodRelay is AbstractReactive {
    error NotOwner(address caller_);
    error AlreadySet();

    event Relayed(uint256 indexed day_, uint256 close_, int256 distanceBps_, uint256 multiplierX100_);

    uint256 public constant DAILY_CLOSE =
        0x103ecba849e1f6c7180b14d31873e7958693a43bb470a5460b7a1c239c2e5ad9;   // DailyClose(uint256,...,bool)
    uint64 public constant GAS_LIMIT = 400000;

    address public immutable owner;
    address public immutable brain;          // BallastBrain on this network
    uint256 public immutable destChainId;    // Base
    address public mood;                     // MarketMoodLite on Base, set once
    uint256 public lastDay;

    constructor(address brain_, uint256 destChainId_) payable {
        owner = msg.sender;
        brain = brain_;
        destChainId = destChainId_;
        SYSTEM.subscribe(block.chainid, brain, DAILY_CLOSE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice The MarketMoodLite on Base. Set once: it is deployed after this contract, with this address as
    /// its only callback sender.
    function setMood(address mood_) external {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        if (mood != address(0)) revert AlreadySet();
        mood = mood_;
    }

    /// @notice Stop relaying for good (unsubscribes).
    function stop() external {
        if (msg.sender != owner) revert NotOwner(msg.sender);
        SYSTEM.unsubscribe(block.chainid, brain, DAILY_CLOSE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        // Return early instead of reverting: a reverted reaction is still charged.
        if (mood == address(0) || log_.contractAddress != brain || log_.topic0 != DAILY_CLOSE) return;
        uint256 day_ = log_.topic1;
        if (day_ <= lastDay) return;          // a duplicate delivery of the same close
        lastDay = day_;
        (uint256 close_, uint256 ema20_, uint256 ema50_, uint256 ema200_, uint256 atr_, bool up_) =
            abi.decode(log_.data, (uint256, uint256, uint256, uint256, uint256, bool));
        int256 dist = distanceBps(close_, ema200_);
        uint256 mult = multiplierX100(close_, ema200_);
        emit Relayed(day_, close_, dist, mult);
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: destChainId,
            recipient: mood,
            gasLimit: GAS_LIMIT,
            payload: abi.encodeWithSignature(
                "setMood(address,uint256,uint256,uint256,uint256,uint256,uint256,int256,bool,uint256)",
                address(0) /* replaced with this contract's address */,
                day_,
                close_,
                ema20_,
                ema50_,
                ema200_,
                atr_,
                dist,
                up_,
                mult
            )
        }));
    }

    /// @notice BallastBrain.multiplierX100, on a given close.
    function multiplierX100(uint256 close_, uint256 ema200_) public pure returns (uint256) {
        if (ema200_ == 0) return 100;
        if (close_ < ema200_) {
            uint256 extra = ((ema200_ - close_) * 500) / ema200_;
            return 100 + (extra > 200 ? 200 : extra);
        }
        uint256 pct = (close_ * 100) / ema200_;
        if (pct <= 130) return 100;
        uint256 skim = pct - 130;
        return skim >= 50 ? 50 : 100 - skim;
    }

    /// @notice BallastBrain.distanceBps, on a given close.
    function distanceBps(uint256 close_, uint256 ema200_) public pure returns (int256) {
        if (ema200_ == 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return ((int256(close_) - int256(ema200_)) * 10000) / int256(ema200_);
    }
}
