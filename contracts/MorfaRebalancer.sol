// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { ReentrancyGuardTransient } from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { EnumerableSet } from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import { Time } from "@openzeppelin/contracts/utils/types/Time.sol";

import { Authorization, IMorpho, Market, MarketParams, Signature } from "./interfaces/IMorpho.sol";

/// @title MorfaRebalancer
/// @notice Non-custodial, non-upgradable Morpho Blue USDC rebalancer for direct wallet positions.
/// @dev Enforces strict boundaries on top of Morpho.setAuthorization:
///      - Only withdraws USDC from approved Morpho Blue markets and immediately supplies USDC
///        back to an active approved Morpho Blue market on behalf of the SAME owner.
///      - Holds zero user funds between transactions (only accrued protocol fees until claimed).
///      - Never borrows, withdraws collateral, performs arbitrary external calls, or delegatecalls.
///      - Enforces immutable on-chain target market guardrails (pre-supply TVL >= 100,000 USDC,
///        pre-supply utilization <= 95%) and per-user caps (maxFeeBps, cooldown, resetting 30-day
///        fee cap, configVersion, nonce, deadline).
///      - Built on audited OpenZeppelin v5 primitives:
///        * AccessControlDefaultAdminRules (single admin with 48h 2-step transfer + KEEPER_ROLE + SENTINEL_ROLE)
///        * Pausable, ReentrancyGuardTransient (EIP-1153), SafeERC20, Math.mulDiv, SafeCast, Time, EnumerableSet
///      - DEFAULT_ADMIN_ROLE can add/re-enable markets and update feeBps/feeRecipient only
///        after an immutable 48-hour timelock; DEFAULT_ADMIN_ROLE or SENTINEL_ROLE can immediately
///        disable market deposits (WithdrawOnly) or pause. Only DEFAULT_ADMIN_ROLE can unpause.
contract MorfaRebalancer is AccessControlDefaultAdminRules, Pausable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.Bytes32Set;

    // -------------------------------------------------------------------------
    // Roles, Constants & Immutables
    // -------------------------------------------------------------------------

    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant SENTINEL_ROLE = keccak256("SENTINEL_ROLE");

    uint256 public constant TIMELOCK_DELAY = 48 hours;
    uint256 public constant MAX_FEE_BPS = 100; // 1.00% hard ceiling
    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant MIN_MARKET_SUPPLY = 100_000e6; // 100,000 USDC
    uint256 public constant MAX_TARGET_UTILIZATION_WAD = 0.95e18; // 95.00%
    uint256 public constant WAD = 1e18;
    uint256 public constant FEE_PERIOD_DURATION = 30 days;
    uint256 public constant MAX_ROUNDING_LOSS = 2; // 2 wei USDC

    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1;

    IMorpho public immutable MORPHO;
    IERC20 public immutable USDC;

    // -------------------------------------------------------------------------
    // Types
    // -------------------------------------------------------------------------

    enum MarketStatus {
        Disallowed,
        WithdrawOnly,
        Active
    }

    /// @dev Packed into 2 storage slots per user.
    struct UserConfig {
        // Slot 0 (248 bits)
        bool enabled;
        uint32 configVersion;
        uint16 maxFeeBps;
        uint32 cooldown;
        uint48 lastRebalanceAt;
        uint48 periodStart;
        uint64 nonce;
        // Slot 1 (256 bits)
        uint128 periodFeeCap;
        uint128 periodFeeSpent;
    }

    struct RebalanceParams {
        address user;
        bytes32 fromMarketId;
        bytes32 toMarketId;
        uint256 assets;
        uint256 shares;
        uint256 minSharesOut;
        uint32 expectedVersion;
        uint64 expectedNonce;
        uint64 deadline;
    }

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------

    address public feeRecipient;
    uint16 public feeBps;

    mapping(bytes32 marketId => MarketStatus) public marketStatus;
    mapping(bytes32 marketId => uint64 readyAt) public queuedMarketReadyAt;
    EnumerableSet.Bytes32Set private _activeMarkets;

    bool public hasPendingFeeBps;
    uint16 public pendingFeeBps;
    uint64 public pendingFeeBpsReadyAt;

    address public pendingFeeRecipient;
    uint64 public pendingFeeRecipientReadyAt;

    mapping(address user => UserConfig) private _userConfigs;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event MarketQueued(bytes32 indexed marketId, uint64 readyAt);
    event MarketQueueCancelled(bytes32 indexed marketId);
    event MarketActivated(bytes32 indexed marketId);
    event MarketDepositsDisabled(bytes32 indexed marketId);

    event FeeBpsQueued(uint16 newFeeBps, uint64 readyAt);
    event FeeBpsQueueCancelled();
    event FeeBpsUpdated(uint16 previousFeeBps, uint16 newFeeBps);

    event FeeRecipientQueued(address indexed newFeeRecipient, uint64 readyAt);
    event FeeRecipientQueueCancelled();
    event FeeRecipientUpdated(address indexed previousFeeRecipient, address indexed newFeeRecipient);
    event FeesClaimed(address indexed recipient, uint256 amount);

    event UserConfigUpdated(
        address indexed user,
        bool enabled,
        uint32 configVersion,
        uint16 maxFeeBps,
        uint32 cooldown,
        uint128 periodFeeCap
    );

    event Rebalanced(
        address indexed user,
        bytes32 indexed fromMarketId,
        bytes32 indexed toMarketId,
        uint256 withdrawnAssets,
        uint256 burnedShares,
        uint256 suppliedAssets,
        uint256 mintedShares,
        uint256 feeAssets,
        uint64 nonce
    );

    event BatchItemFailed(
        uint256 indexed index,
        address indexed user,
        bytes32 indexed fromMarketId,
        bytes32 toMarketId,
        bytes reason
    );

    // -------------------------------------------------------------------------
    // Errors
    // -------------------------------------------------------------------------

    error OnlySelf();
    error ZeroAddress();
    error InvalidFeeRecipient();
    error UnauthorizedFeeClaim();
    error NothingToClaim();
    error FeeBpsTooHigh();
    error FeeBpsNotLower();
    error DuplicateMarket();
    error MarketAlreadyActive();
    error MarketNotActive();
    error MarketNotUsdc();
    error MarketNotInitialized();
    error AlreadyQueued();
    error NothingQueued();
    error TimelockNotElapsed();
    error InvalidPeriodFeeCap();
    error InvalidAuthorization();
    error DeadlineExpired();
    error InvalidAmountSpec();
    error SameMarket();
    error SourceMarketDisallowed();
    error TargetMarketNotActive();
    error UserNotEnabled();
    error StaleConfigVersion();
    error InvalidNonce();
    error MorphoNotAuthorized();
    error FeeBpsExceedsUserMax();
    error CooldownActive();
    error ZeroWithdrawn();
    error UnexpectedReceivedAmount();
    error PeriodFeeCapExceeded();
    error ZeroNetAssets();
    error UnexpectedSuppliedAmount();
    error InsufficientSharesOut();
    error ExcessiveRoundingLoss();
    error TargetSupplyTooLow();
    error TargetUtilizationTooHigh();
    error ResidualBalance();

    // -------------------------------------------------------------------------
    // Modifiers
    // -------------------------------------------------------------------------

    modifier onlyAdminOrSentinel() {
        address sender = _msgSender();
        if (!hasRole(SENTINEL_ROLE, sender) && !hasRole(DEFAULT_ADMIN_ROLE, sender)) {
            revert AccessControlUnauthorizedAccount(sender, SENTINEL_ROLE);
        }
        _;
    }

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    constructor(
        address morpho_,
        address usdc_,
        address admin_,
        address keeper_,
        address sentinel_,
        address feeRecipient_,
        uint16 initialFeeBps_,
        bytes32[] memory initialMarkets_
    ) AccessControlDefaultAdminRules(uint48(TIMELOCK_DELAY), admin_) {
        if (
            morpho_ == address(0) ||
            usdc_ == address(0) ||
            keeper_ == address(0) ||
            sentinel_ == address(0) ||
            feeRecipient_ == address(0)
        ) {
            revert ZeroAddress();
        }
        if (feeRecipient_ == address(this)) revert InvalidFeeRecipient();
        if (initialFeeBps_ > MAX_FEE_BPS) revert FeeBpsTooHigh();

        MORPHO = IMorpho(morpho_);
        USDC = IERC20(usdc_);
        feeRecipient = feeRecipient_;
        feeBps = initialFeeBps_;

        _grantRole(KEEPER_ROLE, keeper_);
        _grantRole(SENTINEL_ROLE, sentinel_);

        emit FeeRecipientUpdated(address(0), feeRecipient_);
        emit FeeBpsUpdated(0, initialFeeBps_);

        uint256 len = initialMarkets_.length;
        for (uint256 i = 0; i < len; ++i) {
            bytes32 marketId = initialMarkets_[i];
            if (marketStatus[marketId] != MarketStatus.Disallowed) revert DuplicateMarket();
            _validateUsdcMarket(marketId);
            marketStatus[marketId] = MarketStatus.Active;
            if (!_activeMarkets.add(marketId)) revert DuplicateMarket();
            emit MarketActivated(marketId);
        }

        USDC.forceApprove(morpho_, type(uint256).max);
    }

    // -------------------------------------------------------------------------
    // Instant Emergency & Operational Controls
    // -------------------------------------------------------------------------

    /// @notice Immediately pauses all keeper rebalances. Callable by DEFAULT_ADMIN_ROLE or SENTINEL_ROLE.
    /// @dev User `disable()` and `setConfig()` remain callable while paused.
    function pause() external onlyAdminOrSentinel {
        _pause();
    }

    /// @notice Resumes keeper rebalances. Strictly restricted to DEFAULT_ADMIN_ROLE.
    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /// @notice Immediately blocks new deposits into `marketId`, while keeping withdrawals enabled
    ///         so the keeper can still evacuate users out of a compromised or illiquid market
    ///         (fee-free and bypassing user cooldown).
    /// @dev Callable by DEFAULT_ADMIN_ROLE or SENTINEL_ROLE.
    function disableMarketDeposits(bytes32 marketId) external onlyAdminOrSentinel {
        if (marketStatus[marketId] != MarketStatus.Active) revert MarketNotActive();
        marketStatus[marketId] = MarketStatus.WithdrawOnly;
        if (!_activeMarkets.remove(marketId)) revert MarketNotActive();
        emit MarketDepositsDisabled(marketId);
    }

    /// @notice Immediately reduces the protocol fee (e.g., for fee-free periods or emergencies).
    /// @dev Strictly monotone decrease only; any fee increase requires the 48-hour timelock (`queueSetFeeBps`).
    function reduceFeeBps(uint16 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        uint16 previous = feeBps;
        if (newFeeBps >= previous) revert FeeBpsNotLower();
        if (hasPendingFeeBps) {
            hasPendingFeeBps = false;
            pendingFeeBps = 0;
            pendingFeeBpsReadyAt = 0;
            emit FeeBpsQueueCancelled();
        }
        feeBps = newFeeBps;
        emit FeeBpsUpdated(previous, newFeeBps);
    }

    /// @notice Withdraws all USDC held by this contract (accumulated protocol fees plus any direct
    ///         USDC transfers) strictly to the current `feeRecipient`.
    /// @dev Callable by `feeRecipient` or `DEFAULT_ADMIN_ROLE`, even while paused.
    ///      User principal never sits in this contract between transactions (`nonReentrant` + exact
    ///      conservation check `balance == usdcBefore + res.fee`), so the full contract USDC balance
    ///      is always safe to claim. If `feeRecipient` is changed via the 48-hour timelock, the prior
    ///      recipient can claim during the 48h window; any unclaimed balance transfers to the new recipient.
    function claimFees() external nonReentrant returns (uint256 amount) {
        address sender = _msgSender();
        address recipient = feeRecipient;
        if (sender != recipient && !hasRole(DEFAULT_ADMIN_ROLE, sender)) {
            revert UnauthorizedFeeClaim();
        }
        amount = USDC.balanceOf(address(this));
        if (amount == 0) revert NothingToClaim();

        USDC.safeTransfer(recipient, amount);
        emit FeesClaimed(recipient, amount);
    }

    // -------------------------------------------------------------------------
    // 48-Hour Timelocked Governance Actions (DEFAULT_ADMIN_ROLE only)
    // -------------------------------------------------------------------------

    /// @notice Queue a new (or previously disabled) Morpho Blue USDC market for activation after 48h.
    function queueAddMarket(bytes32 marketId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (marketStatus[marketId] == MarketStatus.Active) revert MarketAlreadyActive();
        if (queuedMarketReadyAt[marketId] != 0) revert AlreadyQueued();
        _validateUsdcMarket(marketId);

        uint64 readyAt = SafeCast.toUint64(block.timestamp + TIMELOCK_DELAY);
        queuedMarketReadyAt[marketId] = readyAt;
        emit MarketQueued(marketId, readyAt);
    }

    function executeAddMarket(bytes32 marketId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        uint64 readyAt = queuedMarketReadyAt[marketId];
        if (readyAt == 0) revert NothingQueued();
        if (block.timestamp < readyAt) revert TimelockNotElapsed();

        delete queuedMarketReadyAt[marketId];
        _validateUsdcMarket(marketId);
        marketStatus[marketId] = MarketStatus.Active;
        if (!_activeMarkets.add(marketId)) revert MarketAlreadyActive();
        emit MarketActivated(marketId);
    }

    function cancelQueuedMarket(bytes32 marketId) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (queuedMarketReadyAt[marketId] == 0) revert NothingQueued();
        delete queuedMarketReadyAt[marketId];
        emit MarketQueueCancelled(marketId);
    }

    function queueSetFeeBps(uint16 newFeeBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newFeeBps > MAX_FEE_BPS) revert FeeBpsTooHigh();
        uint64 readyAt = SafeCast.toUint64(block.timestamp + TIMELOCK_DELAY);
        hasPendingFeeBps = true;
        pendingFeeBps = newFeeBps;
        pendingFeeBpsReadyAt = readyAt;
        emit FeeBpsQueued(newFeeBps, readyAt);
    }

    function executeSetFeeBps() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!hasPendingFeeBps) revert NothingQueued();
        if (block.timestamp < pendingFeeBpsReadyAt) revert TimelockNotElapsed();

        uint16 previous = feeBps;
        uint16 next = pendingFeeBps;
        hasPendingFeeBps = false;
        pendingFeeBps = 0;
        pendingFeeBpsReadyAt = 0;
        feeBps = next;
        emit FeeBpsUpdated(previous, next);
    }

    function cancelQueuedFeeBps() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (!hasPendingFeeBps) revert NothingQueued();
        hasPendingFeeBps = false;
        pendingFeeBps = 0;
        pendingFeeBpsReadyAt = 0;
        emit FeeBpsQueueCancelled();
    }

    function queueSetFeeRecipient(address newFeeRecipient) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newFeeRecipient == address(0)) revert ZeroAddress();
        if (newFeeRecipient == address(this)) revert InvalidFeeRecipient();
        uint64 readyAt = SafeCast.toUint64(block.timestamp + TIMELOCK_DELAY);
        pendingFeeRecipient = newFeeRecipient;
        pendingFeeRecipientReadyAt = readyAt;
        emit FeeRecipientQueued(newFeeRecipient, readyAt);
    }

    /// @notice Applies a queued `feeRecipient` update after the 48-hour timelock.
    /// @dev Any unclaimed USDC fee balance on this contract becomes claimable to the new
    ///      `feeRecipient`; the previous recipient can claim during the 48-hour timelock window, and
    ///      this design guarantees fees cannot be permanently stranded if the old recipient is unusable.
    function executeSetFeeRecipient() external onlyRole(DEFAULT_ADMIN_ROLE) {
        address next = pendingFeeRecipient;
        if (next == address(0)) revert NothingQueued();
        if (block.timestamp < pendingFeeRecipientReadyAt) revert TimelockNotElapsed();

        address previous = feeRecipient;
        pendingFeeRecipient = address(0);
        pendingFeeRecipientReadyAt = 0;
        feeRecipient = next;
        emit FeeRecipientUpdated(previous, next);
    }

    function cancelQueuedFeeRecipient() external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (pendingFeeRecipient == address(0)) revert NothingQueued();
        pendingFeeRecipient = address(0);
        pendingFeeRecipientReadyAt = 0;
        emit FeeRecipientQueueCancelled();
    }

    // -------------------------------------------------------------------------
    // User Configuration (always callable, even if paused)
    // -------------------------------------------------------------------------

    /// @notice Configure or toggle automation for caller.
    /// @dev `periodFeeCap` is enforced per resetting 30-day period anchored on the first non-zero
    ///      fee rebalance (not a trailing sliding window). Never resets `periodFeeSpent`,
    ///      `periodStart`, `lastRebalanceAt`, or `nonce`.
    function setConfig(
        bool enabled,
        uint16 maxFeeBps,
        uint32 cooldown,
        uint128 periodFeeCap
    ) external {
        _setConfig(_msgSender(), enabled, maxFeeBps, cooldown, periodFeeCap);
    }

    /// @notice Fast 1-call off switch for caller.
    function disable() external {
        address sender = _msgSender();
        UserConfig storage cfg = _userConfigs[sender];
        cfg.enabled = false;
        unchecked {
            cfg.configVersion += 1;
        }
        emit UserConfigUpdated(
            sender,
            false,
            cfg.configVersion,
            cfg.maxFeeBps,
            cfg.cooldown,
            cfg.periodFeeCap
        );
    }

    /// @notice Authorize MorfaRebalancer in Morpho Blue via EIP-712 signature and enable config in one tx.
    /// @dev Calls `setAuthorizationWithSig` whenever not yet authorized OR when `auth.nonce >= MORPHO.nonce(sender)`
    ///      (consuming any live signature nonce and reverting on unconsumed future nonces), while still skipping
    ///      already-consumed nonces (`auth.nonce < MORPHO.nonce(sender)`) for mempool front-run resilience.
    function enableWithSig(
        uint16 maxFeeBps,
        uint32 cooldown,
        uint128 periodFeeCap,
        Authorization calldata auth,
        Signature calldata sig
    ) external {
        address sender = _msgSender();
        if (
            auth.authorizer != sender ||
            auth.authorized != address(this) ||
            !auth.isAuthorized
        ) {
            revert InvalidAuthorization();
        }
        if (!MORPHO.isAuthorized(sender, address(this)) || MORPHO.nonce(sender) <= auth.nonce) {
            MORPHO.setAuthorizationWithSig(auth, sig);
        }
        _setConfig(sender, true, maxFeeBps, cooldown, periodFeeCap);
    }

    // -------------------------------------------------------------------------
    // Rebalance Execution (KEEPER_ROLE Only)
    // -------------------------------------------------------------------------

    /// @notice Rebalance a single user's Morpho Blue USDC position from `fromMarketId` to `toMarketId`.
    function rebalance(
        RebalanceParams calldata p
    ) external onlyRole(KEEPER_ROLE) whenNotPaused nonReentrant {
        _executeRebalance(p);
    }

    /// @notice Execute a batch of rebalances with per-item rollback isolation so one illiquid or
    ///         stale item does not revert the entire batch.
    function rebalanceBatch(
        RebalanceParams[] calldata batch
    )
        external
        onlyRole(KEEPER_ROLE)
        whenNotPaused
        nonReentrant
        returns (uint256 succeeded, uint256 failed)
    {
        uint256 len = batch.length;
        for (uint256 i = 0; i < len; ++i) {
            try this.executeBatchItem(batch[i]) {
                unchecked {
                    ++succeeded;
                }
            } catch (bytes memory reason) {
                unchecked {
                    ++failed;
                }
                emit BatchItemFailed(
                    i,
                    batch[i].user,
                    batch[i].fromMarketId,
                    batch[i].toMarketId,
                    reason
                );
            }
        }
    }

    /// @dev Self-only entrypoint for isolated per-item try/catch inside `rebalanceBatch`.
    function executeBatchItem(RebalanceParams calldata p) external {
        if (msg.sender != address(this)) revert OnlySelf();
        _executeRebalance(p);
    }

    // -------------------------------------------------------------------------
    // View Helpers
    // -------------------------------------------------------------------------

    function getActiveMarkets() external view returns (bytes32[] memory) {
        return _activeMarkets.values();
    }

    function activeMarketCount() external view returns (uint256) {
        return _activeMarkets.length();
    }

    function isActiveMarket(bytes32 marketId) external view returns (bool) {
        return _activeMarkets.contains(marketId);
    }

    function getUserConfig(address user) external view returns (UserConfig memory) {
        return _userConfigs[user];
    }

    function getRemainingPeriodFeeBudget(
        address user
    ) external view returns (uint256 remaining, uint256 spentInWindow, bool windowWillReset) {
        UserConfig memory cfg = _userConfigs[user];
        if (cfg.periodStart == 0 || block.timestamp >= uint256(cfg.periodStart) + FEE_PERIOD_DURATION) {
            return (uint256(cfg.periodFeeCap), 0, true);
        }
        spentInWindow = uint256(cfg.periodFeeSpent);
        remaining = cfg.periodFeeCap > cfg.periodFeeSpent
            ? uint256(cfg.periodFeeCap - cfg.periodFeeSpent)
            : 0;
        windowWillReset = false;
    }

    // -------------------------------------------------------------------------
    // Internal Logic
    // -------------------------------------------------------------------------

    function _setConfig(
        address user,
        bool enabled,
        uint16 maxFeeBps,
        uint32 cooldown,
        uint128 periodFeeCap
    ) internal {
        if (maxFeeBps > MAX_FEE_BPS) revert FeeBpsTooHigh();
        if (enabled && periodFeeCap == 0) revert InvalidPeriodFeeCap();

        UserConfig storage cfg = _userConfigs[user];
        cfg.enabled = enabled;
        cfg.maxFeeBps = maxFeeBps;
        cfg.cooldown = cooldown;
        cfg.periodFeeCap = periodFeeCap;
        unchecked {
            cfg.configVersion += 1;
        }

        emit UserConfigUpdated(
            user,
            enabled,
            cfg.configVersion,
            maxFeeBps,
            cooldown,
            periodFeeCap
        );
    }

    function _validateUsdcMarket(bytes32 marketId) internal view {
        if (MORPHO.market(marketId).lastUpdate == 0) revert MarketNotInitialized();
        MarketParams memory p = MORPHO.idToMarketParams(marketId);
        if (p.loanToken != address(USDC)) revert MarketNotUsdc();
    }

    struct ExecResult {
        uint256 received;
        uint256 burnedShares;
        uint256 fee;
        uint256 netAssets;
        uint256 sharesOut;
    }

    function _executeRebalance(RebalanceParams calldata p) internal {
        uint16 currentFeeBps = _validateRebalancePreconditions(p);

        // Effects before external interactions (CEI); reverted atomically if any step fails.
        UserConfig storage cfg = _userConfigs[p.user];
        cfg.lastRebalanceAt = Time.timestamp();
        cfg.nonce = p.expectedNonce + 1;

        // Snapshot USDC balance so accumulated fees and accidental donations cannot DoS rebalances
        uint256 usdcBefore = USDC.balanceOf(address(this));
        ExecResult memory res;

        (res.received, res.burnedShares) = _withdrawFromSource(p, usdcBefore);
        (res.fee, res.netAssets) = _accountPeriodFee(cfg, res.received, currentFeeBps);
        res.sharesOut = _supplyAndVerifyTarget(p, res.netAssets);

        // Exact balance conservation: contract retains ONLY `res.fee`, zero wei of user principal.
        if (USDC.balanceOf(address(this)) != usdcBefore + res.fee) revert ResidualBalance();

        emit Rebalanced(
            p.user,
            p.fromMarketId,
            p.toMarketId,
            res.received,
            res.burnedShares,
            res.netAssets,
            res.sharesOut,
            res.fee,
            p.expectedNonce
        );
    }

    function _validateRebalancePreconditions(
        RebalanceParams calldata p
    ) internal view returns (uint16 currentFeeBps) {
        if (p.user == address(0)) revert ZeroAddress();
        if (block.timestamp > p.deadline) revert DeadlineExpired();
        if ((p.assets == 0) == (p.shares == 0)) revert InvalidAmountSpec();
        if (p.fromMarketId == p.toMarketId) revert SameMarket();
        MarketStatus fromStatus = marketStatus[p.fromMarketId];
        if (fromStatus == MarketStatus.Disallowed) revert SourceMarketDisallowed();
        if (marketStatus[p.toMarketId] != MarketStatus.Active) revert TargetMarketNotActive();

        UserConfig storage cfg = _userConfigs[p.user];
        if (!cfg.enabled) revert UserNotEnabled();
        if (cfg.configVersion != p.expectedVersion) revert StaleConfigVersion();
        if (cfg.nonce != p.expectedNonce) revert InvalidNonce();
        if (!MORPHO.isAuthorized(p.user, address(this))) revert MorphoNotAuthorized();

        // Emergency evacuations out of WithdrawOnly markets are fee-free and bypass cooldown.
        bool isEvacuation = fromStatus == MarketStatus.WithdrawOnly;
        currentFeeBps = isEvacuation ? 0 : feeBps;
        if (currentFeeBps > cfg.maxFeeBps) revert FeeBpsExceedsUserMax();
        if (
            !isEvacuation &&
            cfg.lastRebalanceAt != 0 &&
            block.timestamp < uint256(cfg.lastRebalanceAt) + uint256(cfg.cooldown)
        ) {
            revert CooldownActive();
        }
    }

    function _withdrawFromSource(
        RebalanceParams calldata p,
        uint256 usdcBefore
    ) internal returns (uint256 received, uint256 burnedShares) {
        MarketParams memory paramsA = MORPHO.idToMarketParams(p.fromMarketId);
        if (paramsA.loanToken != address(USDC)) revert MarketNotUsdc();

        uint256 withdrawnAssets;
        (withdrawnAssets, burnedShares) = MORPHO.withdraw(
            paramsA,
            p.assets,
            p.shares,
            p.user,
            address(this)
        );
        if (withdrawnAssets == 0) revert ZeroWithdrawn();

        received = USDC.balanceOf(address(this)) - usdcBefore;
        if (received != withdrawnAssets) revert UnexpectedReceivedAmount();
    }

    function _accountPeriodFee(
        UserConfig storage cfg,
        uint256 received,
        uint16 currentFeeBps
    ) internal returns (uint256 fee, uint256 netAssets) {
        if (currentFeeBps == 0) {
            return (0, received);
        }

        // Floor fee calculation with full 512-bit precision.
        // Zero-wei dust fees do not anchor or mutate the 30-day resetting fee period.
        fee = Math.mulDiv(received, uint256(currentFeeBps), BPS_DENOMINATOR, Math.Rounding.Floor);
        if (fee == 0) {
            return (0, received);
        }

        uint48 periodStart = cfg.periodStart;
        uint128 baseSpent = cfg.periodFeeSpent;
        if (periodStart == 0 || block.timestamp >= uint256(periodStart) + FEE_PERIOD_DURATION) {
            periodStart = Time.timestamp();
            baseSpent = 0;
        }

        uint256 newSpent = uint256(baseSpent) + fee;
        if (newSpent > uint256(cfg.periodFeeCap)) revert PeriodFeeCapExceeded();

        netAssets = received - fee;
        if (netAssets == 0) revert ZeroNetAssets();

        cfg.periodStart = periodStart;
        cfg.periodFeeSpent = SafeCast.toUint128(newSpent);
    }

    function _supplyAndVerifyTarget(
        RebalanceParams calldata p,
        uint256 netAssets
    ) internal returns (uint256 sharesOut) {
        MarketParams memory paramsB = MORPHO.idToMarketParams(p.toMarketId);
        if (paramsB.loanToken != address(USDC)) revert MarketNotUsdc();

        // Ensure Morpho allowance covers netAssets (safe even if a token decrements max approval)
        if (USDC.allowance(address(this), address(MORPHO)) < netAssets) {
            USDC.forceApprove(address(MORPHO), type(uint256).max);
        }

        uint256 suppliedAssets;
        (suppliedAssets, sharesOut) = MORPHO.supply(paramsB, netAssets, 0, p.user, "");
        if (suppliedAssets != netAssets) revert UnexpectedSuppliedAmount();
        if (sharesOut == 0 || sharesOut < p.minSharesOut) revert InsufficientSharesOut();

        // Post-supply rounding & pre-supply target market risk guardrails.
        // Reading mB right after MORPHO.supply captures exact interest-accrued state at
        // block.timestamp; subtracting netAssets evaluates TVL and utilization BEFORE this
        // user's deposit so a large rebalance cannot self-satisfy MIN_MARKET_SUPPLY or
        // dilute a 100%-utilized distressed market.
        Market memory mB = MORPHO.market(p.toMarketId);
        uint256 shareValue = _toAssetsDown(
            sharesOut,
            uint256(mB.totalSupplyAssets),
            uint256(mB.totalSupplyShares)
        );
        if (shareValue + MAX_ROUNDING_LOSS < netAssets) revert ExcessiveRoundingLoss();

        uint256 preSupplyAssets = uint256(mB.totalSupplyAssets) - netAssets;
        if (preSupplyAssets < MIN_MARKET_SUPPLY) revert TargetSupplyTooLow();
        if (
            uint256(mB.totalBorrowAssets) * WAD >
            preSupplyAssets * MAX_TARGET_UTILIZATION_WAD
        ) {
            revert TargetUtilizationTooHigh();
        }
    }

    /// @dev Mirrors Morpho Blue SharesMathLib.toAssetsDown with full 512-bit intermediate precision.
    function _toAssetsDown(
        uint256 shares,
        uint256 totalAssets,
        uint256 totalShares
    ) internal pure returns (uint256) {
        return Math.mulDiv(
            shares,
            totalAssets + VIRTUAL_ASSETS,
            totalShares + VIRTUAL_SHARES,
            Math.Rounding.Floor
        );
    }
}
