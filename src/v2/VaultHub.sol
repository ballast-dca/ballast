// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// SUPERSEDED by PlanHub.sol (Dec 3, 2026): Ballast no longer holds user funds. This custodial version is kept
// because it is the hub deployed on Base Sepolia on Dec 3, 2026 (0xb87d5B69ad36e0E2Bd60b92EeeEd835216473d36). Do not
// deploy it again.
//
// Ballast v2 callback contract: deploy on Base (8453).
// Every plan is a vault account in this hub with its own USDC and asset balances (no shares).
// Each listed asset has its own brain on Reactive. A brain's callback executes a batch: every due
// vault of that asset is sized by its own dial, bought in one pooled Uniswap v3 swap guarded by the
// Chainlink price, and credited pro rata. The same brain can trip a per-asset circuit breaker in
// seconds; only a human resets it. Funds only ever leave to a vault's payout address, which takes
// 48 hours to change. No admin function moves vault funds.
// Design: docs/V2_DESIGN.md.

import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";

interface IERC20V2 {
    function decimals() external view returns (uint8);
    function balanceOf(address account_) external view returns (uint256);
    function transfer(address to_, uint256 amount_) external returns (bool);
    function transferFrom(address from_, address to_, uint256 amount_) external returns (bool);
}

interface IUniswapV3PoolV2 {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function swap(address recipient_, bool zeroForOne_, int256 amountSpecified_, uint160 sqrtPriceLimitX96_,
        bytes calldata data_) external returns (int256 amount0_, int256 amount1_);
}

