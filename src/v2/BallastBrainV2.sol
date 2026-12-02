// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// BallastBrainV2: one reactive contract per asset, serving every vault of that asset in VaultHub on Base.
//
// It reads four streams and only ever sends two kinds of callback, both to the hub and both confined to
// its own asset by the hub's onlyBrain check:
//
//   1. Market state from price samples: every VaultHub round event carries the asset's Chainlink price, read
//      through the feed's proxy on Base. From those samples the brain keeps daily closes, EMA20/50/200, the
//      distance from the 200-day average and the trend. One market state, computed once for everyone.
//      A sample that jumps further than `jumpBps` from the last one trips the asset's breaker.
//      Optional: subscribe to the feed's aggregator directly (`setFeed`) for breakers within seconds. It costs a
//      reaction per feed update (hundreds a day on volatile days) and must be repointed when Chainlink swaps the
//      aggregator behind the proxy, so it is off by default.
//   2. Cron10000 -> a round: execute(round, cursor 0) with the round's distance and trend snapshotted.
//   3. VaultHub BatchDone(asset) -> while `more`, the next batch at `nextCursor`. No keeper, no queue.
//      VaultHub Skipped(asset) -> the round ends; every vault is still due and the next tick retries.
//   4. VaultHub VaultCreated(asset) -> a fast round from the new vault's position, so its first buy
//      follows the event in seconds instead of waiting for the next tick.
//
// The brain never holds or sizes anyone's money. Each vault's dial, cap and cadence are applied on Base;
// the brain only says "now", "how far from the average" and "trend up or down".

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";

