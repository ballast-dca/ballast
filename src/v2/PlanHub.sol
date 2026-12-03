// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// Ballast v2 callback contract: deploy on Base (8453).
//
// Ballast never holds user funds. A plan is a set of rules, not an account: the owner's USDC stays in the
// owner's wallet. When a plan is due, the asset's brain on Reactive calls `execute`; in one atomic batch the hub
//   1. sizes each due plan with its own dial and monthly cap,
//   2. pulls exactly that buy from the owner's wallet (within the owner's allowance to this contract),
//   3. swaps the batch total in one Uniswap v3 swap guarded by the Chainlink price and the L2 sequencer feed,
//   4. sends each plan's share of the asset straight to its payout address and the fees straight to the treasury.
// If anything in the batch fails, every pull in it reverts too: nothing is taken, and the round moves on to the next
// batch. A payout address that cannot receive gets the plan's share sent to its owner instead, and the guardian can
// quarantine a plan that keeps failing its batch. Between transactions the hub's token balances are zero. The worst a bug or a bad brain can do is mis-size a buy inside a plan's own limits.
// Design: docs/V2_DESIGN.md.

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

interface IERC20P {
    function decimals() external view returns (uint8);
    function balanceOf(address account_) external view returns (uint256);
    function transfer(address to_, uint256 amount_) external returns (bool);
    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool);
}

interface IUniswapV3PoolP {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(address recipient_, bool zeroForOne_, int256 amountSpecified_, uint160 sqrtPriceLimitX96_,
        bytes calldata data_) external returns (int256 amount0_, int256 amount1_);
}

