// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IAccessControl } from "@openzeppelin/contracts/access/IAccessControl.sol";
import {
    IAccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/IAccessControlDefaultAdminRules.sol";
import { Pausable } from "@openzeppelin/contracts/utils/Pausable.sol";
import { MorfaRebalancer } from "../contracts/MorfaRebalancer.sol";
import { Authorization, MarketParams, Signature } from "../contracts/interfaces/IMorpho.sol";
import { MockMorpho } from "./mocks/MockMorpho.sol";
import { MockUSDC } from "./mocks/MockUSDC.sol";

interface Vm {
    function prank(address msgSender) external;
    function startPrank(address msgSender) external;
    function stopPrank() external;
    function warp(uint256 newTimestamp) external;
    function expectRevert(bytes4 revertData) external;
    function expectRevert(bytes calldata revertData) external;
    function expectRevert() external;
}

contract MorfaRebalancerTest {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address private constant OWNER = address(0xA11CE);
    address private constant NEW_OWNER = address(0xA11CF);
    address private constant KEEPER = address(0xB0B);
    address private constant KEEPER_2 = address(0xB0C);
    address private constant SENTINEL = address(0x5E47);
    address private constant FEE_RECIPIENT = address(0xFEE1);
    address private constant USER1 = address(0x1001);
    address private constant USER2 = address(0x1002);
    address private constant USER3 = address(0x1003);
    address private constant ATTACKER = address(0xBAD);
    address private constant IRM = address(0x1111);

    MockUSDC private usdc;
    MockUSDC private otherToken;
    MockMorpho private morpho;
    MorfaRebalancer private rebalancer;

    MarketParams private paramsA;
    MarketParams private paramsB;
    MarketParams private paramsC;
    MarketParams private paramsSmall;
    MarketParams private paramsHighUtil;
    MarketParams private paramsNonUsdc;

    bytes32 private idA;
    bytes32 private idB;
    bytes32 private idC;
    bytes32 private idSmall;
    bytes32 private idHighUtil;
    bytes32 private idNonUsdc;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new MockUSDC();
        otherToken = new MockUSDC();
        morpho = new MockMorpho();

        paramsA = MarketParams(address(usdc), address(0xC011), address(0x0A11), IRM, 0.86e18);
        paramsB = MarketParams(address(usdc), address(0xC022), address(0x0A22), IRM, 0.86e18);
        paramsC = MarketParams(address(usdc), address(0xC033), address(0x0A33), IRM, 0.915e18);
        paramsSmall = MarketParams(address(usdc), address(0xC044), address(0x0A44), IRM, 0.86e18);
        paramsHighUtil = MarketParams(address(usdc), address(0xC055), address(0x0A55), IRM, 0.86e18);
        paramsNonUsdc = MarketParams(address(otherToken), address(0xC066), address(0x0A66), IRM, 0.86e18);

        idA = morpho.createMarket(paramsA);
        idB = morpho.createMarket(paramsB);
        idC = morpho.createMarket(paramsC);
        idSmall = morpho.createMarket(paramsSmall);
        idHighUtil = morpho.createMarket(paramsHighUtil);
        idNonUsdc = morpho.createMarket(paramsNonUsdc);

        // Seed healthy markets ($5M supply, $4M borrow => 80% util, $1M liquidity)
        morpho.seedMarketState(idA, 5_000_000e6, 4_000_000e6);
        morpho.seedMarketState(idB, 5_000_000e6, 4_000_000e6);
        morpho.seedMarketState(idC, 5_000_000e6, 4_000_000e6);
        // Small market ($50k supply < $100k on-chain minimum)
        morpho.seedMarketState(idSmall, 50_000e6, 20_000e6);
        // High utilization market ($1M supply, $970k borrow => 97% > 95% cap)
        morpho.seedMarketState(idHighUtil, 1_000_000e6, 970_000e6);
        morpho.seedMarketState(idNonUsdc, 5_000_000e6, 4_000_000e6);

        // Give mock Morpho ample USDC liquidity backing seeded markets
        usdc.mint(address(morpho), 20_000_000e6);

        bytes32[] memory initialMarkets = new bytes32[](4);
        initialMarkets[0] = idA;
        initialMarkets[1] = idB;
        initialMarkets[2] = idSmall;
        initialMarkets[3] = idHighUtil;

        rebalancer = new MorfaRebalancer(
            address(morpho),
            address(usdc),
            OWNER,
            KEEPER,
            SENTINEL,
            FEE_RECIPIENT,
            5, // initialFeeBps = 5 (0.05%)
            initialMarkets
        );
    }

    function _supplyAndEnable(
        address user,
        MarketParams memory p,
        uint256 depositUsdc,
        uint16 maxFeeBps,
        uint32 cooldown,
        uint128 periodFeeCap
    ) internal returns (uint256 mintedShares) {
        usdc.mint(user, depositUsdc);
        vm.startPrank(user);
        usdc.approve(address(morpho), depositUsdc);
        (, mintedShares) = morpho.supply(p, depositUsdc, 0, user, "");
        morpho.setAuthorization(address(rebalancer), true);
        rebalancer.setConfig(true, maxFeeBps, cooldown, periodFeeCap);
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------
    // 1. Constructor validation
    // -------------------------------------------------------------------------

    function test_ConstructorRejectsInvalidParams() public {
        bytes32[] memory empty = new bytes32[](0);

        vm.expectRevert(MorfaRebalancer.FeeBpsTooHigh.selector);
        new MorfaRebalancer(address(morpho), address(usdc), OWNER, KEEPER, SENTINEL, FEE_RECIPIENT, 101, empty);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector,
                address(0)
            )
        );
        new MorfaRebalancer(address(morpho), address(usdc), address(0), KEEPER, SENTINEL, FEE_RECIPIENT, 5, empty);

        vm.expectRevert(MorfaRebalancer.ZeroAddress.selector);
        new MorfaRebalancer(address(morpho), address(usdc), OWNER, KEEPER, address(0), FEE_RECIPIENT, 5, empty);

        bytes32[] memory badToken = new bytes32[](1);
        badToken[0] = idNonUsdc;
        vm.expectRevert(MorfaRebalancer.MarketNotUsdc.selector);
        new MorfaRebalancer(address(morpho), address(usdc), OWNER, KEEPER, SENTINEL, FEE_RECIPIENT, 5, badToken);

        bytes32[] memory dup = new bytes32[](2);
        dup[0] = idA;
        dup[1] = idA;
        vm.expectRevert(MorfaRebalancer.DuplicateMarket.selector);
        new MorfaRebalancer(address(morpho), address(usdc), OWNER, KEEPER, SENTINEL, FEE_RECIPIENT, 5, dup);
    }

    // -------------------------------------------------------------------------
    // 2. Rebalance core flows (assets & shares, fee floor, zero residual)
    // -------------------------------------------------------------------------

    function test_RebalanceByAssets_DeductsFlooredFeeAndKeepsSameOwner() public {
        _supplyAndEnable(USER1, paramsA, 10_000e6, 5, 1 hours, 50e6);

        // Donate 777 wei USDC to rebalancer to prove donation cannot DoS rebalances
        usdc.mint(address(rebalancer), 777);

        MorfaRebalancer.RebalanceParams memory req = MorfaRebalancer.RebalanceParams({
            user: USER1,
            fromMarketId: idA,
            toMarketId: idB,
            assets: 10_000e6,
            shares: 0,
            minSharesOut: 1,
            expectedVersion: 1,
            expectedNonce: 0,
            deadline: uint64(block.timestamp + 300)
        });

        vm.prank(KEEPER);
        rebalancer.rebalance(req);

        // 5 bps of 10,000 USDC = 5.000000 USDC retained in contract (Pull model)
        assert(usdc.balanceOf(FEE_RECIPIENT) == 0);
        // Contract balance = donated 777 wei + 5e6 fee (zero user principal residual)
        assert(usdc.balanceOf(address(rebalancer)) == 777 + 5e6);
        // User received shares in market B
        assert(morpho.position(idB, USER1).supplyShares > 0);
        // State updated
        MorfaRebalancer.UserConfig memory cfg = rebalancer.getUserConfig(USER1);
        assert(cfg.nonce == 1);
        assert(cfg.periodFeeSpent == 5e6);
        assert(cfg.lastRebalanceAt == uint48(block.timestamp));

        // Claim sweeps full USDC balance (fees + accidental donation) strictly to FEE_RECIPIENT
        vm.prank(FEE_RECIPIENT);
        uint256 claimed = rebalancer.claimFees();
        assert(claimed == 777 + 5e6);
        assert(usdc.balanceOf(FEE_RECIPIENT) == 777 + 5e6);
        assert(usdc.balanceOf(address(rebalancer)) == 0);
    }

    function test_RebalanceByShares_LeavesZeroDustInSourceMarket() public {
        uint256 shares = _supplyAndEnable(USER1, paramsA, 100e6, 5, 1 hours, 10e6);

        MorfaRebalancer.RebalanceParams memory req = MorfaRebalancer.RebalanceParams({
            user: USER1,
            fromMarketId: idA,
            toMarketId: idB,
            assets: 0,
            shares: shares,
            minSharesOut: 1,
            expectedVersion: 1,
            expectedNonce: 0,
            deadline: uint64(block.timestamp + 300)
        });

        vm.prank(KEEPER);
        rebalancer.rebalance(req);

        // 0 dust left in market A
        assert(morpho.position(idA, USER1).supplyShares == 0);
        assert(morpho.position(idB, USER1).supplyShares > 0);
        // 5 bps of 100 USDC = 0.05 USDC = 50_000 wei retained in contract
        assert(usdc.balanceOf(address(rebalancer)) == 50_000);
    }

    function test_PullFees_ClaimAuth_WhilePaused_AndRecipientHandoff() public {
        // NothingToClaim when contract USDC balance == 0
        vm.prank(FEE_RECIPIENT);
        vm.expectRevert(MorfaRebalancer.NothingToClaim.selector);
        rebalancer.claimFees();

        // Donate 999 wei directly to contract -> does not DoS rebalance and is recoverable via claimFees
        usdc.mint(address(rebalancer), 999);
        _supplyAndEnable(USER1, paramsA, 20_000e6, 5, 0, 100e6);

        // 1st rebalance: 10,000 USDC -> 5 USDC fee retained alongside 999 wei donation
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idA, idB, 10_000e6, 0, 1, 1, 0, uint64(block.timestamp + 300))
        );
        assert(usdc.balanceOf(address(rebalancer)) == 5e6 + 999);

        // Unauthorized callers (ATTACKER, KEEPER) cannot claim
        vm.prank(ATTACKER);
        vm.expectRevert(MorfaRebalancer.UnauthorizedFeeClaim.selector);
        rebalancer.claimFees();

        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.UnauthorizedFeeClaim.selector);
        rebalancer.claimFees();

        // Pause contract -> DEFAULT_ADMIN_ROLE (OWNER) CAN still claim, funds go strictly to FEE_RECIPIENT
        vm.prank(SENTINEL);
        rebalancer.pause();

        vm.prank(OWNER);
        uint256 claimed1 = rebalancer.claimFees();
        assert(claimed1 == 5e6 + 999);
        assert(usdc.balanceOf(FEE_RECIPIENT) == 5e6 + 999);
        assert(usdc.balanceOf(OWNER) == 0);
        assert(usdc.balanceOf(address(rebalancer)) == 0);

        // Second claim with 0 balance reverts
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.NothingToClaim.selector);
        rebalancer.claimFees();

        // Unpause -> 2nd rebalance accrues 2.5 USDC -> change feeRecipient after 48h -> new recipient claims!
        vm.prank(OWNER);
        rebalancer.unpause();
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idA, idB, 5_000e6, 0, 1, 1, 1, uint64(block.timestamp + 300))
        );
        assert(usdc.balanceOf(address(rebalancer)) == 2_500_000);

        address newRecip = address(0xFEE9);
        vm.prank(OWNER);
        rebalancer.queueSetFeeRecipient(newRecip);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(OWNER);
        rebalancer.executeSetFeeRecipient();

        // Old recipient can no longer claim; new recipient claims the unclaimed balance
        vm.prank(FEE_RECIPIENT);
        vm.expectRevert(MorfaRebalancer.UnauthorizedFeeClaim.selector);
        rebalancer.claimFees();

        vm.prank(newRecip);
        uint256 claimed2 = rebalancer.claimFees();
        assert(claimed2 == 2_500_000);
        assert(usdc.balanceOf(newRecip) == 2_500_000);
        assert(usdc.balanceOf(address(rebalancer)) == 0);
    }

    // -------------------------------------------------------------------------
    // 3. Governance: AccessControlDefaultAdminRules + Roles + 48h timelock + Sentinel + EnumerableSet
    // -------------------------------------------------------------------------

    function test_AccessControlDefaultAdminRulesAndRoles() public {
        assert(rebalancer.owner() == OWNER);
        assert(rebalancer.defaultAdmin() == OWNER);
        assert(rebalancer.defaultAdminDelay() == 48 hours);
        assert(rebalancer.hasRole(rebalancer.KEEPER_ROLE(), KEEPER));
        assert(rebalancer.hasRole(rebalancer.SENTINEL_ROLE(), SENTINEL));

        // Admin transfer requires 48h delay + explicit acceptance by NEW_OWNER
        vm.prank(OWNER);
        rebalancer.beginDefaultAdminTransfer(NEW_OWNER);
        (address pendingAdmin, uint48 schedule) = rebalancer.pendingDefaultAdmin();
        assert(pendingAdmin == NEW_OWNER);
        assert(schedule == uint48(block.timestamp + 48 hours));

        vm.prank(ATTACKER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlInvalidDefaultAdmin.selector,
                ATTACKER
            )
        );
        rebalancer.acceptDefaultAdminTransfer();

        // Accepting before schedule elapses must revert
        vm.warp(uint256(schedule));
        vm.prank(NEW_OWNER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControlDefaultAdminRules.AccessControlEnforcedDefaultAdminDelay.selector,
                schedule
            )
        );
        rebalancer.acceptDefaultAdminTransfer();

        // OZ uses strict `schedule < block.timestamp`
        vm.warp(uint256(schedule) + 1);
        vm.prank(NEW_OWNER);
        rebalancer.acceptDefaultAdminTransfer();
        assert(rebalancer.owner() == NEW_OWNER);
        assert(rebalancer.defaultAdmin() == NEW_OWNER);

        // New admin can rotate KEEPER_ROLE with zero downtime
        bytes32 keeperRole = rebalancer.KEEPER_ROLE();
        vm.startPrank(NEW_OWNER);
        rebalancer.grantRole(keeperRole, KEEPER_2);
        rebalancer.revokeRole(keeperRole, KEEPER);
        vm.stopPrank();
        assert(rebalancer.hasRole(keeperRole, KEEPER_2));
        assert(!rebalancer.hasRole(keeperRole, KEEPER));
    }

    function test_SentinelCanEmergencyPauseAndDisableOnly() public {
        bytes32 defaultAdminRole = rebalancer.DEFAULT_ADMIN_ROLE();
        bytes32 sentinelRole = rebalancer.SENTINEL_ROLE();

        // Initial active markets enumerated on-chain
        assert(rebalancer.activeMarketCount() == 4);
        assert(rebalancer.isActiveMarket(idA));
        assert(!rebalancer.isActiveMarket(idC));

        // Attacker cannot pause or disable markets
        vm.prank(ATTACKER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                ATTACKER,
                sentinelRole
            )
        );
        rebalancer.pause();

        // Sentinel CAN pause immediately
        vm.prank(SENTINEL);
        rebalancer.pause();
        assert(rebalancer.paused());

        // Sentinel CANNOT unpause (strictly DEFAULT_ADMIN_ROLE)
        vm.prank(SENTINEL);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                SENTINEL,
                defaultAdminRole
            )
        );
        rebalancer.unpause();

        // Sentinel CANNOT queue markets or fees
        vm.prank(SENTINEL);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                SENTINEL,
                defaultAdminRole
            )
        );
        rebalancer.queueAddMarket(idC);

        // Sentinel CAN immediately disable market deposits -> removes from EnumerableSet
        vm.prank(SENTINEL);
        rebalancer.disableMarketDeposits(idA);
        assert(rebalancer.marketStatus(idA) == MorfaRebalancer.MarketStatus.WithdrawOnly);
        assert(!rebalancer.isActiveMarket(idA));
        assert(rebalancer.activeMarketCount() == 3);

        // Admin CAN unpause
        vm.prank(OWNER);
        rebalancer.unpause();
        assert(!rebalancer.paused());
    }

    function test_MarketTimelockAndInstantEmergencyDisable() public {
        // Queue new market C -> cannot execute before 48h
        vm.prank(OWNER);
        rebalancer.queueAddMarket(idC);

        vm.warp(block.timestamp + 48 hours - 1);
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.TimelockNotElapsed.selector);
        rebalancer.executeAddMarket(idC);

        vm.warp(block.timestamp + 1);
        vm.prank(OWNER);
        rebalancer.executeAddMarket(idC);
        assert(rebalancer.marketStatus(idC) == MorfaRebalancer.MarketStatus.Active);
        assert(rebalancer.isActiveMarket(idC));
        assert(rebalancer.activeMarketCount() == 5);
        assert(rebalancer.getActiveMarkets().length == 5);

        // Instant emergency disable deposits on market C
        uint256 sharesC = _supplyAndEnable(USER1, paramsC, 1_000e6, 5, 0, 50e6);
        vm.prank(OWNER);
        rebalancer.disableMarketDeposits(idC);
        assert(rebalancer.marketStatus(idC) == MorfaRebalancer.MarketStatus.WithdrawOnly);
        assert(!rebalancer.isActiveMarket(idC));
        assert(rebalancer.activeMarketCount() == 4);

        // Deposit INTO WithdrawOnly market C must revert
        _supplyAndEnable(USER2, paramsA, 1_000e6, 5, 0, 50e6);
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.TargetMarketNotActive.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER2,
                fromMarketId: idA,
                toMarketId: idC,
                assets: 1_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Evacuation OUT OF WithdrawOnly market C into active market B MUST succeed!
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idC,
                toMarketId: idB,
                assets: 0,
                shares: sharesC,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(morpho.position(idC, USER1).supplyShares == 0);
        assert(morpho.position(idB, USER1).supplyShares > 0);

        // Re-enabling C requires full 48h timelock again
        vm.prank(OWNER);
        rebalancer.queueAddMarket(idC);
        vm.warp(block.timestamp + 47 hours);
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.TimelockNotElapsed.selector);
        rebalancer.executeAddMarket(idC);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(OWNER);
        rebalancer.executeAddMarket(idC);
        assert(rebalancer.marketStatus(idC) == MorfaRebalancer.MarketStatus.Active);
    }

    function test_FeeAndRecipientTimelockAndHardCap() public {
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.FeeBpsTooHigh.selector);
        rebalancer.queueSetFeeBps(101);

        vm.prank(OWNER);
        rebalancer.queueSetFeeBps(10);
        vm.warp(block.timestamp + 48 hours - 1);
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.TimelockNotElapsed.selector);
        rebalancer.executeSetFeeBps();

        vm.warp(block.timestamp + 1);
        vm.prank(OWNER);
        rebalancer.executeSetFeeBps();
        assert(rebalancer.feeBps() == 10);

        address newRecip = address(0xFEE2);
        vm.prank(OWNER);
        rebalancer.queueSetFeeRecipient(newRecip);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(OWNER);
        rebalancer.executeSetFeeRecipient();
        assert(rebalancer.feeRecipient() == newRecip);
    }

    // -------------------------------------------------------------------------
    // 4. User protections: 30-day fee cap, non-reset on setConfig, cooldown, pause, enableWithSig
    // -------------------------------------------------------------------------

    function test_PeriodFeeCapNotResetBySetConfigAndResetsAfter30Days() public {
        _supplyAndEnable(USER1, paramsA, 20_000e6, 5, 0, 6e6); // 30-day cap = 6 USDC

        // L-01 lazy periodStart: stays 0 until first non-zero fee rebalance
        assert(rebalancer.getUserConfig(USER1).periodStart == 0);

        // Dust rebalance whose floored fee is 0 wei (1_000 * 5 / 10_000 == 0) MUST NOT anchor periodStart
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 1_000,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(rebalancer.getUserConfig(USER1).periodStart == 0);
        assert(rebalancer.getUserConfig(USER1).periodFeeSpent == 0);

        vm.warp(block.timestamp + 20 days);

        // 1st fee-bearing rebalance: 10,000 USDC -> fee = 5 USDC (remaining cap = 1 USDC)
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 10_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 1,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(rebalancer.getUserConfig(USER1).periodStart == uint48(block.timestamp));
        assert(rebalancer.getUserConfig(USER1).periodFeeSpent == 5e6);

        // User disables & re-enables with same 6 USDC cap -> spent MUST NOT reset!
        vm.startPrank(USER1);
        rebalancer.disable();
        rebalancer.setConfig(true, 5, 0, 6e6);
        vm.stopPrank();
        assert(rebalancer.getUserConfig(USER1).periodFeeSpent == 5e6);
        assert(rebalancer.getUserConfig(USER1).configVersion == 3);

        // 2nd rebalance: 5,000 USDC -> fee = 2.5 USDC; 5 + 2.5 = 7.5 > 6 -> MUST REVERT
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.PeriodFeeCapExceeded.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 5_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 3,
                expectedNonce: 2,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Warp 30 days -> window resets automatically, rebalance succeeds!
        vm.warp(block.timestamp + 30 days);
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 5_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 3,
                expectedNonce: 2,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(rebalancer.getUserConfig(USER1).periodFeeSpent == 2_500_000);
    }

    function test_CooldownAndPauseAndDisableWhilePaused() public {
        _supplyAndEnable(USER1, paramsA, 5_000e6, 5, 1 days, 50e6);

        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 2_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Reverse route B -> A before cooldown expires must revert
        vm.warp(block.timestamp + 1 days - 1);
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.CooldownActive.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idB,
                toMarketId: idA,
                assets: 1_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 1,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Pause blocks keeper, but user can STILL disable()
        vm.prank(OWNER);
        rebalancer.pause();

        vm.warp(block.timestamp + 10);
        vm.prank(KEEPER);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idB,
                toMarketId: idA,
                assets: 1_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 1,
                deadline: uint64(block.timestamp + 300)
            })
        );

        vm.prank(USER1);
        rebalancer.disable();
        assert(!rebalancer.getUserConfig(USER1).enabled);
    }

    function test_EnableWithSig_AndFrontRunResilience() public {
        Authorization memory auth = Authorization({
            authorizer: USER1,
            authorized: address(rebalancer),
            isAuthorized: true,
            nonce: 0,
            deadline: block.timestamp + 600
        });
        Signature memory sig = Signature({ v: 27, r: bytes32(uint256(1)), s: bytes32(uint256(2)) });

        // Attacker front-runs Morpho.setAuthorizationWithSig before user's enableWithSig tx mines
        vm.prank(ATTACKER);
        morpho.setAuthorizationWithSig(auth, sig);
        assert(morpho.isAuthorized(USER1, address(rebalancer)));

        // User's enableWithSig STILL succeeds cleanly!
        vm.prank(USER1);
        rebalancer.enableWithSig(10, 1 hours, 25e6, auth, sig);
        assert(rebalancer.getUserConfig(USER1).enabled);
        assert(rebalancer.getUserConfig(USER1).maxFeeBps == 10);
    }

    function test_EnableWithSig_ConsumesLiveNonceWhenAlreadyAuthorized() public {
        // User is already authorized on Morpho (e.g. direct setAuthorization or prior disable())
        vm.prank(USER1);
        morpho.setAuthorization(address(rebalancer), true);
        assert(morpho.nonce(USER1) == 0);

        Authorization memory auth = Authorization({
            authorizer: USER1,
            authorized: address(rebalancer),
            isAuthorized: true,
            nonce: 0,
            deadline: block.timestamp + 3600
        });
        Signature memory sig = Signature({ v: 27, r: bytes32(uint256(3)), s: bytes32(uint256(4)) });

        // M-01 fix: enableWithSig MUST consume the live signature nonce even when already authorized
        vm.prank(USER1);
        rebalancer.enableWithSig(5, 1 hours, 25e6, auth, sig);
        assert(morpho.nonce(USER1) == 1);

        // Future unconsumed nonce (nonce = 2 > current 1) MUST revert instead of silently succeeding
        Authorization memory futureAuth = Authorization({
            authorizer: USER1,
            authorized: address(rebalancer),
            isAuthorized: true,
            nonce: 2,
            deadline: block.timestamp + 3600
        });
        vm.prank(USER1);
        vm.expectRevert();
        rebalancer.enableWithSig(5, 1 hours, 25e6, futureAuth, sig);

        // User revokes directly on Morpho -> attacker CANNOT replay the earlier calldata signature!
        vm.prank(USER1);
        morpho.setAuthorization(address(rebalancer), false);
        assert(!morpho.isAuthorized(USER1, address(rebalancer)));

        vm.prank(ATTACKER);
        vm.expectRevert();
        morpho.setAuthorizationWithSig(auth, sig);
        assert(!morpho.isAuthorized(USER1, address(rebalancer)));
    }

    function test_FeeRecipientSelfRejected_ReduceFeeBps_AndFeeFreeWithdrawOnlyEvacuation() public {
        // L-02: feeRecipient cannot be address(this)
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.InvalidFeeRecipient.selector);
        rebalancer.queueSetFeeRecipient(address(rebalancer));

        // L-02: WithdrawOnly evacuation is fee-free (even if maxFeeBps == 0 and periodFeeCap tiny)
        uint256 sharesA = _supplyAndEnable(USER2, paramsA, 1_000e6, 0, 0, 1);
        vm.prank(SENTINEL);
        rebalancer.disableMarketDeposits(idA);

        uint256 balBefore = usdc.balanceOf(address(rebalancer));
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER2,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 0,
                shares: sharesA,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(usdc.balanceOf(address(rebalancer)) == balBefore);
        assert(morpho.position(idA, USER2).supplyShares == 0);
        assert(morpho.position(idB, USER2).supplyShares > 0);
        assert(rebalancer.getUserConfig(USER2).periodStart == 0);

        // L-02: instant reduceFeeBps only decreases and cancels queued fee updates
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.FeeBpsNotLower.selector);
        rebalancer.reduceFeeBps(5);

        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.FeeBpsNotLower.selector);
        rebalancer.reduceFeeBps(10);

        vm.prank(OWNER);
        rebalancer.queueSetFeeBps(20);
        assert(rebalancer.hasPendingFeeBps());

        vm.prank(OWNER);
        rebalancer.reduceFeeBps(0);
        assert(rebalancer.feeBps() == 0);
        assert(!rebalancer.hasPendingFeeBps());
    }

    // -------------------------------------------------------------------------
    // 5. On-chain Risk Guardrails & Negative Security Checks
    // -------------------------------------------------------------------------

    function test_OnChainRiskGuardrails_RejectLowSupplyHighUtilAndBadRounding() public {
        _supplyAndEnable(USER1, paramsA, 10_000e6, 5, 0, 100e6);

        // Target TVL < 100k USDC ($50k + $10k = $60k < $100k)
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.TargetSupplyTooLow.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idSmall,
                assets: 10_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Target utilization > 95% ($970k / $1.01M = 96.04% > 95%)
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.TargetUtilizationTooHigh.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idHighUtil,
                assets: 10_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // Excessive rounding / share inflation loss in target market
        morpho.setForceMintSharesDivisor(idB, 2);
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.ExcessiveRoundingLoss.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 10_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
        morpho.setForceMintSharesDivisor(idB, 0);

        // Forced target supply revert rolls back withdraw & nonce
        uint256 sharesBefore = morpho.position(idA, USER1).supplyShares;
        morpho.setForceSupplyRevert(idB, true);
        vm.prank(KEEPER);
        vm.expectRevert();
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 10_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
        assert(morpho.position(idA, USER1).supplyShares == sharesBefore);
        assert(rebalancer.getUserConfig(USER1).nonce == 0);
    }

    function test_PreSupplyGuardrailsRejectSelfSatisfyingWhaleDeposits() public {
        // Seed a 100%-utilized distressed market ($1M supplied, $1M borrowed)
        MarketParams memory paramsFull = MarketParams(address(usdc), address(0xC099), address(0x0A99), IRM, 0.86e18);
        bytes32 idFull = morpho.createMarket(paramsFull);
        morpho.seedMarketState(idFull, 1_000_000e6, 1_000_000e6);

        vm.prank(OWNER);
        rebalancer.queueAddMarket(idFull);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(OWNER);
        rebalancer.executeAddMarket(idFull);

        // Whale with $200,000 USDC
        _supplyAndEnable(USER1, paramsA, 200_000e6, 5, 0, 500e6);

        // 1) Whale moves $60,000 into 100%-utilized $1M market:
        //    Post-supply utilization would drop to 94.34% <= 95%, but pre-supply is 100% -> MUST REVERT!
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.TargetUtilizationTooHigh.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idFull,
                assets: 60_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        // 2) Whale moves $100,000 into $50k small market:
        //    Post-supply TVL would rise to $150k >= $100k, but pre-supply is $50k -> MUST REVERT!
        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.TargetSupplyTooLow.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idSmall,
                assets: 100_000e6,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
    }

    function test_AllowsZeroIrmUsdcIdleMarketAndRejectsUninitializedMarket() public {
        // Uninitialized marketId must still revert with MarketNotInitialized
        vm.prank(OWNER);
        vm.expectRevert(MorfaRebalancer.MarketNotInitialized.selector);
        rebalancer.queueAddMarket(keccak256("NON_EXISTENT_MARKET"));

        // Canonical zero-IRM Morpho Blue USDC Idle Market (collateral=0, oracle=0, irm=0, lltv=0)
        MarketParams memory paramsIdle = MarketParams(address(usdc), address(0), address(0), address(0), 0);
        bytes32 idIdle = morpho.createMarket(paramsIdle);
        morpho.seedMarketState(idIdle, 1_000_000e6, 0);

        vm.prank(OWNER);
        rebalancer.queueAddMarket(idIdle);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(OWNER);
        rebalancer.executeAddMarket(idIdle);
        assert(rebalancer.isActiveMarket(idIdle));

        // Can rebalance into and out of the zero-IRM USDC idle market
        uint256 shares = _supplyAndEnable(USER1, paramsA, 5_000e6, 5, 0, 50e6);
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idA, idIdle, 0, shares, 1, 1, 0, uint64(block.timestamp + 300))
        );
        uint256 idleShares = morpho.position(idIdle, USER1).supplyShares;
        assert(idleShares > 0);

        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idIdle, idB, 0, idleShares, 1, 1, 1, uint64(block.timestamp + 300))
        );
        assert(morpho.position(idIdle, USER1).supplyShares == 0);
        assert(morpho.position(idB, USER1).supplyShares > 0);
    }

    function test_WithdrawOnlyEvacuationBypassesCooldownAndRefreshesLastRebalanceAt() public {
        // User configures a 7-day cooldown
        _supplyAndEnable(USER1, paramsA, 5_000e6, 5, 7 days, 50e6);

        // Normal rebalance A -> B sets lastRebalanceAt = T0
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idA, idB, 5_000e6, 0, 1, 1, 0, uint64(block.timestamp + 300))
        );
        uint256 sharesB = morpho.position(idB, USER1).supplyShares;
        assert(sharesB > 0);

        // 60 seconds later (deep inside 7-day cooldown), Sentinel disables deposits on Market B
        vm.warp(block.timestamp + 60);
        vm.prank(SENTINEL);
        rebalancer.disableMarketDeposits(idB);

        // Emergency evacuation B -> A MUST succeed immediately (fee-free, bypassing 7d cooldown)
        uint256 balBefore = usdc.balanceOf(address(rebalancer));
        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idB, idA, 0, sharesB, 1, 1, 1, uint64(block.timestamp + 300))
        );
        assert(usdc.balanceOf(address(rebalancer)) == balBefore);
        assert(morpho.position(idB, USER1).supplyShares == 0);
        assert(morpho.position(idA, USER1).supplyShares > 0);
        assert(rebalancer.getUserConfig(USER1).lastRebalanceAt == uint48(block.timestamp));

        // Activate C and verify normal paid rebalance A -> C is STILL blocked by 7d cooldown!
        vm.prank(OWNER);
        rebalancer.queueAddMarket(idC);
        vm.warp(block.timestamp + 48 hours); // 2 days < 7 days cooldown
        vm.prank(OWNER);
        rebalancer.executeAddMarket(idC);

        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.CooldownActive.selector);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams(USER1, idA, idC, 1_000e6, 0, 1, 1, 2, uint64(block.timestamp + 300))
        );
    }

    function test_UnauthorizedCallersAndRevokedAuthRejected() public {
        _supplyAndEnable(USER1, paramsA, 1_000e6, 5, 0, 50e6);

        MorfaRebalancer.RebalanceParams memory req = MorfaRebalancer.RebalanceParams({
            user: USER1,
            fromMarketId: idA,
            toMarketId: idB,
            assets: 1_000e6,
            shares: 0,
            minSharesOut: 1,
            expectedVersion: 1,
            expectedNonce: 0,
            deadline: uint64(block.timestamp + 300)
        });

        // Non-keeper cannot call rebalance or executeBatchItem
        bytes32 keeperRole = rebalancer.KEEPER_ROLE();
        vm.prank(ATTACKER);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector,
                ATTACKER,
                keeperRole
            )
        );
        rebalancer.rebalance(req);

        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.OnlySelf.selector);
        rebalancer.executeBatchItem(req);

        // User revokes authorization directly in Morpho -> rebalance rejected
        vm.prank(USER1);
        morpho.setAuthorization(address(rebalancer), false);

        vm.prank(KEEPER);
        vm.expectRevert(MorfaRebalancer.MorphoNotAuthorized.selector);
        rebalancer.rebalance(req);
    }

    // -------------------------------------------------------------------------
    // 6. Resilient Batching (1 failure does not revert other users)
    // -------------------------------------------------------------------------

    function test_RebalanceBatch_IsolatesPerUserFailure() public {
        uint256 s1 = _supplyAndEnable(USER1, paramsA, 1_000e6, 5, 0, 50e6);
        uint256 s2 = _supplyAndEnable(USER2, paramsA, 1_000e6, 5, 0, 50e6);
        uint256 s3 = _supplyAndEnable(USER3, paramsA, 1_000e6, 5, 0, 50e6);

        // USER2 revokes Morpho auth before batch executes
        vm.prank(USER2);
        morpho.setAuthorization(address(rebalancer), false);

        MorfaRebalancer.RebalanceParams[] memory batch = new MorfaRebalancer.RebalanceParams[](3);
        batch[0] = MorfaRebalancer.RebalanceParams(USER1, idA, idB, 0, s1, 1, 1, 0, uint64(block.timestamp + 300));
        batch[1] = MorfaRebalancer.RebalanceParams(USER2, idA, idB, 0, s2, 1, 1, 0, uint64(block.timestamp + 300));
        batch[2] = MorfaRebalancer.RebalanceParams(USER3, idA, idB, 0, s3, 1, 1, 0, uint64(block.timestamp + 300));

        vm.prank(KEEPER);
        (uint256 succeeded, uint256 failed) = rebalancer.rebalanceBatch(batch);

        assert(succeeded == 2);
        assert(failed == 1);
        assert(morpho.position(idA, USER1).supplyShares == 0);
        assert(morpho.position(idB, USER1).supplyShares > 0);
        assert(morpho.position(idA, USER2).supplyShares == s2); // completely untouched!
        assert(morpho.position(idB, USER2).supplyShares == 0);
        assert(rebalancer.getUserConfig(USER2).nonce == 0);
        assert(morpho.position(idA, USER3).supplyShares == 0);
        assert(morpho.position(idB, USER3).supplyShares > 0);
    }

    // -------------------------------------------------------------------------
    // 7. Fuzz Tests
    // -------------------------------------------------------------------------

    function testFuzz_RebalanceFeeAndZeroDust(uint96 rawAmount, uint16 rawFeeBps) public {
        uint256 amount = 100e6 + (uint256(rawAmount) % 250_000e6); // 100 to 250,100 USDC
        uint16 feeBpsTest = rawFeeBps % 101; // 0 to 100 bps

        if (feeBpsTest != rebalancer.feeBps()) {
            vm.prank(OWNER);
            rebalancer.queueSetFeeBps(feeBpsTest);
            vm.warp(block.timestamp + 48 hours);
            vm.prank(OWNER);
            rebalancer.executeSetFeeBps();
        }

        uint256 shares = _supplyAndEnable(USER1, paramsA, amount, 100, 0, 50_000e6);
        uint256 balBefore = usdc.balanceOf(address(rebalancer));

        vm.prank(KEEPER);
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: idB,
                assets: 0,
                shares: shares,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );

        assert(morpho.position(idA, USER1).supplyShares == 0);
        assert(morpho.position(idB, USER1).supplyShares > 0);

        uint256 collected = usdc.balanceOf(address(rebalancer)) - balBefore;
        // Withdrawn may be `amount` or `amount - 1` due to virtual share rounding
        assert(collected <= (amount * uint256(feeBpsTest)) / 10_000);

        if (collected > 0) {
            uint256 recipBefore = usdc.balanceOf(FEE_RECIPIENT);
            vm.prank(FEE_RECIPIENT);
            rebalancer.claimFees();
            assert(usdc.balanceOf(FEE_RECIPIENT) - recipBefore == collected);
            assert(usdc.balanceOf(address(rebalancer)) == 0);
        }
    }

    function testFuzz_TargetUtilizationBoundary(uint32 rawUtilBps, uint64 rawMoveUsdc) public {
        // Test pre-supply utilization across 80.00% .. 99.99% on a $1,000,000 supply target market
        // with varying deposit sizes up to $200,000 (proving large deposits cannot dilute >95% util)
        uint256 utilBps = 8_000 + (uint256(rawUtilBps) % 2_000);
        uint128 targetSupply = 1_000_000e6;
        uint128 targetBorrow = uint128((uint256(targetSupply) * utilBps) / 10_000);

        MarketParams memory dynParams = MarketParams(address(usdc), address(0xD00D), address(0x0D0D), IRM, 0.915e18);
        bytes32 dynId = morpho.createMarket(dynParams);
        morpho.seedMarketState(dynId, targetSupply, targetBorrow);

        vm.prank(OWNER);
        rebalancer.queueAddMarket(dynId);
        vm.warp(block.timestamp + 48 hours);
        vm.prank(OWNER);
        rebalancer.executeAddMarket(dynId);

        uint256 moveAmount = 1_000e6 + (uint256(rawMoveUsdc) % 200_000e6);
        _supplyAndEnable(USER1, paramsA, moveAmount, 5, 0, 500e6);

        bool shouldPass = uint256(targetBorrow) * 1e18 <= uint256(targetSupply) * 0.95e18;

        vm.prank(KEEPER);
        if (!shouldPass) {
            vm.expectRevert(MorfaRebalancer.TargetUtilizationTooHigh.selector);
        }
        rebalancer.rebalance(
            MorfaRebalancer.RebalanceParams({
                user: USER1,
                fromMarketId: idA,
                toMarketId: dynId,
                assets: moveAmount,
                shares: 0,
                minSharesOut: 1,
                expectedVersion: 1,
                expectedNonce: 0,
                deadline: uint64(block.timestamp + 300)
            })
        );
    }
}