interface IAggregatorV2 {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

contract VaultHub is AbstractCallback {
    error NotAdmin(address caller_);
    error NotGuardian(address caller_);
    error NotBrain(uint32 assetId_, address rc_);
    error NotVaultOwner(uint256 vaultId_, address caller_);
    error NotSelf(address caller_);
    error NeedsCap();
    error NotPool(address caller_);
    error BadAsset(uint32 assetId_);
    error BadPlan();
    error BadAmount();
    error TooLittleOut(uint256 out_, uint256 minOut_);
    error StaleOracle(uint256 updatedAt_);
    error Insufficient(uint256 have_, uint256 want_);
    error Timelocked(uint256 readyAt_);
    error SequencerDown(uint256 since_);
    error BadListing();
    error BadCallback(int256 usdcDelta_, int256 assetDelta_);

    event AssetListed(uint32 indexed assetId_, address token_, address pool_, address oracle_, address brain_);
    event AssetBrainSet(uint32 indexed assetId_, address brain_);
    event BreakerTripped(uint32 indexed assetId_, uint8 reason_, int256 detail_);
    event BreakerReset(uint32 indexed assetId_);
    event VaultCreated(uint256 indexed vaultId_, address indexed owner_, uint32 indexed assetId_, uint256 amount_,
        uint64 interval_, uint8 mode_);
    event PlanUpdated(uint256 indexed vaultId_);
    event TopUpSet(uint256 indexed vaultId_, bool on_);
    event ToppedUp(uint256 indexed vaultId_, uint256 usdc_);
    event Deposited(uint256 indexed vaultId_, address indexed from_, uint256 usdc_);
    event Withdrawn(uint256 indexed vaultId_, address indexed to_, uint256 usdc_, uint256 asset_);
    event PayoutRequested(uint256 indexed vaultId_, address indexed payout_, uint256 readyAt_);
    event PayoutChanged(uint256 indexed vaultId_, address indexed payout_);
    event PayoutCancelled(uint256 indexed vaultId_);
    event Bought(uint256 indexed vaultId_, uint256 indexed round_, uint256 usdcIn_, uint256 assetOut_,
        uint256 multX100_, uint256 fee_);
    event Held(uint256 indexed vaultId_, uint256 indexed round_);    // Gated mode, downtrend: period skipped
    // Every round event carries the asset's Chainlink price, read through the feed's proxy, so the brain keeps
    // its market state from events it already receives instead of paying for every feed update.
    event BatchDone(uint32 indexed assetId_, uint256 indexed round_, uint256 nextCursor_, bool more_,
        uint256 price_, uint256 updatedAt_);
    event Skipped(uint32 indexed assetId_, uint256 indexed round_, uint256 cursor_, uint8 reason_,
        uint256 price_, uint256 updatedAt_);

    uint8 public constant ACCUMULATE = 1;   // always buy, sized by the dial
    uint8 public constant GATED = 2;        // buy only while the trend is up

    uint8 public constant DUPLICATE = 1;
    uint8 public constant PAUSED = 2;
    uint8 public constant BATCH_FAILED = 3;
    uint8 public constant BREAKER = 4;

    uint256 public constant MAX_FEE_BPS = 50;
    uint256 public constant MAX_ORACLE_AGE = 2 hours;
    uint256 public constant MIN_BUY = 1e5;            // 0.10 USDC: smaller buys are not worth a swap
    uint256 public constant CAP_WINDOW = 30 days;
    uint64 public constant MIN_INTERVAL = 2 hours;    // about one Cron10000 tick
    uint64 public constant MAX_INTERVAL = 365 days;   // keeps schedule math far from overflow
    uint16 public constant MAX_SLIPPAGE_BPS = 100;    // the most a batch may lose to the pool versus Chainlink
    uint16 public constant MAX_BATCH = 45;            // about 1.67M gas at ~37k a vault (live pools): under the 1.85M usable callback gas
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

    // Packed so a buy writes three slots: schedule, cap window, balances.
    struct Vault {
        address owner;             // slot 0
        uint32 assetId;
        uint8 mode;
        bool paused;
        uint16 perPct;             // multiplier (x100) added per 1% below the average
        uint16 maxMult;            // x100, ceiling
        uint16 overheat;           // percent above the average where buys shrink
        uint64 interval;           // slot 1
        uint64 nextDue;
        uint64 windowStart;
        bool topUp;                //         pull a shortfall from the owner's wallet at buy time (needs a cap)
        uint128 amount;            // slot 2, USDC (6 decimals) per period, before the dial
        uint128 monthlyCap;        //         USDC per 30 days, 0 = none
        uint128 spentInWindow;     // slot 3
        uint64 payoutReadyAt;      //         pending payout change: usable from this time
        uint128 usdc;              // slot 4
        uint128 asset;
        address payout;            // slot 5, where withdrawals go
        address pendingPayout;     // slot 6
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
        uint256 total;
    }

    address public immutable usdc;
    address public admin;
    address public guardian;
    bool public paused;
    uint16 public feeBps = 10;
    uint16 public batchSize = 40;             // measured on the live pools: ~35k gas per vault, 1.4M per batch
    uint256 public feesAccrued;

    uint32 public assetCount;
    mapping(uint32 => Asset) public assets;
    mapping(uint32 => uint256[]) internal _assetVaults;
    uint256 public vaultCount;
    mapping(uint256 => Vault) internal vaults;
    mapping(bytes32 => bool) public batchDone;
    address private _swapPool;                // set only while runBatch is swapping
    address public sequencerFeed;             // Chainlink L2 sequencer uptime feed; zero skips the check (testnets)
    uint256 private _swapOwed;                // USDC the current swap may take, set only while swapping
    bool private _swapUsdc0;                  // whether USDC is token0 in the current swap's pool
    // Taken from a new vault's first deposit into protocol fees. Each vault adds work to every round (a slot
    // walked, callbacks billed in ETH, reactions billed in REACT), so opening one is not free: spam is costly.
    uint256 public createFee = 1e6;

    // `payable` so the hub can be funded for callback payments at deployment.
    // Callbacks are authorized per asset (assets[id].brain), so the library's single sender is unused.
    constructor(IPayable callbackProxy_, address usdc_)
        payable
        AbstractCallback(callbackProxy_, address(0))
    {
        usdc = usdc_;
        admin = msg.sender;
        guardian = msg.sender;
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin(msg.sender);
        _;
    }

    modifier onlyVaultOwner(uint256 id_) {
        if (vaults[id_].owner != msg.sender) revert NotVaultOwner(id_, msg.sender);
        _;
    }

    /// The callback proxy must deliver it (onlyServiceProvider) and the network-injected `rc` must be this
    /// asset's brain: one brain per asset, each confined to its own asset.
    modifier onlyBrain(uint32 assetId_, address rc_) {
        if (rc_ == address(0) || rc_ != assets[assetId_].brain) revert NotBrain(assetId_, rc_);
        _;
    }

    // ---------------------------------------------------------------- users

    /// @param payout_ where withdrawals go; zero means the owner. Set freely here, timelocked afterwards.
    function createVault(uint32 assetId_, Plan calldata plan_, uint256 deposit_, address payout_)
        external
        returns (uint256 id)
    {
        if (!assets[assetId_].listed) revert BadAsset(assetId_);
        _checkPlan(plan_);
        uint256 fee = createFee;
        if (deposit_ < fee) revert BadAmount();
        id = ++vaultCount;
        Vault storage v = vaults[id];
        v.owner = msg.sender;
        v.assetId = assetId_;
        v.payout = payout_ == address(0) ? msg.sender : payout_;
        _setPlan(v, plan_);
        v.nextDue = uint64(block.timestamp);          // first buy at the next execution
        v.windowStart = uint64(block.timestamp);
        _assetVaults[assetId_].push(id);
        emit VaultCreated(id, msg.sender, assetId_, plan_.amount, plan_.interval, plan_.mode);
        if (deposit_ > 0) _deposit(id, deposit_);
        if (fee > 0) {
            v.usdc -= uint128(fee);
            feesAccrued += fee;
        }
    }

    /// @notice Anyone can add USDC to a vault (gift plans); it belongs to the vault's owner.
    function deposit(uint256 id_, uint256 amount_) external {
        if (vaults[id_].owner == address(0)) revert BadPlan();
        _deposit(id_, amount_);
    }

    /// @notice The owner takes out USDC and the bought asset at any time, even while execution is paused.
    /// Funds only go to the vault's payout address.
    function withdraw(uint256 id_, uint256 usdc_, uint256 asset_) external onlyVaultOwner(id_) {
        Vault storage v = vaults[id_];
        if (usdc_ > v.usdc) revert Insufficient(v.usdc, usdc_);
        if (asset_ > v.asset) revert Insufficient(v.asset, asset_);
        v.usdc -= uint128(usdc_);
        v.asset -= uint128(asset_);
        address to = v.payout;
        if (usdc_ > 0) _send(usdc, to, usdc_);
        if (asset_ > 0) _send(assets[v.assetId].token, to, asset_);
        emit Withdrawn(id_, to, usdc_, asset_);
    }

    /// @notice Start a payout change. It can be applied after PAYOUT_DELAY and cancelled any time before:
    /// a stolen key cannot redirect funds faster than the owner (or an alert) can react.
    function requestPayout(uint256 id_, address payout_) external onlyVaultOwner(id_) {
        if (payout_ == address(0)) revert BadPlan();
        Vault storage v = vaults[id_];
        v.pendingPayout = payout_;
        v.payoutReadyAt = uint64(block.timestamp) + PAYOUT_DELAY;
        emit PayoutRequested(id_, payout_, v.payoutReadyAt);
    }

    function applyPayout(uint256 id_) external onlyVaultOwner(id_) {
        Vault storage v = vaults[id_];
        if (v.pendingPayout == address(0) || block.timestamp < v.payoutReadyAt) revert Timelocked(v.payoutReadyAt);
        v.payout = v.pendingPayout;
        v.pendingPayout = address(0);
        v.payoutReadyAt = 0;
        emit PayoutChanged(id_, v.payout);
    }

    function cancelPayout(uint256 id_) external onlyVaultOwner(id_) {
        vaults[id_].pendingPayout = address(0);
        vaults[id_].payoutReadyAt = 0;
        emit PayoutCancelled(id_);
    }

    function updatePlan(uint256 id_, Plan calldata plan_) external onlyVaultOwner(id_) {
        _checkPlan(plan_);
        _setPlan(vaults[id_], plan_);
        emit PlanUpdated(id_);
    }

    /// @notice Automatic top-ups: when the vault is short at buy time, the hub pulls the shortfall from the
    /// owner's wallet, within the owner's USDC allowance to the hub and the vault's monthly cap (required).
    /// A pull that fails (allowance revoked, wallet empty) only skips this vault's buy.
    function setTopUp(uint256 id_, bool on_) external onlyVaultOwner(id_) {
        if (on_ && vaults[id_].monthlyCap == 0) revert NeedsCap();
        vaults[id_].topUp = on_;
        emit TopUpSet(id_, on_);
    }

    function setVaultPaused(uint256 id_, bool paused_) external onlyVaultOwner(id_) {
        vaults[id_].paused = paused_;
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
        } catch {
            // Nothing was charged and every vault is still due: the next tick retries.
            emit Skipped(assetId, round, cursor, BATCH_FAILED, price, at);
        }
    }