contract BallastBrainV2 is AbstractReactive {
    error NotOwner(address caller_);
    error AlreadyWired();
    error AlreadySeeded();
    error OutOfRange();

    event RoundStarted(uint256 indexed round_, bool fast_, uint256 cursor_, int256 distanceBps_, bool up_);
    event RoundEnded(uint256 indexed round_, bool completed_);
    event DailyClose(uint256 indexed day_, uint256 close_, uint256 ema20_, uint256 ema50_, uint256 ema200_, bool up_);
    event BreakerRequested(uint8 reason_, int256 detail_);

    uint8 public constant ORACLE_JUMP = 1;    // breaker reason: one feed update moved more than jumpBps

    uint256 private constant ANSWER_UPDATED = 0x0559884fd3a460db3073b7fc896cc77986f16e378210ded43186175bf646fc5f;
    uint256 private constant CRON10000 = 0xd214e1d84db704ed42d37f538ea9bf71e44ba28bc1cc088b2f5deca654677a56;
    address private constant CRON_EMITTER = 0x0000000000000000000000000000000000fffFfF;
    uint256 private constant DAY = 86400;
    uint256 private constant MAX_FILL = 14;    // keeps a catch-up well under the 900k reaction gas cap
    uint8 private constant DUPLICATE = 1;     // VaultHub skip reason that does not end a round

    address private immutable _owner;
    uint256 private immutable _chainId;       // Base
    uint256 private immutable _vaultCreated;
    uint256 private immutable _batchDone;
    uint256 private immutable _skipped;
    uint256 private immutable _breakerReset;

    address public hub;
    uint32 public assetId;
    address public feed;                      // optional: Chainlink aggregator on Base (not the proxy), or zero

    // Settings (owner).
    uint64 public execGasLimit = 2_000_000;   // a 40-vault batch measured 1.40M gas on the live Base pools
    uint64 public tripGasLimit = 300_000;     // the Base proxy keeps ~130k of every limit; tripBreaker uses ~15k
    uint256 public roundGap;                  // minimum seconds between scheduled rounds; 0 = every tick
    uint256 public stallAfter = 6 hours;      // a round with no answer from the hub for this long is abandoned
    uint256 public fastGap = 60;              // minimum seconds between fast rounds for new vaults
    uint256 public jumpBps = 1500;            // one feed update moving 15% trips the breaker

    // Market state, in feed units (8 decimals).
    bool public seeded;
    uint256 public day;
    uint256 public lastPrice;
    uint256 public lastSampleAt;              // updatedAt of the newest sample, so old or repeated ones are ignored
    uint256 public prevClose;
    uint256 public ema20;
    uint256 public ema50;
    uint256 public ema200;
    bool public up;

    // Execution state.
    uint256 public round;                     // last round number used, scheduled or fast
    uint256 public mainRound;                 // the scheduled round being walked
    uint256 public mainCursor;
    bool public inProgress;
    uint256 public lastRoundAt;               // start of the last scheduled round
    uint256 public lastProgressAt;            // last time the scheduled round moved
    int256 public roundDistance;
    bool public roundUp;
    uint256 public lastFastAt;
    uint256 public knownVaults;               // vaults of this asset seen, so a new one's index is known
    bool public breakerRequested;             // set on a trip, cleared when the hub reports the reset

    // `payable` so the contract can be funded at deployment.
    /// @param feed_ Chainlink aggregator to subscribe to directly, or zero to rely on the hub's samples alone.
    constructor(uint256 chainId_, address feed_) payable {
        _owner = msg.sender;
        _chainId = chainId_;
        feed = feed_;
        _vaultCreated = uint256(keccak256("VaultCreated(uint256,address,uint32,uint256,uint64,uint8)"));
        _batchDone = uint256(keccak256("BatchDone(uint32,uint256,uint256,bool,uint256,uint256)"));
        _skipped = uint256(keccak256("Skipped(uint32,uint256,uint256,uint8,uint256,uint256)"));
        _breakerReset = uint256(keccak256("BreakerReset(uint32)"));
        _subscribeCore();
    }

    modifier onlyOwner() {
        if (msg.sender != _owner) revert NotOwner(msg.sender);
        _;
    }

    // ---------------------------------------------------------------- owner

    /// @notice Point the brain at its hub and asset, once. `knownVaults_` is the asset's vault count at
    /// wiring time (0 for a new asset). If it is off, a fast round only starts at the wrong position; the
    /// next scheduled round still serves everyone.
    function wire(address hub_, uint32 assetId_, uint256 knownVaults_) external onlyOwner {
        if (hub != address(0)) revert AlreadyWired();
        hub = hub_;
        assetId = assetId_;
        knownVaults = knownVaults_;
        uint256 a = uint256(assetId_);
        // VaultCreated carries the asset in topic3; BatchDone, Skipped and BreakerReset in topic1.
        SYSTEM.subscribe(_chainId, hub_, _vaultCreated, REACTIVE_IGNORE, REACTIVE_IGNORE, a);
        SYSTEM.subscribe(_chainId, hub_, _batchDone, a, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(_chainId, hub_, _skipped, a, REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(_chainId, hub_, _breakerReset, a, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    /// @notice Seed the market state from completed daily candles (off-chain), in feed units. Once only: after
    /// that the state follows the chain alone, so the owner key cannot steer the dial later.
    function seed(uint256 day_, uint256 prevClose_, uint256 ema20_, uint256 ema50_, uint256 ema200_)
        external
        onlyOwner
    {
        if (seeded) revert AlreadySeeded();
        day = day_;
        prevClose = prevClose_;
        lastPrice = prevClose_;
        ema20 = ema20_;
        ema50 = ema50_;
        ema200 = ema200_;
        up = _trendUp(prevClose_);
        seeded = true;
    }

    function setGasLimits(uint64 exec_, uint64 trip_) external onlyOwner {
        // The Base proxy keeps about 130k of each limit before the hub sees any; v1's 200k mood callback left
        // ~42k for a ~210k call and never landed. These floors keep both calls well clear of that.
        if (exec_ < 1_000_000 || trip_ < 250_000) revert OutOfRange();
        execGasLimit = exec_;
        tripGasLimit = trip_;
    }

    function setTiming(uint256 roundGap_, uint256 stallAfter_, uint256 fastGap_) external onlyOwner {
        roundGap = roundGap_;
        stallAfter = stallAfter_;
        fastGap = fastGap_;
    }

    /// @notice Breaker threshold, 5% to 50%. It cannot be switched off.
    function setJumpBps(uint256 jumpBps_) external onlyOwner {
        if (jumpBps_ < 500 || jumpBps_ > 5000) revert OutOfRange();
        jumpBps = jumpBps_;
    }

    /// @notice Subscribe to a Chainlink aggregator directly (zero to stop). Repoint it when Chainlink swaps the
    /// aggregator behind the proxy; until then the old one simply goes quiet and the hub's samples carry on.
    function setFeed(address feed_) external onlyOwner {
        if (feed != address(0)) _unsubscribeFeed(feed);
        feed = feed_;
        if (feed_ != address(0)) _subscribeFeed(feed_);
    }

    /// @notice Stop paying for cron and feed reactions. Hub events only arrive after hub activity.
    function pause() external onlyOwner {
        _unsubscribeCore();
    }

    /// @notice Resume. Settles debt from the balance first: a contract in debt receives nothing.
    function resume() external payable onlyOwner {
        _coverDebt();
        _subscribeCore();
    }

    // ---------------------------------------------------------------- views

    /// @notice Signed distance of the last daily close from the 200-day average, in basis points.
    function distanceBps() public view returns (int256) {
        if (ema200 == 0) return 0;
        // forge-lint: disable-next-line(unsafe-typecast)
        return ((int256(prevClose) - int256(ema200)) * 10000) / int256(ema200);
    }

    // ---------------------------------------------------------------- reactions

    /// @inheritdoc IReactive
    function react(LogRecord calldata log_) external onlySystem {
        // Return early instead of reverting: a reverted reaction is still charged.
        if (!seeded || hub == address(0)) return;
        if (log_.contractAddress == CRON_EMITTER && log_.topic0 == CRON10000) {
            _onCron();
        } else if (log_.chainId != _chainId) {
            return;
        } else if (feed != address(0) && log_.contractAddress == feed) {
            _onPrice(log_);
        } else if (log_.contractAddress == hub) {
            _onHub(log_);
        }
    }

    function _onCron() internal {
        if (inProgress) {
            if (block.timestamp < lastProgressAt + stallAfter) return;
            emit RoundEnded(mainRound, false);       // the hub never answered (callback lost or unpaid)
            inProgress = false;
        }
        if (lastRoundAt != 0 && block.timestamp < lastRoundAt + roundGap) return;
        round++;
        mainRound = round;
        mainCursor = 0;
        inProgress = true;
        lastRoundAt = block.timestamp;
        lastProgressAt = block.timestamp;
        roundDistance = distanceBps();
        roundUp = up;
        emit RoundStarted(round, false, 0, roundDistance, roundUp);
        _execute(round, roundDistance, roundUp, 0);
    }

    function _onPrice(LogRecord calldata log_) internal {
        // topic1 holds the int256 answer bit for bit; negatives are rejected below.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 answer = int256(log_.topic1);
        if (answer <= 0) return;
        // forge-lint: disable-next-line(unsafe-typecast)
        _sample(uint256(answer), abi.decode(log_.data, (uint256)));
    }

    /// @dev One price observation, from the hub or the feed. The first sample of a new UTC day closes the
    /// previous day at the last price seen.
    function _sample(uint256 price_, uint256 at_) internal {
        if (price_ == 0 || at_ <= lastSampleAt) return;
        lastSampleAt = at_;

        if (!breakerRequested && lastPrice != 0 && jumpBps != 0) {
            uint256 move = price_ > lastPrice ? price_ - lastPrice : lastPrice - price_;
            if (move * 10000 > lastPrice * jumpBps) {
                // forge-lint: disable-next-line(unsafe-typecast)
                int256 detail = ((int256(price_) - int256(lastPrice)) * 10000) / int256(lastPrice);
                _trip(ORACLE_JUMP, detail);
            }
        }

        uint256 bucket = at_ / DAY;
        if (bucket > day) {
            // One close per elapsed day, so a gap in samples does not bend the averages away from a daily
            // series. Days with no sample close at the last price seen; at most MAX_FILL are filled at once.
            uint256 missed = bucket - day;
            if (missed > MAX_FILL) missed = MAX_FILL;
            for (uint256 i = 0; i < missed; i++) {
                _closeDay(lastPrice);
                day++;
            }
            day = bucket;
        }
        lastPrice = price_;
    }

    function _onHub(LogRecord calldata log_) internal {
        uint256 t = log_.topic0;
        // The subscriptions already filter by asset; checking again costs nothing and survives a wiring mistake.
        uint256 asset = t == _vaultCreated ? log_.topic3 : log_.topic1;
        if (asset != uint256(assetId)) return;
        if (t == _batchDone) {
            (uint256 next, bool more, uint256 price, uint256 at) =
                abi.decode(log_.data, (uint256, bool, uint256, uint256));
            _sample(price, at);
            if (!inProgress || log_.topic2 != mainRound) return;     // a fast round, or an old one
            if (more && next > mainCursor) {
                mainCursor = next;
                lastProgressAt = block.timestamp;
                _execute(mainRound, roundDistance, roundUp, next);
            } else {
                inProgress = false;
                emit RoundEnded(mainRound, true);
            }
        } else if (t == _skipped) {
            (, uint8 reason, uint256 price, uint256 at) = abi.decode(log_.data, (uint256, uint8, uint256, uint256));
            _sample(price, at);
            if (!inProgress || log_.topic2 != mainRound) return;
            if (reason == DUPLICATE) return;
            // Paused, breaker or a failed swap: nothing was charged, every vault stays due.
            inProgress = false;
            emit RoundEnded(mainRound, false);
        } else if (t == _vaultCreated) {
            uint256 index = knownVaults;
            knownVaults = index + 1;
            if (lastFastAt != 0 && block.timestamp < lastFastAt + fastGap) return;   // the next tick serves it
            lastFastAt = block.timestamp;
            round++;
            int256 d = distanceBps();
            emit RoundStarted(round, true, index, d, up);
            _execute(round, d, up, index);
        } else if (t == _breakerReset) {
            breakerRequested = false;
        }
    }

    // ---------------------------------------------------------------- market

    function _closeDay(uint256 close_) internal {
        ema20 = _ema(ema20, close_, 20);
        ema50 = _ema(ema50, close_, 50);
        ema200 = _ema(ema200, close_, 200);
        prevClose = close_;
        up = _trendUp(close_);
        emit DailyClose(day, close_, ema20, ema50, ema200, up);
    }

    function _trendUp(uint256 close_) internal view returns (bool) {
        return close_ > ema200 && ema20 > ema50;
    }

    function _ema(uint256 prev_, uint256 close_, uint256 n_) internal pure returns (uint256) {
        if (close_ >= prev_) return prev_ + ((close_ - prev_) * 2) / (n_ + 1);
        return prev_ - ((prev_ - close_) * 2) / (n_ + 1);
    }

    // ---------------------------------------------------------------- callbacks

    function _execute(uint256 round_, int256 distance_, bool up_, uint256 cursor_) internal {
        _callback(execGasLimit, abi.encodeWithSignature(
            "execute(address,uint32,uint256,int256,bool,uint256)",
            address(0) /* replaced with this contract's address */,
            assetId,
            round_,
            distance_,
            up_,
            cursor_
        ));
    }

    function _trip(uint8 reason_, int256 detail_) internal {
        breakerRequested = true;
        emit BreakerRequested(reason_, detail_);
        _callback(tripGasLimit, abi.encodeWithSignature(
            "tripBreaker(address,uint32,uint8,int256)",
            address(0) /* replaced with this contract's address */,
            assetId,
            reason_,
            detail_
        ));
    }

    function _callback(uint64 gasLimit_, bytes memory payload_) internal {
        SYSTEM.requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0({
            chainId: _chainId,
            recipient: hub,
            gasLimit: gasLimit_,
            payload: payload_
        }));
    }

    // subscribe() and unsubscribe() share the same six arguments: an unsubscribe that differs does nothing.
    function _subscribeCore() internal {
        if (feed != address(0)) _subscribeFeed(feed);
        SYSTEM.subscribe(block.chainid, CRON_EMITTER, CRON10000, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _unsubscribeCore() internal {
        if (feed != address(0)) _unsubscribeFeed(feed);
        SYSTEM.unsubscribe(block.chainid, CRON_EMITTER, CRON10000, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _subscribeFeed(address feed_) internal {
        SYSTEM.subscribe(_chainId, feed_, ANSWER_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _unsubscribeFeed(address feed_) internal {
        SYSTEM.unsubscribe(_chainId, feed_, ANSWER_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
    }
}
