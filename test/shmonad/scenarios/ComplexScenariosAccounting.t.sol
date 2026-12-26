// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { FixedPointMathLib as Math } from "@solady/utils/FixedPointMathLib.sol";

import { IMonadStaking } from "src/shmonad/interfaces/IMonadStaking.sol";
import { MONAD_EPOCH_LENGTH, TARGET_FLOAT, SCALE, RAY, MIN_VALIDATOR_DEPOSIT, UNKNOWN_VAL_ID } from "src/shmonad/Constants.sol";

import { ComplexScenariosBase, MaliciousCoinbaseReentrantDeposit } from "./ComplexScenariosBase.sol";

contract ComplexScenariosAccounting is ComplexScenariosBase {
    using Math for uint256;

    function setUp() public override {
        _determineTestMode();
        if (!useLocalMode) vm.skip(true);
        super.setUp();
    }

    function test_ShMonad_processCoinbaseByAuth_reentrancyBlocked() public {
        address attacker = makeAddr("reentryAttacker");
        uint256 depositAmount = 1 ether;
        MaliciousCoinbaseReentrantDeposit coinbase =
            new MaliciousCoinbaseReentrantDeposit(address(scenarioShMonad), 123_456, attacker, depositAmount);

        vm.deal(address(this), depositAmount);
        (bool funded,) = address(coinbase).call{ value: depositAmount }("");
        assertTrue(funded, "funding coinbase should succeed");

        vm.prank(deployer);
        scenarioShMonad.processCoinbaseByAuth(address(coinbase));

        assertTrue(coinbase.reentryBlocked(), "reentry should be blocked");
        bytes memory revertData = coinbase.lastRevertData();
        assertGe(revertData.length, 4, "missing revert selector");

        bytes4 selector;
        assembly ("memory-safe") {
            selector := mload(add(revertData, 0x20))
        }

        assertEq(selector, REENTRANCY_SELECTOR, "unexpected revert");
    }

    function test_ShMonad_NormalOps() public {
        if (!useLocalMode) vm.skip(true);

        uint256 deposit0 = 10_000 ether;
        uint256 deposit1 = 5000 ether;
        uint256 deposit2 = 20_000 ether;
        uint256 initialTotalAssets = scenarioShMonad.totalAssets();

        _deposit(users[0], deposit0);
        _deposit(users[1], deposit1);
        _deposit(users[2], deposit2);

        uint256 targetLiquidityPending = scenarioShMonad.getTargetLiquidity();
        uint256 poolLiquidityPending = scenarioShMonad.getCurrentLiquidity();

        _advanceEpoch(false);

        uint256 depositTotal = deposit0 + deposit1 + deposit2;
        uint256 targetLiquidity = scenarioShMonad.getTargetLiquidity();
        uint256 poolLiquidity = scenarioShMonad.getCurrentLiquidity();
        uint256 expectedDelta = (depositTotal * TARGET_FLOAT) / SCALE;
        uint256 targetDelta = targetLiquidity - targetLiquidityPending;
        uint256 targetTolerance = expectedDelta / 10_000;
        if (targetTolerance < 1e16) targetTolerance = 1e16;
        assertApproxEqAbs(
            targetDelta,
            expectedDelta,
            targetTolerance,
            "target liquidity delta should track deposits after crank"
        );
        assertEq(poolLiquidityPending, baselinePoolLiquidity, "pool should not adjust prior to crank");
        assertEq(poolLiquidity, targetLiquidity, "pool liquidity should equal target when utilization is zero post-crank");
        uint256 totalAssetsAfterDeposits = scenarioShMonad.totalAssets();
        assertEq(
            totalAssetsAfterDeposits,
            initialTotalAssets + deposit0 + deposit1 + deposit2,
            "total assets should reflect deposits"
        );

        uint256 totalAssetsBeforeBoost = scenarioShMonad.totalAssets();
        uint120[3] memory validatorRewardsBefore;
        for (uint256 i = 0; i < 3; i++) {
            uint64 valIdLoop = uint64(scenarioShMonad.getValidatorIdForCoinbase(validatorCoinbases[i]));
            (,, validatorRewardsBefore[i],) = scenarioShMonad.getValidatorRewards(valIdLoop);
        }
        (,, uint120 unknownRewardsBefore, uint120 unknownEarnedBefore) = scenarioShMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        uint256 contractBalanceBeforeBoost = address(scenarioShMonad).balance;

        _sendValidatorRewards(0, 3 ether, users[0]);
        _sendValidatorRewards(1, 1 ether, users[1]);
        _sendValidatorRewards(2, 2 ether, users[2]);

        uint256 contractBalanceAfterBoost = address(scenarioShMonad).balance;
        uint256 boostTotal = 3 ether + 1 ether + 2 ether;
        assertEq(
            contractBalanceAfterBoost - contractBalanceBeforeBoost,
            boostTotal,
            "contract balance should receive boosted amount"
        );
        uint256 deferredRewardsDelta;
        for (uint256 i = 0; i < 3; i++) {
            uint64 valIdLoop = uint64(scenarioShMonad.getValidatorIdForCoinbase(validatorCoinbases[i]));
            (,, uint120 rewardsAfter,) = scenarioShMonad.getValidatorRewards(valIdLoop);
            deferredRewardsDelta += uint256(rewardsAfter - validatorRewardsBefore[i]);
        }
        (,, uint120 unknownRewardsAfter, uint120 unknownEarnedAfter) = scenarioShMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        uint256 realizedBoostNow =
            uint256(unknownRewardsAfter - unknownRewardsBefore) + uint256(unknownEarnedAfter - unknownEarnedBefore);
        uint256 totalAssetsAfterBoost = scenarioShMonad.exposeTotalAssets({treatAsWithdrawal: true});
        assertEq(
            totalAssetsAfterBoost,
            totalAssetsBeforeBoost + realizedBoostNow,
            "total assets should only recognize the instantly realized portion of boosts"
        );

        _advanceEpochs(10);
        uint256 totalAssetsAfterBoostEpochs = scenarioShMonad.exposeTotalAssets({treatAsWithdrawal: true});
        (, , , , uint16 boostCommissionBps,) = scenarioShMonad.getAdminValues();
        uint256 fee0 = (3 ether) * VALIDATOR_FEE_RATE / SCALE;
        uint256 fee1 = (1 ether) * VALIDATOR_FEE_RATE / SCALE;
        uint256 fee2 = (2 ether) * VALIDATOR_FEE_RATE / SCALE;
        uint256 com0 = fee0 * boostCommissionBps / 10_000;
        uint256 com1 = fee1 * boostCommissionBps / 10_000;
        uint256 com2 = fee2 * boostCommissionBps / 10_000;
        uint256 expectedProtocolRevenue = (fee0 + fee1 + fee2) - (com0 + com1 + com2);
        assertEq(
            totalAssetsAfterBoostEpochs,
            totalAssetsBeforeBoost + realizedBoostNow + expectedProtocolRevenue,
            "epochs should realize deferred validator payouts"
        );

        uint256 holderShares = scenarioShMonad.balanceOf(users[2]);
        uint256 totalSupply = scenarioShMonad.totalSupply();
        uint256 cappedRedeem = totalSupply * 2 / 1000;
        if (holderShares > cappedRedeem) holderShares = cappedRedeem;
        uint256 assetsBeforeFee = scenarioShMonad.convertToAssets(holderShares);
        uint256 previewAfterFee = scenarioShMonad.previewRedeem(holderShares);
        assertLt(previewAfterFee, assetsBeforeFee, "withdraw previews must include fee");
        uint256 user2BalanceBefore = users[2].balance;
        vm.prank(users[2]);
        scenarioShMonad.redeem(holderShares, users[2], users[2]);
        uint256 redeemedNet = users[2].balance - user2BalanceBefore;
        assertEq(redeemedNet, previewAfterFee, "redeem should deliver preview amount");

        uint256 targetNet = 1000 ether;
        totalSupply = scenarioShMonad.totalSupply();
        cappedRedeem = totalSupply * 2 / 1000;
        if (targetNet > cappedRedeem) targetNet = cappedRedeem;

        uint256 mintedShares = _deposit(users[3], 2000 ether);
        uint256 previewShares = scenarioShMonad.previewWithdraw(targetNet);
        require(mintedShares >= previewShares, "deposit must cover withdrawal preview");

        _advanceEpoch(false);

        uint256 grossAssets = scenarioShMonad.convertToAssets(previewShares);
        uint256 netFee = scenarioShMonad.quoteFeeFromGrossAssetsNoLiquidityLimit(grossAssets);
        uint256 netAssets = grossAssets - netFee;

        uint256 poolLiquidityBefore = scenarioShMonad.getCurrentLiquidity();
        uint256 balanceBefore = users[3].balance;

        vm.prank(users[3]);
        scenarioShMonad.withdraw(targetNet, users[3], users[3]);
        assertEq(users[3].balance - balanceBefore, targetNet, "net withdrawal should equal requested assets");

        _advanceEpoch(false);

        uint256 poolLiquidityAfter = scenarioShMonad.getCurrentLiquidity();
        uint256 poolDelta = poolLiquidityBefore - poolLiquidityAfter;
        assertApproxEqAbs(poolDelta, netAssets, netAssets * 2 / 100, "pool liquidity should drop by net withdrawn amount");
    }

    function test_ShMonad_BlackSwanDeposit() public {
        if (!useLocalMode) vm.skip(true);

        _advanceEpoch(false);

        _deposit(users[0], 2000 ether);
        _deposit(users[1], 2000 ether);

        _advanceEpoch(false);
        _sendValidatorRewards(0, 0.5 ether, users[0]);

        _advanceEpoch(false);
        _advanceEpoch(false);

        uint256 assetsBefore = scenarioShMonad.totalAssets();
        (, uint128 globalRevenueBefore) = scenarioShMonad.exposeGlobalRevenueCurrent();

        uint256 massiveDeposit = 200_000 ether;
        _deposit(users[2], massiveDeposit);

        _advanceEpoch(false);
        _advanceEpoch(false);
        _advanceEpoch(false);

        uint256 targetAfter = scenarioShMonad.getTargetLiquidity();
        uint256 poolAfter = scenarioShMonad.getCurrentLiquidity();
        uint256 assetsAfter = scenarioShMonad.totalAssets();
        (, uint128 globalRevenueAfter) = scenarioShMonad.exposeGlobalRevenueCurrent();
        uint256 expectedTargetAfter = (assetsAfter * TARGET_FLOAT) / SCALE;

        assertApproxEqAbs(
            targetAfter,
            expectedTargetAfter,
            1e15,
            "target liquidity should increase at configured ratio"
        );
        assertEq(poolAfter, targetAfter, "pool should mirror target when unused");

        uint256 realizedRevenue = uint256(globalRevenueAfter) - uint256(globalRevenueBefore);
        uint256 actualAssetDelta = assetsAfter - assetsBefore;
        uint256 expectedAssetDelta = massiveDeposit + realizedRevenue;

        emit log_named_uint("realizedRevenue", realizedRevenue);
        emit log_named_uint("actualAssetDelta", actualAssetDelta);
        emit log_named_uint("expectedAssetDelta", expectedAssetDelta);

        assertApproxEqAbs(
            actualAssetDelta,
            expectedAssetDelta,
            1e17,
            "total assets should move by deposit plus realized revenue"
        );
    }

    function test_ShMonad_FeeBoundsAcrossUtilization() public {
        _deposit(users[0], 40_000 ether);
        _advanceEpoch(false);

        uint256 pool = scenarioShMonad.getCurrentLiquidity();
        require(pool >= baselinePoolLiquidity, "pool should not shrink below baseline");

        uint256 poolDelta = pool - baselinePoolLiquidity;
        require(poolDelta > 0, "pool delta should be positive");

        uint256 netLow = poolDelta / 10;
        if (netLow == 0) netLow = poolDelta;

        uint256 maxNetUser0 = scenarioShMonad.maxWithdraw(users[0]);
        if (netLow > maxNetUser0) netLow = maxNetUser0;

        require(netLow > 0, "withdraw sample must be positive");
        uint256 sharesLow = scenarioShMonad.previewWithdraw(netLow);
        uint256 grossLow = scenarioShMonad.convertToAssets(sharesLow);
        vm.prank(users[0]);
        uint256 sharesBurnedLow = scenarioShMonad.withdraw(netLow, users[0], users[0]);
        assertEq(sharesBurnedLow, sharesLow, "withdraw should burn the previewed shares");

        uint256 feeLow = grossLow - netLow;
        uint256 feeLowBps = feeLow * 10_000 / grossLow;

        (, uint256 yInterceptRayOut) = scenarioShMonad.getFeeCurveParams();
        uint256 baseBpsFloor = yInterceptRayOut.mulDiv(10_000, RAY);
        assertGe(feeLowBps, baseBpsFloor, "fee should be at least the base rate at low util");

        _deposit(users[1], 60_000 ether);
        _advanceEpoch(false);
        uint256 maxNetUser1 = scenarioShMonad.maxWithdraw(users[1]);
        require(maxNetUser1 > 0, "max withdraw should be positive");
        uint256 netHigh = (maxNetUser1 * 95) / 100;
        if (netHigh == 0) netHigh = maxNetUser1;
        uint256 sharesHigh = scenarioShMonad.previewWithdraw(netHigh);
        uint256 grossHigh = scenarioShMonad.convertToAssets(sharesHigh);
        vm.prank(users[1]);
        uint256 sharesBurnedHigh = scenarioShMonad.withdraw(netHigh, users[1], users[1]);
        assertEq(sharesBurnedHigh, sharesHigh, "withdraw should burn the previewed shares");
        uint256 feeHigh = grossHigh - netHigh;
        uint256 feeHighBps = feeHigh * 10_000 / grossHigh;

        assertGe(feeHighBps, feeLowBps, "fee should not decline as util increases");
    }

    function test_ShMonad_FeeMonotonicWithUtilization() public {
        _deposit(users[0], 20_000 ether);
        _advanceEpoch(false);

        uint256 poolBefore = scenarioShMonad.getCurrentLiquidity();
        uint256 feeBpsStart = _feeBpsFromGross(poolBefore / 10);

        uint256 cappedWithdraw = scenarioShMonad.totalSupply() * 2 / 1000;
        uint256 sharesHalf = scenarioShMonad.balanceOf(users[0]) / 2;
        if (sharesHalf > cappedWithdraw) sharesHalf = cappedWithdraw;
        uint256 previewNet = scenarioShMonad.previewRedeem(sharesHalf);
        uint256 userBalanceBefore = users[0].balance;
        vm.prank(users[0]);
        scenarioShMonad.redeem(sharesHalf, users[0], users[0]);
        uint256 netRedeemed = users[0].balance - userBalanceBefore;
        assertEq(netRedeemed, previewNet, "redeem should deliver preview amount");

        uint256 poolAfter = scenarioShMonad.getCurrentLiquidity();
        require(poolAfter > 0, "pool should remain funded");
        uint256 feeBpsAfter = _feeBpsFromGross(poolAfter / 10);
        assertGe(feeBpsAfter, feeBpsStart, "fee should not decrease when utilization rises");
    }

    function test_ShMonad_FeeContinuityAroundFiftyPercent() public {
        _deposit(users[0], 100_000 ether);
        _advanceEpoch(false);
        uint256 pool = scenarioShMonad.getCurrentLiquidity();
        require(pool >= baselinePoolLiquidity, "pool should not shrink below baseline");
        uint256 poolDelta = pool - baselinePoolLiquidity;
        require(poolDelta > 0, "pool delta should be positive");

        uint256 halfPool = poolDelta / 2;
        uint256 buffer = halfPool / 100;
        if (buffer < 1 ether) buffer = 1 ether;
        if (buffer > halfPool) buffer = halfPool;

        uint256 netBelow = halfPool > buffer ? halfPool - buffer : halfPool;
        uint256 sharesBelow = scenarioShMonad.previewWithdraw(netBelow);
        uint256 grossBelow = scenarioShMonad.convertToAssets(sharesBelow);
        uint256 snapshotId = vm.snapshotState();
        vm.prank(users[0]);
        scenarioShMonad.withdraw(netBelow, users[0], users[0]);
        uint256 feeBelow = grossBelow - netBelow;
        uint256 feeBelowBps = feeBelow * 10_000 / grossBelow;

        bool reverted = vm.revertToState(snapshotId);
        require(reverted, "snapshot revert failed");

        uint256 netAbove = halfPool + buffer;
        uint256 maxNet = scenarioShMonad.maxWithdraw(users[0]);
        require(maxNet > 0, "max withdraw should be positive");
        if (netAbove > maxNet) netAbove = maxNet;
        if (netBelow > maxNet) netBelow = maxNet;
        if (netBelow >= netAbove) {
            netBelow = netAbove > buffer ? netAbove - buffer : (netAbove > 1 ? netAbove - 1 : 0);
        }
        require(netBelow > 0 && netAbove > netBelow, "withdraw samples must be positive");
        uint256 sharesAbove = scenarioShMonad.previewWithdraw(netAbove);
        uint256 grossAbove = scenarioShMonad.convertToAssets(sharesAbove);
        vm.prank(users[0]);
        scenarioShMonad.withdraw(netAbove, users[0], users[0]);
        uint256 feeAbove = grossAbove - netAbove;
        uint256 feeAboveBps = feeAbove * 10_000 / grossAbove;

        uint256 delta = feeAboveBps > feeBelowBps ? feeAboveBps - feeBelowBps : feeBelowBps - feeAboveBps;
        assertLe(delta, 15, "fee should be continuous across 50% util");
    }

    function test_ShMonad_FlatMaxFeeWhenTargetZero() public {
        _deposit(users[0], 10_000 ether);
        _advanceEpoch(false);
        uint256 pool = scenarioShMonad.getCurrentLiquidity();
        require(pool > 0, "pool should be funded");
        uint256 netSample = (scenarioShMonad.maxWithdraw(users[0]) * 99) / 100;
        uint256 sharesBaseline = scenarioShMonad.previewWithdraw(netSample);
        uint256 grossBaseline = scenarioShMonad.convertToAssets(sharesBaseline);
        uint256 snapshotId = vm.snapshotState();
        vm.prank(users[0]);
        scenarioShMonad.withdraw(netSample, users[0], users[0]);
        uint256 feeBaseline = grossBaseline - netSample;
        uint256 feeBaselineBps = feeBaseline * 10_000 / grossBaseline;

        bool reverted = vm.revertToState(snapshotId);
        require(reverted, "snapshot revert failed");

        vm.prank(deployer);
        scenarioShMonad.setPoolTargetLiquidityPercentage(0);
        uint256 maxNetAfterToggle = scenarioShMonad.maxWithdraw(users[0]);
        if (netSample > maxNetAfterToggle) netSample = maxNetAfterToggle;
        uint256 sharesMax = scenarioShMonad.previewWithdraw(netSample);
        uint256 grossMax = scenarioShMonad.convertToAssets(sharesMax);
        vm.prank(users[0]);
        scenarioShMonad.withdraw(netSample, users[0], users[0]);
        uint256 feeMax = grossMax - netSample;
        uint256 feeMaxBps = feeMax * 10_000 / grossMax;

        assertGe(feeMaxBps, feeBaselineBps, "flat max fee should be higher when target is zero");
    }

    function test_ShMonad_crank_AtomicFloatOutgrowsEquity() public {
        if (!useLocalMode) return;

        uint256 depositAmount = 50_000 ether;
        vm.prank(deployer);
        scenarioShMonad.setPoolTargetLiquidityPercentage(2e16);
        _deposit(users[0], depositAmount);

        _advanceEpoch(false);
        _advanceEpoch(false);

        uint256 expectedWithdrawAmount = depositAmount * 2 / 100;

        uint256 withdrawAmount = scenarioShMonad.maxWithdraw(users[0]);
        assertApproxEqRel(
            withdrawAmount,
            expectedWithdrawAmount,
            1e16,
            "User's max withdraw should approximate 2% of deposit"
        );
        _withdraw(users[0], withdrawAmount);

        _advanceEpoch(false);
        _advanceEpoch(false);

        uint256 userShares = scenarioShMonad.balanceOf(users[0]);

        vm.prank(users[0]);
        scenarioShMonad.requestUnstake(userShares);

        vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
        stakingMock.harnessSyscallOnEpochChange(false);

        bool crankComplete = scenarioShMonad.crank();
        assertTrue(crankComplete, "crank should complete when atomic float exceeds equity");
    }

    function test_ShMonad_AccountingConservation() public {
        if (!useLocalMode) vm.skip(true);

        uint256 totalAssetsBefore = scenarioShMonad.totalAssets();

        _deposit(users[0], 12_000 ether);
        _deposit(users[1], 5000 ether);
        _advanceEpoch(false);
        assertEq(
            scenarioShMonad.totalAssets(), totalAssetsBefore + 17_000 ether, "deposits should increase total assets"
        );

        _advanceEpoch(false);
        assertEq(
            scenarioShMonad.totalAssets(),
            totalAssetsBefore + 17_000 ether,
            "no-change epoch should leave assets untouched"
        );

        uint256 boostAmount = 0.75 ether;
        uint64 valIdConservation = uint64(scenarioShMonad.getValidatorIdForCoinbase(validatorCoinbases[0]));
        (,, uint120 rewardsBefore,) = scenarioShMonad.getValidatorRewards(valIdConservation);
        (,, uint120 unknownRewardsBefore, uint120 unknownEarnedBeforeRaw) = scenarioShMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 globalEarnedBeforeRaw) = scenarioShMonad.getGlobalRevenue(0);
        uint256 unknownEarnedBefore = uint256(unknownEarnedBeforeRaw);
        uint256 contractBalanceBeforeBoost = address(scenarioShMonad).balance;
        _sendValidatorRewards(0, boostAmount, users[0]);
        uint256 contractBalanceAfterBoost = address(scenarioShMonad).balance;
        assertEq(
            contractBalanceAfterBoost - contractBalanceBeforeBoost, boostAmount, "boost should fund contract balance"
        );
        (,, uint120 rewardsAfter,) = scenarioShMonad.getValidatorRewards(valIdConservation);
        uint256 validatorPayoutDelta = uint256(rewardsAfter) - uint256(rewardsBefore);
        (,, uint120 unknownRewardsAfter, uint120 unknownEarnedAfterRaw) = scenarioShMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 globalEarnedAfterRaw) = scenarioShMonad.getGlobalRevenue(0);
        uint256 unknownEarnedAfter = uint256(unknownEarnedAfterRaw);
        uint256 unknownRewardsDelta = uint256(unknownRewardsAfter) - uint256(unknownRewardsBefore);
        uint256 untrackedRevenueDelta = unknownEarnedAfter - unknownEarnedBefore;
        uint256 globalEarnedDelta = uint256(globalEarnedAfterRaw) - uint256(globalEarnedBeforeRaw);
        assertEq(
            validatorPayoutDelta + unknownRewardsDelta + untrackedRevenueDelta + globalEarnedDelta,
            boostAmount,
            "boost should split between validator payouts and global revenue"
        );
        uint256 totalAssetsAfterBoost = scenarioShMonad.exposeTotalAssets({treatAsWithdrawal: true});
        assertEq(
            totalAssetsAfterBoost,
            totalAssetsBefore + 17_000 ether + unknownRewardsDelta + untrackedRevenueDelta,
            "boost should only realize the portion not gated as earned revenue"
        );

        uint256 redeemCap = scenarioShMonad.totalSupply() * 2 / 1000;
        uint256 sharesToRedeem = scenarioShMonad.balanceOf(users[0]) / 8;
        if (sharesToRedeem > redeemCap) sharesToRedeem = redeemCap;
        uint256 expectedRedeemNet = scenarioShMonad.previewRedeem(sharesToRedeem);
        uint256 userBalanceBefore = users[0].balance;
        vm.prank(users[0]);
        scenarioShMonad.redeem(sharesToRedeem, users[0], users[0]);
        uint256 redeemedNet = users[0].balance - userBalanceBefore;
        assertEq(redeemedNet, expectedRedeemNet, "redeem should match preview");

        uint256 assetsAfterRedeem = scenarioShMonad.exposeTotalAssets({treatAsWithdrawal: true});
        assertLe(assetsAfterRedeem, totalAssetsBefore + 17_000 ether, "redeem should not increase total assets");

        _advanceEpochs(2);
        uint256 assetsAfterEpochs = scenarioShMonad.exposeTotalAssets({treatAsWithdrawal: true});
        if (validatorPayoutDelta > 0) {
            assertGt(assetsAfterEpochs, assetsAfterRedeem, "epochs should realize previously gated boosts");
        } else {
            assertEq(
                assetsAfterEpochs,
                assetsAfterRedeem,
                "epochs should not change total assets when no validator payout was deferred"
            );
        }
    }

    function test_ShMonad_ValidatorRewardsRespectMinPayout() public {
        if (!useLocalMode) vm.skip(true);

        address coinbase = validatorCoinbases[0];
        uint64 valId = validatorIds[0];

        uint256 activeStakeTopUp = stakingMock.ACTIVE_VALIDATOR_STAKE();
        vm.deal(coinbase, activeStakeTopUp);
        vm.prank(coinbase);
        stakingMock.delegate{ value: activeStakeTopUp }(valId);
        _advanceEpochs(3);

        uint256 subFloorGross = MIN_VALIDATOR_DEPOSIT;
        _sendValidatorRewards(0, subFloorGross, users[0]);

        (,, uint120 pendingSubFloorBefore,) = scenarioShMonad.getValidatorRewards(valId);
        assertGt(pendingSubFloorBefore, 0, "reward queued");
        assertLt(pendingSubFloorBefore, MIN_VALIDATOR_DEPOSIT, "net reward sits below payout floor");

        _advanceEpoch(false);

        (,, uint120 pendingSubFloorAfter,) = scenarioShMonad.getValidatorRewards(valId);
        assertEq(pendingSubFloorAfter, pendingSubFloorBefore, "sub-threshold reward remains queued");

        (, , , , uint16 boostCommissionBps,) = scenarioShMonad.getAdminValues();
        uint256 netFactor = SCALE - VALIDATOR_FEE_RATE - (VALIDATOR_FEE_RATE * boostCommissionBps) / 10_000;
        require(netFactor > 0, "net factor must be positive");
        uint256 grossForMinPayout = Math.mulDiv(MIN_VALIDATOR_DEPOSIT, SCALE, netFactor) + 1;

        _sendValidatorRewards(0, grossForMinPayout, users[1]);

        (,, uint120 pendingBeforePayout,) = scenarioShMonad.getValidatorRewards(valId);
        uint256 expectedPayout = uint256(pendingBeforePayout);
        assertGe(expectedPayout, MIN_VALIDATOR_DEPOSIT, "combined rewards cross the payout floor");

        vm.expectCall(
            PRECOMPILE,
            expectedPayout,
            abi.encodeWithSelector(IMonadStaking.externalReward.selector, valId)
        );
        _advanceEpoch(false);

        (,, uint120 pendingAfterPayout,) = scenarioShMonad.getValidatorRewards(valId);
        assertEq(pendingAfterPayout, 0, "payout clears validator rewards");
    }
}