    /// @dev The feed's latest answer, or zeros if it reverts or is not positive. Never reverts: a broken feed must
    /// not stop the round events the brain relies on (the swap guard still rejects it).
    function _sample(address oracle_) internal view returns (uint256 price, uint256 at) {
        (bool ok, bytes memory ret) = oracle_.staticcall(abi.encodeCall(IAggregatorV2.latestRoundData, ()));
        if (!ok || ret.length < 160) return (0, 0);
        (, int256 answer,, uint256 updatedAt,) = abi.decode(ret, (uint80, int256, uint256, uint256, uint80));
        // forge-lint: disable-next-line(unsafe-typecast)
        if (answer > 0) return (uint256(answer), updatedAt);
        return (0, 0);
    }

    /// @notice The asset's brain stops its execution at once, for example when the pool price leaves the
    /// Chainlink price. Only the guardian or admin can reset it.
    function tripBreaker(address rc, uint32 assetId, uint8 reason, int256 detail)
        external
        onlyServiceProvider
        onlyBrain(assetId, rc)
    {
        assets[assetId].breaker = true;
        emit BreakerTripped(assetId, reason, detail);
    }

    // ---------------------------------------------------------------- batch

    /// @notice One batch, atomic: sizing, one swap, pro rata split. Self-call only, so a failed swap or a stale
    /// oracle reverts the whole batch and execute() records a skip instead.
    function runBatch(uint32 assetId_, uint256 round_, int256 distanceBps_, bool trendUp_, uint256 cursor_)
        external
        returns (uint256 next, bool more)
    {
        if (msg.sender != address(this)) revert NotSelf(msg.sender);
        Asset memory a = assets[assetId_];
        if (!a.listed) revert BadAsset(assetId_);
        uint256 len = _assetVaults[assetId_].length;
        next = cursor_ + batchSize;
        if (next > len) next = len;
        more = next < len;
        Batch memory b = _collect(assetId_, round_, distanceBps_, trendUp_, cursor_, next);
        if (b.total == 0) return (next, more);
        _distribute(b, round_, _swapUsdcForAsset(a, b.total));
    }