interface IAggregatorP {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

contract PlanHub is AbstractCallback {
    error NotAdmin(address caller_);
    error NotGuardian(address caller_);
    error NotBrain(uint32 assetId_, address rc_);
    error NotPlanOwner(uint256 planId_, address caller_);
    error NotSelf(address caller_);
    error NotPool(address caller_);
    error BadAsset(uint32 assetId_);
    error BadPlan();
    error TooLittleOut(uint256 out_, uint256 minOut_);
    error StaleOracle(uint256 updatedAt_);
    error Timelocked(uint256 readyAt_);
    error SequencerDown(uint256 since_);
    error BadListing();
    error BadCallback(int256 usdcDelta_, int256 assetDelta_);
    error BadPayout(address payout_);

    event AssetListed(uint32 indexed assetId_, address token_, address pool_, address oracle_, address brain_);
    event AssetBrainSet(uint32 indexed assetId_, address brain_);
    event BreakerTripped(uint32 indexed assetId_, uint8 reason_, int256 detail_);
    event BreakerReset(uint32 indexed assetId_);
    event PlanCreated(uint256 indexed planId_, address indexed owner_, uint32 indexed assetId_, uint256 amount_,
        uint64 interval_, uint8 mode_);
    event PlanUpdated(uint256 indexed planId_);
    event PlanQuarantined(uint256 indexed planId_, bool quarantined_);
    event PayoutRedirected(uint256 indexed planId_, address indexed payout_, address indexed owner_);
    event PayoutRequested(uint256 indexed planId_, address indexed payout_, uint256 readyAt_);
    event PayoutChanged(uint256 indexed planId_, address indexed payout_);
    event PayoutCancelled(uint256 indexed planId_);
    event Bought(uint256 indexed planId_, uint256 indexed round_, uint256 usdcIn_, uint256 assetOut_,
        uint256 multX100_, uint256 fee_);
    event Held(uint256 indexed planId_, uint256 indexed round_);       // Gated mode, downtrend: period skipped
    event Unfunded(uint256 indexed planId_, uint256 indexed round_);   // the pull failed: period skipped
    // Every round event carries the asset's Chainlink price, read through the feed's proxy, so the brain keeps
    // its market state from events it already receives instead of paying for every feed update.
    event BatchDone(uint32 indexed assetId_, uint256 indexed round_, uint256 nextCursor_, bool more_,
        uint256 price_, uint256 updatedAt_);
    event Skipped(uint32 indexed assetId_, uint256 indexed round_, uint256 cursor_, uint8 reason_,
        uint256 price_, uint256 updatedAt_);
    // The batch reverted (nothing was taken, its plans stay due); a BatchDone follows so the round moves on.
    event BatchFailed(uint32 indexed assetId_, uint256 indexed round_, uint256 cursor_, bytes4 error_);

    uint8 public constant ACCUMULATE = 1;   // always buy, sized by the dial
    uint8 public constant GATED = 2;        // buy only while the trend is up

    uint8 public constant DUPLICATE = 1;
    uint8 public constant PAUSED = 2;
    uint8 public constant BATCH_FAILED = 3;   // no longer emitted as a Skipped reason: see BatchFailed
    uint8 public constant BREAKER = 4;

    uint256 public constant MAX_FEE_BPS = 50;
    uint256 public constant MAX_ORACLE_AGE = 2 hours;
    uint256 public constant MIN_BUY = 1e5;            // 0.10 USDC: smaller buys are not worth a swap
    uint256 public constant CAP_WINDOW = 30 days;
    uint64 public constant MIN_INTERVAL = 2 hours;    // about one Cron10000 tick
    uint64 public constant MAX_INTERVAL = 365 days;   // keeps schedule math far from overflow
    uint16 public constant MAX_SLIPPAGE_BPS = 100;    // the most a batch may lose to the pool versus Chainlink
    uint16 public constant MAX_BATCH = 15;            // ~107k gas a plan on the live pools (pull + payout): ~1.6M, under ~1.87M usable
    uint256 public constant MAX_CREATE_FEE = 5e6;     // 5 USDC
    uint64 public constant PAYOUT_DELAY = 48 hours;
    uint256 public constant SEQUENCER_GRACE = 1 hours;  // Chainlink's advice: trust L2 prices an hour after a restart
    uint160 private constant MIN_SQRT_PLUS_ONE = 4295128740;
    uint160 private constant MAX_SQRT_MINUS_ONE = 1461446703485210103287273052203988822378723970341;

    struct Asset {
        address token;             // slot 0
        uint8 decimals;
        bool usdcIsToken0;
        uint16 slippageBps;
        bool listed;
        bool breaker;              // tripped: no execution until a human resets it
        address pool;              // slot 1
        address oracle;            // slot 2, Chainlink <asset>/USD, 8 decimals
        address brain;             // slot 3, the reactive contract allowed to call back for this asset
    }

    // Rules only: no balances. A buy writes the schedule and cap-window slots.
    struct PlanState {
        address owner;             // slot 0, whose wallet pays
        uint32 assetId;
        uint8 mode;
        bool paused;
        uint16 perPct;             // multiplier (x100) added per 1% below the average
        uint16 maxMult;            // x100, ceiling
        uint16 overheat;           // percent above the average where buys shrink
        uint64 interval;           // slot 1
        uint64 nextDue;
        uint64 windowStart;
        uint128 amount;            // slot 2, USDC (6 decimals) per period, before the dial
        uint128 monthlyCap;        //         USDC per 30 days: required, it bounds every pull
        uint128 spentInWindow;     // slot 3
        uint64 payoutReadyAt;      //         pending payout change: usable from this time
        bool quarantined;          //         set by the guardian: never bought until released
        address payout;            // slot 4, where bought assets go
        address pendingPayout;     // slot 5
    }

    struct Plan {
        uint128 amount;
        uint64 interval;
        uint128 monthlyCap;
        uint8 mode;
        uint16 perPct;
        uint16 maxMult;
        uint16 overheat;
    }

    struct Batch {
        uint256[] ids;
        uint256[] nets;
        uint256[] mults;
        uint256[] fees;
        uint256 n;
        uint256 total;            // USDC swapped
        uint256 feeTotal;         // USDC sent to the treasury
    }

    address public immutable usdc;
    address public admin;
    address public guardian;
    address public treasury;
    bool public paused;
    uint16 public feeBps = 10;
    uint16 public batchSize = 12;
    uint256 public createFee = 1e6;            // paid to the treasury on opening: each plan adds work to every round

    uint32 public assetCount;
    mapping(uint32 => Asset) public assets;
    mapping(uint32 => uint256[]) internal _assetPlans;
    uint256 public planCount;
    mapping(uint256 => PlanState) internal plans;
    mapping(bytes32 => bool) public batchDone;
    address public sequencerFeed;             // Chainlink L2 sequencer uptime feed; zero skips the check (testnets)
    address private _swapPool;                // set only while runBatch is swapping
    uint256 private _swapOwed;
    bool private _swapUsdc0;

    // `payable` so the hub can be funded for callback payments at deployment.
    // Callbacks are authorized per asset (assets[id].brain), so the library's single sender is unused.
    constructor(IPayable callbackProxy_, address usdc_)
        payable
        AbstractCallback(callbackProxy_, address(0))
    {
        usdc = usdc_;
        admin = msg.sender;
        guardian = msg.sender;
        treasury = msg.sender;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin(msg.sender);
        _;
    }

    modifier onlyPlanOwner(uint256 id_) {
        if (plans[id_].owner != msg.sender) revert NotPlanOwner(id_, msg.sender);
        _;
    }

    /// The callback proxy must deliver it (onlyServiceProvider) and the network-injected `rc` must be this
    /// asset's brain: one brain per asset, each confined to its own asset.
    modifier onlyBrain(uint32 assetId_, address rc_) {
        if (rc_ == address(0) || rc_ != assets[assetId_].brain) revert NotBrain(assetId_, rc_);
        _;
    }

    // ---------------------------------------------------------------- users

    /// @notice Open a plan. Approve this contract for USDC first: the opening fee is taken now, and each buy is
    /// pulled from your wallet when it is due, never more than the plan's monthly cap per 30 days.
    /// @param payout_ where bought assets go; zero means your own wallet. Set freely here, timelocked afterwards.
    function createPlan(uint32 assetId_, Plan calldata plan_, address payout_) external returns (uint256 id) {
        if (!assets[assetId_].listed) revert BadAsset(assetId_);
        _checkPlan(plan_);
        uint256 fee = createFee;
        if (fee > 0 && !IERC20P(usdc).transferFrom(msg.sender, treasury, fee)) revert TransferFailed();
        id = ++planCount;
        if (payout_ == address(this)) revert BadPayout(payout_);
        PlanState storage p = plans[id];
        p.owner = msg.sender;
        p.assetId = assetId_;
        p.payout = payout_ == address(0) ? msg.sender : payout_;
        _setPlan(p, plan_);
        p.nextDue = uint64(block.timestamp);          // first buy at the next execution
        p.windowStart = uint64(block.timestamp);
        _assetPlans[assetId_].push(id);
        emit PlanCreated(id, msg.sender, assetId_, plan_.amount, plan_.interval, plan_.mode);
    }

    /// @notice Start a payout change. It can be applied after PAYOUT_DELAY and cancelled any time before.
    function requestPayout(uint256 id_, address payout_) external onlyPlanOwner(id_) {
        if (payout_ == address(0) || payout_ == address(this)) revert BadPayout(payout_);
        PlanState storage p = plans[id_];
        p.pendingPayout = payout_;
        p.payoutReadyAt = uint64(block.timestamp) + PAYOUT_DELAY;
        emit PayoutRequested(id_, payout_, p.payoutReadyAt);
    }

    function applyPayout(uint256 id_) external onlyPlanOwner(id_) {
        PlanState storage p = plans[id_];
        if (p.pendingPayout == address(0) || block.timestamp < p.payoutReadyAt) revert Timelocked(p.payoutReadyAt);
        p.payout = p.pendingPayout;
        p.pendingPayout = address(0);
        p.payoutReadyAt = 0;
        emit PayoutChanged(id_, p.payout);
    }

    function cancelPayout(uint256 id_) external onlyPlanOwner(id_) {
        plans[id_].pendingPayout = address(0);
        plans[id_].payoutReadyAt = 0;
        emit PayoutCancelled(id_);
    }

    function updatePlan(uint256 id_, Plan calldata plan_) external onlyPlanOwner(id_) {
        _checkPlan(plan_);
        _setPlan(plans[id_], plan_);
        emit PlanUpdated(id_);
    }

    /// @notice Pause or resume a plan. To stop for good, pause it or revoke the USDC allowance: nothing is held here.
    function setPlanPaused(uint256 id_, bool paused_) external onlyPlanOwner(id_) {
        plans[id_].paused = paused_;
        emit PlanUpdated(id_);
    }

    // ---------------------------------------------------------------- brain callbacks

    /// @notice Execute a batch for an asset. The network replaces `rc` with the calling brain's address.
    function execute(address rc, uint32 assetId, uint256 round, int256 distanceBps, bool trendUp, uint256 cursor)
        external
        onlyServiceProvider
        onlyBrain(assetId, rc)
    {
        // Keyed by brain too, so a replacement brain that restarts its rounds is never mistaken for a duplicate.
        bytes32 key = keccak256(abi.encode(rc, assetId, round, cursor));
        (uint256 price, uint256 at) = _sample(assets[assetId].oracle);
        if (batchDone[key]) { emit Skipped(assetId, round, cursor, DUPLICATE, price, at); return; }
        if (paused) { emit Skipped(assetId, round, cursor, PAUSED, price, at); return; }
        if (assets[assetId].breaker) { emit Skipped(assetId, round, cursor, BREAKER, price, at); return; }
        try this.runBatch(assetId, round, distanceBps, trendUp, cursor) returns (uint256 next, bool more) {
            batchDone[key] = true;
            emit BatchDone(assetId, round, next, more, price, at);
        } catch (bytes memory err) {
            // Every pull in the batch reverted with it: nothing was taken, every plan in it is still due. Report
            // the failure and move the round on, so one failing batch cannot stall the batches after it.
            emit BatchFailed(assetId, round, cursor, err.length >= 4 ? bytes4(err) : bytes4(0));
            uint256 len = _assetPlans[assetId].length;
            uint256 next = cursor + batchSize;
            if (next > len) next = len;
            emit BatchDone(assetId, round, next, next < len, price, at);
        }
    }

    /// @dev The feed's latest answer, or zeros if it fails. Never reverts: the brain relies on the round events.
    function _sample(address oracle_) internal view returns (uint256 price, uint256 at) {
        (bool ok, bytes memory ret) = oracle_.staticcall(abi.encodeCall(IAggregatorP.latestRoundData, ()));
        if (!ok || ret.length < 160) return (0, 0);
        (, int256 answer,, uint256 updatedAt,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        // forge-lint: disable-next-line(unsafe-typecast)
        if (answer > 0) return (uint256(answer), updatedAt);
        return (0, 0);
    }

    /// @notice The asset's brain stops its execution at once. Only the guardian or admin can reset it.
    function tripBreaker(address rc, uint32 assetId, uint8 reason, int256 detail)
        external
        onlyServiceProvider
        onlyBrain(assetId, rc)
    {
        assets[assetId].breaker = true;
        emit BreakerTripped(assetId, reason, detail);
    }

    // ---------------------------------------------------------------- batch

    /// @notice One batch, atomic: size, pull, one swap, pay out. Self-call only, so any failure reverts every
    /// pull with it and execute() records a skip instead.
    function runBatch(uint32 assetId_, uint256 round_, int256 distanceBps_, bool trendUp_, uint256 cursor_)
        external
        returns (uint256 next, bool more)
    {
        if (msg.sender != address(this)) revert NotSelf(msg.sender);
        Asset memory a = assets[assetId_];
        if (!a.listed) revert BadAsset(assetId_);
        uint256 len = _assetPlans[assetId_].length;
        next = cursor_ + batchSize;
        if (next > len) next = len;
        more = next < len;
        Batch memory b = _collect(assetId_, round_, distanceBps_, trendUp_, cursor_, next);
        if (b.total == 0) return (next, more);
        _distribute(a, b, round_, _swapUsdcForAsset(a, b.total));
        if (b.feeTotal > 0) _send(usdc, treasury, b.feeTotal);
    }

    function _collect(uint32 assetId_, uint256 round_, int256 distanceBps_, bool trendUp_, uint256 from_,
        uint256 to_) internal returns (Batch memory b)
    {
        uint256 size = to_ > from_ ? to_ - from_ : 0;
        b.ids = new uint256[](size);
        b.nets = new uint256[](size);
        b.mults = new uint256[](size);
        b.fees = new uint256[](size);
        uint256[] storage list = _assetPlans[assetId_];
        for (uint256 i = from_; i < to_; i++) {
            uint256 id = list[i];
            (uint256 net, uint256 mult, uint256 fee) = _size(id, round_, distanceBps_, trendUp_);
            if (net == 0) continue;
            b.ids[b.n] = id;
            b.nets[b.n] = net;
            b.mults[b.n] = mult;
            b.fees[b.n] = fee;
            b.n++;
            b.total += net;
            b.feeTotal += fee;
        }
    }

    /// Pay each plan its pro-rata share straight to its payout address; rounding dust goes to the last one, so
    /// the whole output leaves the hub.
    function _distribute(Asset memory a_, Batch memory b_, uint256 round_, uint256 out_) internal {
        uint256 given;
        for (uint256 k = 0; k < b_.n; k++) {
            uint256 share = k + 1 == b_.n ? out_ - given : (out_ * b_.nets[k]) / b_.total;
            given += share;
            _deliver(a_.token, b_.ids[k], share);
            emit Bought(b_.ids[k], round_, b_.nets[k] + b_.fees[k], share, b_.mults[k], b_.fees[k]);
        }
    }

    /// @notice The multiplier (x100) a plan's dial gives for a distance from the 200-day average in basis points.
    function multiplierX100(uint256 perPct_, uint256 maxMult_, uint256 overheat_, int256 distanceBps_)
        public
        pure
        returns (uint256)
    {
        if (distanceBps_ < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 below = uint256(-distanceBps_);
            uint256 m = 100 + (below * perPct_) / 100;
            return m > maxMult_ ? maxMult_ : m;
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 above = uint256(distanceBps_);
        uint256 threshold = overheat_ * 100;
        if (above <= threshold) return 100;
        uint256 drop = (above - threshold) / 100;
        return drop >= 50 ? 50 : 100 - drop;
    }

    // ---------------------------------------------------------------- admin

    /// @notice List an asset. Only plain ERC-20 tokens (no transfer hooks): a payout cannot call back into the hub.
    function listAsset(address token_, address pool_, address oracle_, address brain_, uint8 decimals_,
        bool usdcIsToken0_, uint16 slippageBps_) external onlyAdmin returns (uint32 id)
    {
        require(slippageBps_ > 0 && slippageBps_ <= MAX_SLIPPAGE_BPS, "slippage");
        if (IAggregatorP(oracle_).decimals() != 8 || IERC20P(token_).decimals() != decimals_) revert BadListing();
        (address t0, address t1) = usdcIsToken0_ ? (usdc, token_) : (token_, usdc);
        if (IUniswapV3PoolP(pool_).token0() != t0 || IUniswapV3PoolP(pool_).token1() != t1) revert BadListing();
        id = ++assetCount;
        assets[id] = Asset(token_, decimals_, usdcIsToken0_, slippageBps_, true, false, pool_, oracle_, brain_);
        emit AssetListed(id, token_, pool_, oracle_, brain_);
    }

    function setAssetBrain(uint32 assetId_, address brain_) external onlyAdmin {
        assets[assetId_].brain = brain_;
        emit AssetBrainSet(assetId_, brain_);
    }

    function setAssetSlippage(uint32 assetId_, uint16 slippageBps_) external onlyAdmin {
        require(slippageBps_ > 0 && slippageBps_ <= MAX_SLIPPAGE_BPS, "slippage");
        assets[assetId_].slippageBps = slippageBps_;
    }

    function setFeeBps(uint16 bps_) external onlyAdmin {
        require(bps_ <= MAX_FEE_BPS, "fee");
        feeBps = bps_;
    }

    function setBatchSize(uint16 size_) external onlyAdmin {
        require(size_ > 0 && size_ <= MAX_BATCH, "batch");
        batchSize = size_;
    }

    function setCreateFee(uint256 fee_) external onlyAdmin {
        require(fee_ <= MAX_CREATE_FEE, "fee");
        createFee = fee_;
    }

    function setTreasury(address treasury_) external onlyAdmin {
        require(treasury_ != address(0), "treasury");
        treasury = treasury_;
    }

    function setSequencerFeed(address feed_) external onlyAdmin {
        sequencerFeed = feed_;
    }

    function setRoles(address admin_, address guardian_) external onlyAdmin {
        require(admin_ != address(0) && guardian_ != address(0), "role");   // never lock the hub out
        admin = admin_;
        guardian = guardian_;
    }

    /// @notice The guardian (or admin) stops all execution.
    function setPaused(bool paused_) external {
        if (msg.sender != guardian && msg.sender != admin) revert NotGuardian(msg.sender);
        paused = paused_;
    }

    /// @notice The guardian (or admin) holds back one plan, e.g. one whose buys keep failing its batch. A
    /// quarantined plan is never pulled from or bought for; the owner keeps every cent and can still pause it.
    function setPlanQuarantined(uint256 id_, bool quarantined_) external {
        if (msg.sender != guardian && msg.sender != admin) revert NotGuardian(msg.sender);
        if (plans[id_].owner == address(0)) revert BadPlan();
        plans[id_].quarantined = quarantined_;
        emit PlanQuarantined(id_, quarantined_);
    }

    function resetBreaker(uint32 assetId_) external {
        if (msg.sender != guardian && msg.sender != admin) revert NotGuardian(msg.sender);
        assets[assetId_].breaker = false;
        emit BreakerReset(assetId_);
    }

    /// @notice Settle callback debt from the hub's ETH balance. Anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Move the hub's callback ETH, e.g. to a new hub.
    function withdrawEth(address payable to_, uint256 amount_) external onlyAdmin {
        _pay(to_, amount_);
    }

    /// @notice Recover tokens sent here by mistake. Safe because the hub holds no user funds between transactions.
    function sweep(address token_, address to_) external onlyAdmin {
        _send(token_, to_, IERC20P(token_).balanceOf(address(this)));
    }

    function getPlan(uint256 id_) external view returns (PlanState memory) {
        return plans[id_];
    }

    function assetPlans(uint32 assetId_) external view returns (uint256[] memory) {
        return _assetPlans[assetId_];
    }

    // ---------------------------------------------------------------- swap

    function _swapUsdcForAsset(Asset memory a_, uint256 amount_) internal returns (uint256 out) {
        _checkSequencer();
        (, int256 answer,, uint256 updatedAt,) = IAggregatorP(a_.oracle).latestRoundData();
        if (answer <= 0 || block.timestamp - updatedAt > MAX_ORACLE_AGE) revert StaleOracle(updatedAt);
        // asset out at the oracle price: usdc(6) * 10^dec * 1e8 / (price(8) * 1e6)
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 expected = (amount_ * (10 ** a_.decimals) * 1e2) / uint256(answer);
        uint256 minOut = (expected * (10000 - a_.slippageBps)) / 10000;
        bool zeroForOne = a_.usdcIsToken0;    // USDC in
        uint256 before = IERC20P(a_.token).balanceOf(address(this));
        _swapPool = a_.pool;
        _swapOwed = amount_;
        _swapUsdc0 = zeroForOne;
        IUniswapV3PoolP(a_.pool).swap(
            address(this),
            zeroForOne,
            // forge-lint: disable-next-line(unsafe-typecast)
            int256(amount_),
            zeroForOne ? MIN_SQRT_PLUS_ONE : MAX_SQRT_MINUS_ONE,
            ""
        );
        _swapPool = address(0);
        _swapOwed = 0;
        // Count what actually arrived, not what the pool reports.
        out = IERC20P(a_.token).balanceOf(address(this)) - before;
        if (out == 0 || out < minOut) revert TooLittleOut(out, minOut);
    }

    /// @dev On an L2, prices can look fresh while the sequencer is down or has just restarted. Chainlink's
    /// uptime feed answers 0 when the sequencer is up; startedAt is when that status began.
    function _checkSequencer() internal view {
        address f = sequencerFeed;
        if (f == address(0)) return;
        (, int256 status, uint256 startedAt,,) = IAggregatorP(f).latestRoundData();
        if (status != 0 || block.timestamp - startedAt < SEQUENCER_GRACE) revert SequencerDown(startedAt);
    }

    /// @notice Uniswap v3 swap callback: pay exactly the batch's USDC, only to the pool this batch is swapping on.
    function uniswapV3SwapCallback(int256 amount0Delta_, int256 amount1Delta_, bytes calldata) external {
        if (msg.sender != _swapPool || msg.sender == address(0)) revert NotPool(msg.sender);
        (int256 usdcDelta, int256 assetDelta) =
            _swapUsdc0 ? (amount0Delta_, amount1Delta_) : (amount1Delta_, amount0Delta_);
        // forge-lint: disable-next-line(unsafe-typecast)
        if (usdcDelta <= 0 || uint256(usdcDelta) != _swapOwed || assetDelta >= 0) {
            revert BadCallback(usdcDelta, assetDelta);
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        _send(usdc, msg.sender, uint256(usdcDelta));
    }

    // ---------------------------------------------------------------- internals

    /// @dev Size one plan and pull its buy from the owner's wallet. A plan that is not due, paused, held by the
    /// Gated trend rule, out of cap room or unfunded returns zero.
    function _size(uint256 id_, uint256 round_, int256 distanceBps_, bool trendUp_)
        internal
        returns (uint256 net, uint256 mult, uint256 fee)
    {
        PlanState storage p = plans[id_];
        if (p.paused || p.quarantined || block.timestamp < p.nextDue) return (0, 0, 0);
        // Schedule the next period first: a missed or unfunded period is not bought twice.
        uint256 due = uint256(p.nextDue) + p.interval;
        if (due <= block.timestamp) due = block.timestamp + p.interval;
        p.nextDue = uint64(due);
        if (p.mode == GATED && !trendUp_) {
            emit Held(id_, round_);
            return (0, 0, 0);
        }
        mult = p.mode == GATED ? 100 : multiplierX100(p.perPct, p.maxMult, p.overheat, distanceBps_);
        uint256 want = (uint256(p.amount) * mult) / 100;
        if (block.timestamp >= p.windowStart + CAP_WINDOW) {
            p.windowStart = uint64(block.timestamp);
            p.spentInWindow = 0;
        }
        uint256 room = p.monthlyCap > p.spentInWindow ? p.monthlyCap - p.spentInWindow : 0;
        if (want > room) want = room;
        if (want < MIN_BUY) return (0, 0, 0);
        if (!_pull(p.owner, want)) {
            emit Unfunded(id_, round_);
            return (0, 0, 0);
        }
        p.spentInWindow += uint128(want);
        fee = (want * feeBps) / 10000;
        net = want - fee;
    }

    function _checkPlan(Plan calldata p_) internal pure {
        if (p_.amount == 0 || p_.interval < MIN_INTERVAL || p_.interval > MAX_INTERVAL) revert BadPlan();
        if (p_.monthlyCap < MIN_BUY) revert BadPlan();      // the cap is what bounds every pull
        if (p_.mode != ACCUMULATE && p_.mode != GATED) revert BadPlan();
        if (p_.maxMult < 100 || p_.maxMult > 500 || p_.perPct > 50 || p_.overheat > 300) revert BadPlan();
    }

    function _setPlan(PlanState storage p_, Plan calldata plan_) internal {
        p_.amount = plan_.amount;
        p_.interval = plan_.interval;
        p_.monthlyCap = plan_.monthlyCap;
        p_.mode = plan_.mode;
        p_.perPct = plan_.perPct;
        p_.maxMult = plan_.maxMult;
        p_.overheat = plan_.overheat;
    }

    /// @dev Pull a buy from its owner. Never reverts: an empty wallet or a revoked allowance only skips that plan.
    function _pull(address owner_, uint256 amount_) internal returns (bool) {
        (bool ok, bytes memory ret) =
            usdc.call(abi.encodeCall(IERC20P.transferFrom, (owner_, address(this), amount_)));
        return ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))));
    }

    /// @dev Pay a plan's share to its payout address. If that address cannot receive (e.g. frozen by the token's
    /// issuer), the share goes to the plan's owner instead, so one payout cannot fail the whole batch.
    function _deliver(address token_, uint256 id_, uint256 amount_) internal {
        if (amount_ == 0) return;
        PlanState storage p = plans[id_];
        address payout = p.payout;
        (bool ok, bytes memory ret) = token_.call(abi.encodeCall(IERC20P.transfer, (payout, amount_)));
        if (ok && (ret.length == 0 || (ret.length >= 32 && abi.decode(ret, (bool))))) return;
        address owner = p.owner;
        if (payout == owner) revert TransferFailed();
        _send(token_, owner, amount_);
        emit PayoutRedirected(id_, payout, owner);
    }

    function _send(address token_, address to_, uint256 amount_) internal {
        if (amount_ > 0 && !IERC20P(token_).transfer(to_, amount_)) revert TransferFailed();
    }
}
