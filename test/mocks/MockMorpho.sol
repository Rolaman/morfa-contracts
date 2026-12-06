// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Authorization, IMorpho, Market, MarketParams, Position, Signature } from "../../contracts/interfaces/IMorpho.sol";

/// @notice Minimal faithful Morpho Blue mock for fast Solidity unit & fuzz testing.
///         Uses exact Morpho virtual shares/assets math (VIRTUAL_SHARES = 1e6, VIRTUAL_ASSETS = 1).
contract MockMorpho is IMorpho {
    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1;

    mapping(bytes32 => MarketParams) private _params;
    mapping(bytes32 => Market) private _markets;
    mapping(bytes32 => mapping(address => Position)) private _positions;
    mapping(address => mapping(address => bool)) public override isAuthorized;
    mapping(address => uint256) public override nonce;

    // Test hooks to simulate failure modes
    mapping(bytes32 => bool) public forceSupplyRevert;
    mapping(bytes32 => uint256) public forceMintSharesDivisor;

    function DOMAIN_SEPARATOR() external pure override returns (bytes32) {
        return keccak256("MOCK_MORPHO_DOMAIN");
    }

    function idOf(MarketParams memory p) public pure returns (bytes32) {
        return keccak256(abi.encode(p));
    }

    function createMarket(MarketParams memory p) external returns (bytes32 id) {
        id = idOf(p);
        _params[id] = p;
        _markets[id].lastUpdate = uint128(block.timestamp);
    }

    /// @notice Helper to seed initial TVL & borrow state for testing risk boundaries.
    function seedMarketState(
        bytes32 id,
        uint128 totalSupplyAssets,
        uint128 totalBorrowAssets
    ) external {
        require(_markets[id].lastUpdate != 0, "NO_MARKET");
        uint128 totalSupplyShares = uint128(uint256(totalSupplyAssets) * VIRTUAL_SHARES);
        _markets[id] = Market({
            totalSupplyAssets: totalSupplyAssets,
            totalSupplyShares: totalSupplyShares,
            totalBorrowAssets: totalBorrowAssets,
            totalBorrowShares: uint128(uint256(totalBorrowAssets) * VIRTUAL_SHARES),
            lastUpdate: uint128(block.timestamp),
            fee: 0
        });
    }

    function setForceSupplyRevert(bytes32 id, bool shouldRevert) external {
        forceSupplyRevert[id] = shouldRevert;
    }

    function setForceMintSharesDivisor(bytes32 id, uint256 divisor) external {
        forceMintSharesDivisor[id] = divisor;
    }

    function idToMarketParams(bytes32 id) external view override returns (MarketParams memory) {
        return _params[id];
    }

    function market(bytes32 id) external view override returns (Market memory) {
        return _markets[id];
    }

    function position(bytes32 id, address user) external view override returns (Position memory) {
        return _positions[id][user];
    }

    function setAuthorization(address authorized, bool newIsAuthorized) external override {
        isAuthorized[msg.sender][authorized] = newIsAuthorized;
    }

    function setAuthorizationWithSig(
        Authorization memory authorization,
        Signature calldata signature
    ) external override {
        require(block.timestamp <= authorization.deadline, "SIG_EXPIRED");
        require(authorization.nonce == nonce[authorization.authorizer], "BAD_NONCE");
        // Verify dummy signature tag in unit tests (real EIP-712 verified in Mainnet fork tests)
        require(signature.v == 27 || signature.v == 28, "BAD_SIG");
        nonce[authorization.authorizer] += 1;
        isAuthorized[authorization.authorizer][authorization.authorized] = authorization.isAuthorized;
    }

    function accrueInterest(MarketParams memory) external override {}

    function supply(
        MarketParams memory p,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        bytes memory
    ) external override returns (uint256 assetsSupplied, uint256 sharesSupplied) {
        bytes32 id = idOf(p);
        require(!forceSupplyRevert[id], "FORCED_SUPPLY_REVERT");
        require((assets == 0) != (shares == 0), "INCONSISTENT_INPUT");

        Market storage m = _markets[id];
        if (assets > 0) {
            assetsSupplied = assets;
            sharesSupplied =
                (assets * (uint256(m.totalSupplyShares) + VIRTUAL_SHARES)) /
                (uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS);
            if (forceMintSharesDivisor[id] > 1) {
                sharesSupplied = sharesSupplied / forceMintSharesDivisor[id];
            }
        } else {
            sharesSupplied = shares;
            assetsSupplied =
                (shares * (uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS) +
                    (uint256(m.totalSupplyShares) + VIRTUAL_SHARES) -
                    1) /
                (uint256(m.totalSupplyShares) + VIRTUAL_SHARES);
        }

        _positions[id][onBehalf].supplyShares += sharesSupplied;
        m.totalSupplyShares += uint128(sharesSupplied);
        m.totalSupplyAssets += uint128(assetsSupplied);

        require(
            IERC20(p.loanToken).transferFrom(msg.sender, address(this), assetsSupplied),
            "TRANSFER_FROM_FAILED"
        );
    }

    function withdraw(
        MarketParams memory p,
        uint256 assets,
        uint256 shares,
        address onBehalf,
        address receiver
    ) external override returns (uint256 assetsWithdrawn, uint256 sharesWithdrawn) {
        require(msg.sender == onBehalf || isAuthorized[onBehalf][msg.sender], "UNAUTHORIZED");
        require((assets == 0) != (shares == 0), "INCONSISTENT_INPUT");

        bytes32 id = idOf(p);
        Market storage m = _markets[id];
        if (assets > 0) {
            assetsWithdrawn = assets;
            // Morpho rounds withdrawn shares UP
            sharesWithdrawn =
                (assets * (uint256(m.totalSupplyShares) + VIRTUAL_SHARES) +
                    (uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS) -
                    1) /
                (uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS);
        } else {
            sharesWithdrawn = shares;
            assetsWithdrawn =
                (shares * (uint256(m.totalSupplyAssets) + VIRTUAL_ASSETS)) /
                (uint256(m.totalSupplyShares) + VIRTUAL_SHARES);
        }

        require(_positions[id][onBehalf].supplyShares >= sharesWithdrawn, "INSUFFICIENT_SHARES");
        uint256 availableLiquidity = uint256(m.totalSupplyAssets) - uint256(m.totalBorrowAssets);
        require(availableLiquidity >= assetsWithdrawn, "INSUFFICIENT_LIQUIDITY");

        _positions[id][onBehalf].supplyShares -= sharesWithdrawn;
        m.totalSupplyShares -= uint128(sharesWithdrawn);
        m.totalSupplyAssets -= uint128(assetsWithdrawn);

        require(IERC20(p.loanToken).transfer(receiver, assetsWithdrawn), "TRANSFER_FAILED");
    }
}