    function _collect(uint32 assetId_, uint256 round_, int256 distanceBps_, bool trendUp_, uint256 from_,
        uint256 to_) internal returns (Batch memory b)
    {
        uint256 size = to_ > from_ ? to_ - from_ : 0;
        b.ids = new uint256[](size);
        b.nets = new uint256[](size);
        b.mults = new uint256[](size);
        b.fees = new uint256[](size);
        uint256[] storage list = _assetVaults[assetId_];
        uint256 feeTotal;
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
            feeTotal += fee;
        }
        if (feeTotal > 0) feesAccrued += feeTotal;    // one write for the batch
    }

    /// Split the swap output pro rata; rounding dust goes to the last vault so balances sum exactly.
    function _distribute(Batch memory b_, uint256 round_, uint256 out_) internal {
        uint256 given;
        for (uint256 k = 0; k < b_.n; k++) {
            uint256 share = k + 1 == b_.n ? out_ - given : (out_ * b_.nets[k]) / b_.total;
            given += share;
            vaults[b_.ids[k]].asset += uint128(share);
            emit Bought(b_.ids[k], round_, b_.nets[k] + b_.fees[k], share, b_.mults[k], b_.fees[k]);
        }
    }

    /// @notice The multiplier (x100) a vault's dial gives for a distance from the 200-day average in basis points.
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

    function listAsset(address token_, address pool_, address oracle_, address brain_, uint8 decimals_,
        bool usdcIsToken0_, uint16 slippageBps_) external onlyAdmin returns (uint32 id)
    {
        require(slippageBps_ > 0 && slippageBps_ <= MAX_SLIPPAGE_BPS, "slippage");
        // The swap guard assumes an 8-decimal USD feed, the token's real decimals and the pool's token order.
        if (IAggregatorV2(oracle_).decimals() != 8 || IERC20V2(token_).decimals() != decimals_) revert BadListing();
        (address t0, address t1) = usdcIsToken0_ ? (usdc, token_) : (token_, usdc);
        if (IUniswapV3PoolV2(pool_).token0() != t0 || IUniswapV3PoolV2(pool_).token1() != t1) revert BadListing();
        id = ++assetCount;
        assets[id] = Asset(token_, decimals_, usdcIsToken0_, slippageBps_, true, false, pool_, oracle_, brain_);
        emit AssetListed(id, token_, pool_, oracle_, brain_);
    }

    /// @notice A brain can only trigger buys inside each vault's own limits and pause its asset;
    /// it never moves funds out. Replacing one is still logged.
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

    /// @notice Settle callback debt from the hub's ETH balance. Anyone may call it.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Move the hub's callback ETH (never vault funds, which are USDC and the assets), e.g. to a new hub.
    function withdrawEth(address payable to_, uint256 amount_) external onlyAdmin {
        _pay(to_, amount_);
    }

    function setSequencerFeed(address feed_) external onlyAdmin {
        sequencerFeed = feed_;
    }

    function setRoles(address admin_, address guardian_) external onlyAdmin {
        require(admin_ != address(0) && guardian_ != address(0), "role");   // never lock the hub out
        admin = admin_;
        guardian = guardian_;
    }

    /// @notice The guardian (or admin) stops all execution. Withdrawals keep working.
    function setPaused(bool paused_) external {
        if (msg.sender != guardian && msg.sender != admin) revert NotGuardian(msg.sender);
        paused = paused_;
    }

    function resetBreaker(uint32 assetId_) external {
        if (msg.sender != guardian && msg.sender != admin) revert NotGuardian(msg.sender);
        assets[assetId_].breaker = false;
        emit BreakerReset(assetId_);
    }

    function sweepFees(address to_) external onlyAdmin {
        uint256 f = feesAccrued;
        feesAccrued = 0;
        _send(usdc, to_, f);
    }

    function getVault(uint256 id_) external view returns (Vault memory) {
        return vaults[id_];
    }

    function assetVaults(uint32 assetId_) external view returns (uint256[] memory) {
        return _assetVaults[assetId_];
    }

    // ---------------------------------------------------------------- swap

    function _swapUsdcForAsset(Asset memory a_, uint256 amount_) internal returns (uint256 out) {
        _checkSequencer();
        (, int256 answer,, uint256 updatedAt,) = IAggregatorV2(a_.oracle).latestRoundData();
        if (answer <= 0 || block.timestamp - updatedAt > MAX_ORACLE_AGE) revert StaleOracle(updatedAt);
        // asset out at the oracle price: usdc(6) * 10^dec * 1e8 / (price(8) * 1e6)
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 expected = (amount_ * (10 ** a_.decimals) * 1e2) / uint256(answer);
        uint256 minOut = (expected * (10000 - a_.slippageBps)) / 10000;
        bool zeroForOne = a_.usdcIsToken0;    // USDC in
        uint256 before = IERC20V2(a_.token).balanceOf(address(this));
        _swapPool = a_.pool;
        _swapOwed = amount_;
        _swapUsdc0 = zeroForOne;
        IUniswapV3PoolV2(a_.pool).swap(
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
        out = IERC20V2(a_.token).balanceOf(address(this)) - before;
        if (out == 0 || out < minOut) revert TooLittleOut(out, minOut);
    }

    /// @dev On an L2, prices can look fresh while the sequencer is down or has just restarted. Chainlink's
    /// uptime feed answers 0 when the sequencer is up; startedAt is when that status began.
    function _checkSequencer() internal view {
        address f = sequencerFeed;
        if (f == address(0)) return;
        (, int256 status, uint256 startedAt,,) = IAggregatorV2(f).latestRoundData();
        if (status != 0 || block.timestamp - startedAt < SEQUENCER_GRACE) revert SequencerDown(startedAt);
    }

    /// @notice Uniswap v3 swap callback: pay the USDC owed, only to the pool this batch is swapping on.
    function uniswapV3SwapCallback(int256 amount0Delta_, int256 amount1Delta_, bytes calldata) external {
        if (msg.sender != _swapPool || msg.sender == address(0)) revert NotPool(msg.sender);
        (int256 usdcDelta, int256 assetDelta) =
            _swapUsdc0 ? (amount0Delta_, amount1Delta_) : (amount1Delta_, amount0Delta_);
        // Pay exactly the batch's USDC, and only for a swap that hands the asset out.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (usdcDelta <= 0 || uint256(usdcDelta) != _swapOwed || assetDelta >= 0) {
            revert BadCallback(usdcDelta, assetDelta);
        }
        // forge-lint: disable-next-line(unsafe-typecast)
        _send(usdc, msg.sender, uint256(usdcDelta));
    }

    // ---------------------------------------------------------------- internals

    function _size(uint256 id_, uint256 round_, int256 distanceBps_, bool trendUp_)
        internal
        returns (uint256 net, uint256 mult, uint256 fee)
    {
        Vault storage v = vaults[id_];
        // An empty vault without top-ups is skipped without writing anything; it stays due and buys once funded.
        if ((v.usdc < MIN_BUY && !v.topUp) || v.paused || block.timestamp < v.nextDue) return (0, 0, 0);
        // Schedule the next period first: a missed period is not bought twice.
        uint256 due = uint256(v.nextDue) + v.interval;
        if (due <= block.timestamp) due = block.timestamp + v.interval;
        v.nextDue = uint64(due);
        if (v.mode == GATED && !trendUp_) {
            emit Held(id_, round_);
            return (0, 0, 0);
        }
        mult = v.mode == GATED ? 100 : multiplierX100(v.perPct, v.maxMult, v.overheat, distanceBps_);
        uint256 want = (uint256(v.amount) * mult) / 100;
        if (v.monthlyCap > 0) {
            if (block.timestamp >= v.windowStart + CAP_WINDOW) {
                v.windowStart = uint64(block.timestamp);
                v.spentInWindow = 0;
            }
            uint256 room = v.monthlyCap > v.spentInWindow ? v.monthlyCap - v.spentInWindow : 0;
            if (want > room) want = room;
        }
        // The cap applies before the top-up, so a pull is never larger than what the plan may spend.
        if (want > v.usdc && v.topUp && v.monthlyCap > 0) _pull(id_, v, want - v.usdc);
        if (want > v.usdc) want = v.usdc;
        if (want < MIN_BUY) return (0, 0, 0);
        v.usdc -= uint128(want);
        if (v.monthlyCap > 0) v.spentInWindow += uint128(want);
        fee = (want * feeBps) / 10000;
        net = want - fee;
    }

    function _checkPlan(Plan calldata p_) internal pure {
        if (p_.amount == 0 || p_.interval < MIN_INTERVAL || p_.interval > MAX_INTERVAL) revert BadPlan();
        if (p_.mode != ACCUMULATE && p_.mode != GATED) revert BadPlan();
        if (p_.maxMult < 100 || p_.maxMult > 500 || p_.perPct > 50 || p_.overheat > 300) revert BadPlan();
    }

    function _setPlan(Vault storage v_, Plan calldata p_) internal {
        v_.amount = p_.amount;
        v_.interval = p_.interval;
        v_.monthlyCap = p_.monthlyCap;
        v_.mode = p_.mode;
        v_.perPct = p_.perPct;
        v_.maxMult = p_.maxMult;
        v_.overheat = p_.overheat;
    }

    function _deposit(uint256 id_, uint256 amount_) internal {
        if (amount_ == 0 || amount_ > type(uint128).max - vaults[id_].usdc) revert BadAmount();
        if (!IERC20V2(usdc).transferFrom(msg.sender, address(this), amount_)) revert TransferFailed();
        vaults[id_].usdc += uint128(amount_);
        emit Deposited(id_, msg.sender, amount_);
    }

    /// @dev Pull a vault's shortfall from its owner. Never reverts: a failed pull leaves the vault as it was.
    function _pull(uint256 id_, Vault storage v_, uint256 need_) internal {
        (bool ok, bytes memory ret) =
            usdc.call(abi.encodeCall(IERC20V2.transferFrom, (v_.owner, address(this), need_)));
        if (!ok || (ret.length != 0 && (ret.length < 32 || !abi.decode(ret, (bool))))) return;
        v_.usdc += uint128(need_);
        emit ToppedUp(id_, need_);
    }

    function _send(address token_, address to_, uint256 amount_) internal {
        if (!IERC20V2(token_).transfer(to_, amount_)) revert TransferFailed();
    }
}
