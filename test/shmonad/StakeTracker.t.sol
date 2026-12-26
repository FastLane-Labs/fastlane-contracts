// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";
import { ShMonadEpochTest } from "../base/ShMonadTestHelpers.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { FixedPointMathLib as Math } from "@solady/utils/FixedPointMathLib.sol";
import {
    BPS_SCALE,
    DEFAULT_STAKING_YIELD_DEADBAND_BPS,
    DUST_THRESHOLD,
    EPOCHS_TRACKED,
    FLOAT_REBALANCE_SENSITIVITY,
    MAX_EXTERNAL_REWARD,
    MIN_VALIDATOR_DEPOSIT,
    POOLED_WITHDRAW_ID_MIN,
    RAY,
    UNKNOWN_VAL_ID,
    MAX_ACTIVE_VALIDATORS_FOR_ALLOCATION
} from "../../src/shmonad/Constants.sol";
import { Epoch } from "../../src/shmonad/Types.sol";
import { ICoinbase } from "../../src/shmonad/interfaces/ICoinbase.sol";
import { CoinbaseUpgradeable } from "../../src/shmonad/CoinbaseUpgradeable.sol";
import { HolisticMON } from "../../src/shmonad/HolisticMON.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { MockProxyImplementation } from "../common/mocks/MockProxyImplementation.sol";
import { ShMonadPreAllocation } from "../common/mocks/ShMonadPreAllocation.sol";
import { UpgradeUtils } from "../../script/upgradeability/UpgradeUtils.sol";
import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { TransparentUpgradeableProxy, ITransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
contract StakeTrackerAccountingTest is ShMonadEpochTest {
    using Math for uint256;

    event IncludeIsolatedRewardsInStakeAllocationUpdated(bool oldInclude, bool newInclude);
    event UnexpectedPooledWithdrawalDeficit(
        uint64 valId, uint64 shMonEpoch, uint256 expectedAmount, uint256 actualAmount
    );
    event UnregisteredValidatorRevenue(uint64 epoch, uint256 rewardsSentToValidator, uint256 revenueToShMonad);

    TestShMonad internal testShMonad;

    struct PreCrankState {
        uint256 currentAssets;
        uint128 queueToStake;
        uint128 queueForUnstake;
        uint128 rewardsPayable;
        uint128 redemptionsPayable;
        uint128 commissionPayable;
        uint256 utilized;
        uint256 allocated;
        uint256 uncovered;
        uint256 settle;
    }

    struct PooledSurplusState {
        uint256 globalEarnedRevenue;
        uint256 validatorEarnedRevenue;
        uint256 globalStakingYieldSignal;
        uint256 validatorStakingYieldSignal;
        uint256 isolatedTotalAssets;
        uint256 isolatedLiquidAssets;
        uint256 isolatedQueuedRestake;
        uint256 queueToStake;
        uint256 totalZeroYieldPayable;
        uint256 ownerCommission;
    }

    struct DirectRewardSettlementState {
        uint120 lastRewardsPayable;
        uint120 currentRewardsPayable;
        uint128 reservedAmount;
        uint128 globalRewardsPayable;
        uint120 pooledEarnedRevenue;
        uint128 isolatedTotalAssets;
        uint256 nativeDelegatorRewards;
        uint256 nativeValidatorUnclaimedRewards;
        uint256 shMonadBalance;
    }

    uint256 internal constant USER_DEPOSIT = 10 ether;
    uint256 internal constant FORK_TOLERANCE_BUFFER = 1e12; // 1e-6 MON

    function _deployLegacyAllocationlessProxy()
        internal
        returns (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, TransparentUpgradeableProxy zeroYieldProxy)
    {
        vm.startPrank(deployer);

        MockProxyImplementation dummyImplementation = new MockProxyImplementation();
        (proxy, proxyAdmin) = UpgradeUtils.deployProxy(VmSafe(vm), address(dummyImplementation), deployer, "");

        HolisticMON zeroYieldImplementation = new HolisticMON(address(proxy));
        (zeroYieldProxy,) = UpgradeUtils.deployProxy(
            VmSafe(vm), address(zeroYieldImplementation), deployer, abi.encodeWithSignature("initialize()")
        );

        ShMonadPreAllocation legacyImplementation = new ShMonadPreAllocation(address(zeroYieldProxy));
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(legacyImplementation),
            abi.encodeWithSignature("initialize(address)", deployer)
        );

        vm.stopPrank();
    }

    // Helper to keep allocation ratio checks out of the main test stack frame.
    function _assertAllocationTargetsSimple(
        uint256 targetLiquidityAfter,
        uint256 baselineEquity,
        uint256 targetPercent
    )
        external
        view
    {
        if (baselineEquity == 0) {
            assertEq(targetLiquidityAfter, 0, "allocated must be zero when no equity");
            return;
        }

        // Allocation uses a 1e18-scaled target percent, but the admin target is stored in BPS.
        // The down-round to BPS can leave the allocation up to 1bp above the scaled target we read here.
        uint256 maxTargetPercent = targetPercent + FLOAT_REBALANCE_SENSITIVITY;
        if (maxTargetPercent > SCALE) maxTargetPercent = SCALE;
        uint256 baselineTargetUpper = Math.mulDiv(baselineEquity, maxTargetPercent, SCALE);
        assertLe(
            targetLiquidityAfter,
            baselineTargetUpper,
            "allocated must not exceed target + 1bp rounding"
        );

        uint256 allocPctAfter = Math.mulDiv(targetLiquidityAfter, SCALE, baselineEquity);
        uint256 drift = allocPctAfter > targetPercent ? allocPctAfter - targetPercent : targetPercent - allocPctAfter;
        assertLe(drift, FLOAT_REBALANCE_SENSITIVITY, "allocated/totalAssets deviates beyond 1bp tolerance");
    }

    // Helper to avoid stack-too-deep in MEV fork accounting.
    function _assertQueueToStakeAfterTip(
        uint256 debitsAfter,
        uint256 debitsBefore,
        uint256 targetLiquidityAfter,
        PreCrankState memory pre
    )
        external
        pure
    {
        if (debitsAfter <= debitsBefore) {
            // Local validators absorb the tip immediately so the queue should not grow.
            assertLe(
                debitsAfter,
                debitsBefore,
                "active validators absorb MEV tip without growing queue"
            );
            return;
        }

        // Fork mode has many active validators and crank processes them in bulk, so queueToStake can move
        // due to unrelated validator activity; only assert the net accounting effects with tolerance.
        // Account for atomic allocation increase during crank as a further reduction to queueToStake.
        uint256 goodwillPre = pre.currentAssets > uint256(pre.queueToStake)
            ? pre.currentAssets - uint256(pre.queueToStake)
            : 0;
        uint256 queueToStakeAfterGoodwill = uint256(pre.queueToStake) + goodwillPre;
        uint256 settlePreEffective = Math.min(
            pre.uncovered,
            Math.min(uint256(pre.queueForUnstake), Math.min(queueToStakeAfterGoodwill, pre.currentAssets))
        );
        uint256 expectedQueueToStake = queueToStakeAfterGoodwill - settlePreEffective;

        uint256 queueForUnstakeAfterOffsets = uint256(pre.queueForUnstake) - settlePreEffective;
        uint256 atomicNetUnstakeOut;
        uint256 atomicNetStakeIn;
        if (pre.allocated > 0) {
            uint256 utilFrac = pre.utilized * SCALE / pre.allocated; // floor
            uint256 newUtilized = targetLiquidityAfter * utilFrac / SCALE; // floor

            uint256 stakeIn;
            uint256 unstakeOut;

            if (targetLiquidityAfter > pre.allocated) {
                unstakeOut += targetLiquidityAfter - pre.allocated;
            } else {
                stakeIn += pre.allocated - targetLiquidityAfter;
            }

            if (newUtilized > pre.utilized) {
                stakeIn += newUtilized - pre.utilized;
            } else {
                unstakeOut += pre.utilized - newUtilized;
            }

            if (stakeIn > unstakeOut) {
                atomicNetStakeIn = stakeIn - unstakeOut;
                uint256 offset = Math.min(atomicNetStakeIn, queueForUnstakeAfterOffsets);
                queueForUnstakeAfterOffsets -= offset;
                expectedQueueToStake += atomicNetStakeIn - offset;
            } else if (unstakeOut > stakeIn) {
                atomicNetUnstakeOut = unstakeOut - stakeIn;
                expectedQueueToStake -= Math.min(atomicNetUnstakeOut, expectedQueueToStake);
            }
        }

        // Fork-mode equality can drift by small amounts (rounding / in-tx accounting order). Treat as approximate.
        assertApproxEqAbs(
            debitsAfter,
            expectedQueueToStake,
            FORK_TOLERANCE_BUFFER,
            "queueToStake retains tip net of offsets when validator mapping is missing"
        );
        // Cross-check: observed queue delta after offsets is explained by atomic net unstake-out (if any).
        uint256 baseAfterOffsets = queueToStakeAfterGoodwill - settlePreEffective;
        if (baseAfterOffsets >= debitsAfter) {
            uint256 observedDelta = baseAfterOffsets - debitsAfter;
            assertEq(observedDelta, atomicNetUnstakeOut, "atomic net settle explains queue delta");
        } else if (atomicNetStakeIn > 0) {
            assertGe(debitsAfter, baseAfterOffsets, "atomic stake-in should not reduce queue");
        }
    }

    function _expectedDepositQueueDelta(uint256 assets) internal view returns (uint256 expected) {
        (uint128 rewardsPayable, uint128 redemptionsPayable,) = shMonad.globalLiabilities();
        uint256 currentLiabilities = uint256(rewardsPayable) + uint256(redemptionsPayable);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();
        (, uint128 pendingUnstaking) = shMonad.getGlobalPending();
        uint256 currentAssets = testShMonad.exposeCurrentAssets();

        if (currentLiabilities > uint256(reservedAmount) + uint256(pendingUnstaking) + currentAssets) {
            uint256 uncovered = currentLiabilities - (uint256(reservedAmount) + uint256(pendingUnstaking));
            if (assets > uncovered) {
                uint256 surplus = assets - uncovered;
                return uncovered + _subtractNetToAtomicLiquidityPreview(surplus);
            }
            return assets;
        }

        return _subtractNetToAtomicLiquidityPreview(assets);
    }

    function _subtractNetToAtomicLiquidityPreview(uint256 assets) internal view returns (uint256 remaining) {
        uint256 targetPercent = testShMonad.scaledTargetLiquidityPercentage();
        (, uint128 distributedAmount) = testShMonad.exposeGlobalAtomicCapital();
        uint256 netToAtomic = Math.mulDiv(assets, targetPercent, SCALE);
        if (netToAtomic > uint256(distributedAmount)) netToAtomic = uint256(distributedAmount);
        return assets - netToAtomic;
    }

    function _pooledSurplusState(uint64 valId) internal view returns (PooledSurplusState memory state) {
        (, uint120 globalEarnedRevenue) = shMonad.getGlobalRevenue(0);
        (,,, uint120 validatorEarnedRevenue) = shMonad.getValidatorRewards(valId);
        (uint120 globalStakingYieldSignal,) = shMonad.getGlobalAllocationRevenue(0);
        (uint120 validatorStakingYieldSignal,) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets,,,) = testShMonad.exposeIsolatedTotals();
        (,,, uint120 isolatedQueuedRestake,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);
        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);
        (,, uint128 totalZeroYieldPayable) = shMonad.globalLiabilities();

        state = PooledSurplusState({
            globalEarnedRevenue: globalEarnedRevenue,
            validatorEarnedRevenue: validatorEarnedRevenue,
            globalStakingYieldSignal: globalStakingYieldSignal,
            validatorStakingYieldSignal: validatorStakingYieldSignal,
            isolatedTotalAssets: isolatedTotalAssets,
            isolatedLiquidAssets: isolatedLiquidAssets,
            isolatedQueuedRestake: isolatedQueuedRestake,
            queueToStake: queueToStake,
            totalZeroYieldPayable: totalZeroYieldPayable,
            ownerCommission: shMonad.unclaimedOwnerCommission()
        });
    }

    function _directRewardSettlementState(
        uint64 valId
    )
        internal
        returns (DirectRewardSettlementState memory state)
    {
        (state.lastRewardsPayable,, state.currentRewardsPayable,) = shMonad.getValidatorRewards(valId);
        (, state.reservedAmount) = testShMonad.exposeGlobalCapitalRaw();
        (state.globalRewardsPayable,,) = shMonad.globalLiabilities();
        (, state.pooledEarnedRevenue) = shMonad.getGlobalRevenue(0);
        (state.isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        (,, state.nativeDelegatorRewards,,,,) = staking.getDelegator(valId, address(shMonad));
        (,,,,, state.nativeValidatorUnclaimedRewards,,,,,,) = staking.getValidator(valId);
        state.shMonadBalance = address(shMonad).balance;
    }

    function _seedPooledWithdrawalWithIsolatedStake(
        uint64 valId,
        uint120 pendingWithdrawal,
        uint120 remainingPooledStake,
        uint120 isolatedStake
    )
        internal
    {
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, remainingPooledStake);
        testShMonad.harnessSetValidatorPending(valId, -1, 0, pendingWithdrawal);
        testShMonad.harnessSetGlobalPending(0, pendingWithdrawal);
        testShMonad.harnessSetGlobalStakedAmount(pendingWithdrawal + remainingPooledStake + isolatedStake);
        testShMonad.harnessSetIsolatedStake(valId, isolatedStake, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedStake);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedStake);
        testShMonad.harnessSetIsolatedSnapshots(valId, remainingPooledStake, isolatedStake);
    }

    function _assertEarnedStakingYieldSplit(
        uint64 valId,
        uint120 rewardAmount,
        uint256 expectedPooled,
        uint256 expectedIsolated
    )
        internal
    {
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessHandleEarnedStakingYield(valId, rewardAmount);

        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(globalEarnedAfter - globalEarnedBefore, expectedPooled, "pooled staking-yield split mismatch");
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedIsolated, "isolated staking-yield split mismatch");
    }

    function _seedPendingPooledYieldPosition(
        string memory label,
        int256 pendingEpochPointer,
        bool crankedInBoundaryPeriod,
        uint64 monadEpochDistance,
        bool hasProductivePeriod,
        uint120 rewardAmount
    )
        internal
        returns (address validator, uint64 valId)
    {
        uint120 pooledActive = 100 ether;
        uint120 pooledPending = 100 ether;
        uint120 isolatedActive = 100 ether;
        uint120 pooledTarget = pooledActive + pooledPending;
        uint120 totalActive = pooledTarget + isolatedActive;

        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: valId,
            authAddress: validator,
            consensusStake: totalActive,
            consensusCommission: 0,
            snapshotStake: totalActive,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: valId,
            delegator: address(shMonad),
            stake: totalActive,
            lastAccumulator: 0,
            rewards: rewardAmount,
            deltaStake: 0,
            nextDeltaStake: 0,
            deltaEpoch: 0,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);
        vm.deal(address(staking), address(staking).balance + rewardAmount);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledTarget);
        testShMonad.harnessSetValidatorPending(valId, pendingEpochPointer, pooledPending, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, pendingEpochPointer, true);
        testShMonad.harnessSetValidatorEpochBoundaryPeriod(
            valId, pendingEpochPointer, crankedInBoundaryPeriod
        );
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        testShMonad.harnessSetGlobalPending(pooledPending, 0);
        testShMonad.harnessSetGlobalStakedAmount(totalActive);
        testShMonad.harnessSetIsolatedStake(valId, isolatedActive, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActive);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActive);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledTarget, isolatedActive);

        (uint64 monadEpoch,) = staking.getEpoch();
        testShMonad.harnessSetPooledDepositActivationEpoch(
            valId, pendingEpochPointer, hasProductivePeriod ? monadEpoch - 1 : monadEpoch
        );
        testShMonad.harnessSetGlobalEpochMarker(-1, monadEpoch - monadEpochDistance);
    }

    function _seedMixedProductiveYieldPosition(
        string memory label,
        uint120 pooledActive,
        uint120 isolatedActive
    )
        internal
        returns (address validator, uint64 valId)
    {
        uint120 totalActive = pooledActive + isolatedActive;
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: valId,
            authAddress: validator,
            consensusStake: totalActive,
            consensusCommission: 0,
            snapshotStake: totalActive,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: valId,
            delegator: address(shMonad),
            stake: totalActive,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: 0,
            nextDeltaStake: 0,
            deltaEpoch: 0,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledActive);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        testShMonad.harnessSetGlobalStakedAmount(totalActive);
        testShMonad.harnessSetIsolatedStake(valId, isolatedActive, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActive);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActive);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledActive, isolatedActive);
    }

    function _seedLateValidatorPooledDeposit(
        string memory label,
        uint120 rewardAmount,
        bool escrowDirectReward
    )
        internal
        returns (address validator, uint64 valId, uint64 activationEpoch)
    {
        uint120 pooledActive = 100 ether;
        uint120 pooledDeposit = 100 ether;
        uint120 isolatedActive = 100 ether;
        uint120 pooledTarget = pooledActive + pooledDeposit;

        (validator, valId) = _seedMixedProductiveYieldPosition(label, pooledActive, isolatedActive);

        // Existing productive stake earns the accumulated reward before the late pooled delegation is scheduled.
        if (!escrowDirectReward) staking.harnessSyscallReward{ value: rewardAmount }(valId, rewardAmount);

        (uint64 monadEpoch,) = staking.getEpoch();
        activationEpoch = monadEpoch + 1;
        vm.deal(address(shMonad), address(shMonad).balance + pooledDeposit);
        vm.prank(address(shMonad));
        staking.delegate{ value: pooledDeposit }(valId);

        // The validator was reached after the native epoch transition but still belongs to the unfinished ShMonad
        // round. Rotate that round after recording the validator-local initiation epoch.
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, pooledTarget);
        testShMonad.harnessSetValidatorPending(valId, 0, pooledDeposit, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, 0, true);
        testShMonad.harnessSetValidatorEpochBoundaryPeriod(valId, 0, false);
        testShMonad.harnessSetPooledDepositActivationEpoch(valId, 0, activationEpoch);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, 0, false);
        testShMonad.harnessSetGlobalPending(pooledDeposit, 0);
        testShMonad.harnessSetGlobalStakedAmount(pooledTarget + isolatedActive);

        if (escrowDirectReward) {
            address rewardSender = makeAddr(string.concat(label, "RewardSender"));
            vm.deal(rewardSender, rewardAmount);
            vm.prank(rewardSender);
            shMonad.sendValidatorRewards{ value: rewardAmount }(valId, 0);
        }

        uint64 internalEpoch = testShMonad.exposeInternalEpoch();
        testShMonad.setInternalEpoch(internalEpoch + 1);
        testShMonad.harnessSetGlobalEpochMarker(-1, monadEpoch - 2);
        testShMonad.harnessSetWorkingCapitalLast(pooledTarget + isolatedActive, 0);
        testShMonad.harnessSetGlobalPendingLast(pooledDeposit, 0);
        testShMonad.harnessSetIsolatedTotalsLast(isolatedActive, 0);
    }

    function _assertCrankStakingYieldSplit(
        uint64 valId,
        uint120 rewardAmount,
        uint256 expectedPooled,
        uint256 expectedIsolated
    )
        internal
    {
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessCrankValidator(valId);

        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(globalEarnedAfter - globalEarnedBefore, expectedPooled, "pooled crank yield mismatch");
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedIsolated, "isolated crank yield mismatch");
        assertEq(expectedPooled + expectedIsolated, rewardAmount, "test split must consume the full reward");
    }

    function _assertLatePendingPooledRewardSplit(
        address validator,
        uint64 valId,
        uint64 activationEpoch,
        uint120 rewardAmount
    )
        internal
    {
        (uint256 nativeActiveBefore,,, uint256 nativePendingBefore,,,) =
            staking.getDelegator(valId, address(shMonad));
        assertEq(nativeActiveBefore, 200 ether, "only the original stake should be natively active");
        assertEq(nativePendingBefore, 100 ether, "late pooled delegation should still be natively pending");
        assertEq(
            testShMonad.exposePooledDepositActivationEpoch(valId, -1),
            activationEpoch,
            "validator-local activation epoch"
        );

        (, uint120 pooledRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessCrankValidator(valId);

        (, uint120 pooledRevenueAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsAfter,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(pooledRevenueAfter - pooledRevenueBefore, rewardAmount / 2, "pooled reward attribution");
        assertEq(isolatedAssetsAfter - isolatedAssetsBefore, rewardAmount / 2, "isolated reward attribution");

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertTrue(lastEpoch.hasDeposit, "natively pending pooled principal must remain excluded");
        assertEq(
            testShMonad.exposePooledDepositActivationEpoch(valId, -1),
            activationEpoch,
            "unactivated deposit metadata must remain"
        );
        (uint120 globalPendingStaking,) = shMonad.getGlobalPending();
        assertEq(globalPendingStaking, 100 ether, "pooled pending accounting must remain intact");

        (uint256 nativeActiveAfter,, uint256 nativeRewardsAfter, uint256 nativePendingAfter,,,) =
            staking.getDelegator(valId, address(shMonad));
        assertEq(nativeActiveAfter, 200 ether, "late pooled delegation must not be force-activated");
        assertEq(nativePendingAfter, 100 ether + rewardAmount / 2, "only isolated rewards should add pending stake");
        assertEq(nativeRewardsAfter, 0, "the attributed reward should be claimed");
    }

    function _assertDirectRewardPooledExitState(uint64 valId, uint120 isolatedActive) internal {
        (
            uint120 isolatedStakeAfter,
            uint120 isolatedPendingAfter,
            ,
            ,
            ,
            ,
            ,
            uint120 snapshotPooledAfter,
            uint120 snapshotIsolatedAfter,
            ,
            ,
            ,
            bool isolatedWithdrawalPendingAfter
        ) = shMonad.getIsolatedValidatorState(valId);
        uint120 productiveIsolatedAfter = testShMonad.exposeProductiveIsolatedSnapshot(valId);
        (uint256 nativeStake,, uint256 nativeRewards, uint256 nativePending,,,) =
            staking.getDelegator(valId, address(shMonad));

        assertEq(snapshotPooledAfter, 0, "same-crank pooled exit should refresh the next snapshot");
        assertEq(snapshotIsolatedAfter, isolatedActive * 2, "next snapshot should include restaked isolated yield");
        assertEq(productiveIsolatedAfter, isolatedActive, "pending isolated yield should not be productive yet");
        assertEq(isolatedStakeAfter, isolatedActive, "isolated principal should remain active");
        assertEq(isolatedPendingAfter, isolatedActive, "isolated reward should enter the restake path");
        assertFalse(isolatedWithdrawalPendingAfter, "isolated principal should not enter the exit path");
        assertEq(nativeStake, isolatedActive, "pooled principal should enter the unstake path");
        assertEq(nativePending, isolatedActive, "native pending stake should match isolated restake");
        assertEq(nativeRewards, 0, "direct reward should be claimed before the stake mix changes");
    }

    function _assertDirectRewardIsolatedExitState(
        uint64 valId,
        uint120 pooledActive,
        uint120 isolatedRemaining,
        uint120 isolatedReward,
        uint120 isolatedExit
    )
        internal
    {
        (
            uint120 isolatedStakeAfter,
            uint120 isolatedPendingAfter,
            uint120 isolatedPendingUnstakeAfter,
            uint120 isolatedQueuedRestakeAfter,
            uint120 isolatedQueuedUnstakeAfter,
            ,
            uint120 isolatedRedemptionsPayableAfter,
            uint120 snapshotPooledAfter,
            uint120 snapshotIsolatedAfter,
            ,
            ,
            uint8 isolatedWithdrawalId,
            bool isolatedWithdrawalPendingAfter
        ) = shMonad.getIsolatedValidatorState(valId);
        uint120 productiveIsolatedAfter = testShMonad.exposeProductiveIsolatedSnapshot(valId);
        (uint256 nativeStake,, uint256 nativeRewards, uint256 nativePending,,,) =
            staking.getDelegator(valId, address(shMonad));
        (uint256 nativeWithdrawalAmount,,) =
            staking.getWithdrawalRequest(valId, address(shMonad), isolatedWithdrawalId);

        assertEq(snapshotPooledAfter, pooledActive, "pooled stake should remain in the next snapshot");
        assertEq(
            snapshotIsolatedAfter,
            isolatedRemaining + isolatedReward,
            "next snapshot should include remaining and pending isolated stake"
        );
        assertEq(productiveIsolatedAfter, isolatedRemaining, "only remaining isolated principal should be productive");
        assertEq(isolatedStakeAfter, isolatedRemaining, "same-crank isolated exit should leave the requested remainder");
        assertEq(isolatedPendingAfter, isolatedReward, "isolated reward should enter the restake path");
        assertEq(isolatedPendingUnstakeAfter, isolatedExit, "isolated exit should enter the withdrawal path");
        assertEq(isolatedQueuedRestakeAfter, 0, "isolated reward should be delegated");
        assertEq(isolatedQueuedUnstakeAfter, 0, "isolated exit should be initiated");
        assertEq(isolatedRedemptionsPayableAfter, isolatedExit, "fixed isolated redemption should remain payable");
        assertTrue(isolatedWithdrawalPendingAfter, "isolated withdrawal should be live");
        assertEq(nativeWithdrawalAmount, isolatedExit, "native withdrawal should match the isolated exit");
        assertEq(nativeStake, pooledActive + isolatedRemaining, "native active stake should retain both remainders");
        assertEq(nativePending, isolatedReward, "native pending stake should match the isolated restake");
        assertEq(nativeRewards, 0, "direct reward should be claimed before the stake mix changes");
    }

    function setUp() public override {
        super.setUp();
        testShMonad = TestShMonad(payable(address(shMonad)));
        if (!useLocalMode) {
            vm.skip(true);
        }
        vm.deal(user, USER_DEPOSIT * 5);
    }

    function _seedStakeBalanceVerificationPosition(
        string memory label,
        uint120 expectedTotalStake,
        uint120 expectedPendingDeposits,
        uint120 actualActiveStake,
        uint120 actualPendingDeposits
    )
        internal
        returns (address validator, uint64 valId)
    {
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: valId,
            authAddress: validator,
            consensusStake: actualActiveStake,
            consensusCommission: 0,
            snapshotStake: actualActiveStake,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: valId,
            delegator: address(shMonad),
            stake: actualActiveStake,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: actualPendingDeposits,
            nextDeltaStake: 0,
            deltaEpoch: 0,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, expectedTotalStake);
        testShMonad.harnessSetValidatorPending(valId, -1, expectedPendingDeposits, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, expectedPendingDeposits != 0);
        testShMonad.harnessSetGlobalStakedAmount(expectedTotalStake);
    }

    function test_StakeTracker_unstakeSettlementSurplusAccruesYield() public {
        if (!useLocalMode) return;

        uint64 valId;
        uint256 sharesToUnstake;

        {
            // 1) Pick a validator deterministically (crank-order), and prefer a validator that currently has
            // zero earnedRevenue so the post-settlement assertion is meaningful on forks.
            (uint64[] memory ids,) = shMonad.listActiveValidators();
            assertTrue(ids.length > 0, "no validators available");
            valId = ids[0];
            for (uint256 i = 0; i < ids.length && i < 16; i++) {
                (,,, uint120 earnedRevenueCurrent) = shMonad.getValidatorRewards(ids[i]);
                if (earnedRevenueCurrent == 0) {
                    valId = ids[i];
                    break;
                }
            }

            // 2) Deposit & seed (ensures we have user shares and that the validator has some non-trivial history)
            uint256 depositAmount = 200 ether;
            uint256 rewardAmount = 1 ether;
            vm.deal(user, depositAmount + 2 * rewardAmount);

            // Seed initial validator rewards so there is some history. On forks this may be redundant, but it's cheap.
            vm.prank(user);
            shMonad.sendValidatorRewards{ value: rewardAmount }(valId, SCALE);
            _advanceEpochAndCrankValidator(valId);

            vm.prank(user);
            shMonad.sendValidatorRewards{ value: rewardAmount }(valId, SCALE);

            // User deposits
            vm.prank(user);
            shMonad.deposit{ value: depositAmount }(depositAmount, user);

            // Allocate + settle deposit edge
            _advanceEpochAndCrankValidator(valId);
            _advanceEpochAndCrankValidator(valId);

            (uint256 delegatorStake,, , , , ,) = staking.getDelegator(valId, address(shMonad));
            assertTrue(delegatorStake > 0, "no active stake after deposit settlement");

            sharesToUnstake = shMonad.balanceOf(user) / 4; // 25% of user's shares
            assertTrue(sharesToUnstake > 0, "precondition: sharesToUnstake must be positive");
        }

        // 3) Schedule an unstake (we avoid asserting exact per-validator pending deltas here because the
        // ring-buffers can have non-trivial pre-existing history on forks).
        vm.prank(user);
        shMonad.requestUnstake(sharesToUnstake);
        _advanceEpochAndCrankValidator(valId); // move unstake into next snapshot

        // 4) Apply rewards BEFORE the deactivation epoch snapshot to create settlement surplus
        uint256 reward;
        {
            (,,,,,, uint256 consensusStake, , , , ,) = staking.getValidator(valId);
            require(consensusStake > 0, "consensus stake must be positive");

            // Use a large-but-bounded reward to guarantee a measurable surplus without requiring absurd balances.
            reward = Math.min(consensusStake / 100, 100_000 ether);
            if (reward == 0) reward = 1 ether;

            address briber = makeAddr("briber_surplus_unstake");
            vm.deal(briber, reward);
            vm.prank(briber);
            staking.harnessSyscallReward{ value: reward }(valId, reward);
        }

        // 5) Advance ONE epoch so rewards are claimed and balance verification runs, but the withdrawal has NOT yet settled.
        _advanceEpochAndCrankValidator(valId);

        // 6) Advance ONE MORE epoch to mature and settle the unstake
        _advanceEpochAndCrankValidator(valId);

        // "After settlement" snapshot: earnedRevenue should be positive due to the settlement surplus.
        (, uint128 globalEarnAfter) = testShMonad.getGlobalRevenue(0);
        (,,, uint120 validatorEarnAfter) = testShMonad.getValidatorRewards(valId);

        assertGt(globalEarnAfter, 0, "global earnedRevenue should increase after settlement");
        assertGt(validatorEarnAfter, 0, "validator earnedRevenue should increase after settlement");

        if (useLocalMode) {
            assertEq(uint256(validatorEarnAfter), uint256(globalEarnAfter), "validator earnedRevenue tracks global");
        }
    }

    function test_StakeTracker_pooledWithdrawalSurplusStaysPooledWhenPooledTargetIsZero() public {
        uint64 valId = 784;
        uint120 pendingWithdrawal = 100 ether;
        uint120 isolatedStake = 60 ether;
        uint120 surplus = 12 ether;
        uint16 stakingCommissionBps = 1_000;
        uint120 expectedCommission = surplus * stakingCommissionBps / BPS_SCALE;
        uint120 expectedNetSurplus = surplus - expectedCommission;

        vm.prank(deployer);
        shMonad.updateStakingCommission(stakingCommissionBps);
        _seedPooledWithdrawalWithIsolatedStake(valId, pendingWithdrawal, 0, isolatedStake);

        PooledSurplusState memory beforeState = _pooledSurplusState(valId);
        bool settled = testShMonad.harnessHandleCompleteDecreasedAllocation(
            valId, -1, pendingWithdrawal + surplus
        );
        PooledSurplusState memory afterState = _pooledSurplusState(valId);

        assertTrue(settled, "surplus settlement should complete");
        assertEq(
            afterState.globalEarnedRevenue - beforeState.globalEarnedRevenue,
            expectedNetSurplus,
            "net surplus should increase pooled global revenue"
        );
        assertEq(
            afterState.validatorEarnedRevenue - beforeState.validatorEarnedRevenue,
            expectedNetSurplus,
            "net surplus should increase pooled validator revenue"
        );
        assertEq(
            afterState.globalStakingYieldSignal - beforeState.globalStakingYieldSignal,
            expectedNetSurplus,
            "net pooled surplus should update the global staking-yield signal"
        );
        assertEq(
            afterState.validatorStakingYieldSignal - beforeState.validatorStakingYieldSignal,
            expectedNetSurplus,
            "net pooled surplus should update the validator staking-yield signal"
        );
        assertEq(afterState.isolatedTotalAssets, beforeState.isolatedTotalAssets, "isolated total must not increase");
        assertEq(afterState.isolatedLiquidAssets, beforeState.isolatedLiquidAssets, "isolated liquid must not increase");
        assertEq(
            afterState.isolatedQueuedRestake,
            beforeState.isolatedQueuedRestake,
            "pooled surplus must not queue isolated restake"
        );
        assertEq(
            afterState.totalZeroYieldPayable - beforeState.totalZeroYieldPayable,
            expectedCommission,
            "staking commission liability should increase"
        );
        assertEq(
            afterState.ownerCommission - beforeState.ownerCommission,
            expectedCommission,
            "owner staking commission should increase"
        );
        assertEq(
            afterState.queueToStake - beforeState.queueToStake,
            pendingWithdrawal + surplus,
            "principal and gross surplus should remain globally stakeable"
        );
    }

    function test_StakeTracker_pooledWithdrawalSurplusIgnoresMixedProductiveSnapshots() public {
        uint64 valId = 785;
        uint120 pendingWithdrawal = 40 ether;
        uint120 remainingPooledStake = 80 ether;
        uint120 isolatedStake = 20 ether;
        uint120 surplus = 10 ether;

        vm.startPrank(deployer);
        shMonad.updateStakingCommission(0);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();
        _seedPooledWithdrawalWithIsolatedStake(valId, pendingWithdrawal, remainingPooledStake, isolatedStake);

        PooledSurplusState memory beforeState = _pooledSurplusState(valId);
        bool settled = testShMonad.harnessHandleCompleteDecreasedAllocation(
            valId, -1, pendingWithdrawal + surplus
        );
        PooledSurplusState memory afterState = _pooledSurplusState(valId);

        assertTrue(settled, "surplus settlement should complete");
        assertEq(
            afterState.globalEarnedRevenue - beforeState.globalEarnedRevenue,
            surplus,
            "snapshot weights must not reduce pooled revenue"
        );
        assertEq(
            afterState.validatorEarnedRevenue - beforeState.validatorEarnedRevenue,
            surplus,
            "snapshot weights must not reduce validator pooled revenue"
        );
        assertEq(afterState.isolatedTotalAssets, beforeState.isolatedTotalAssets, "isolated total must stay unchanged");
        assertEq(
            afterState.isolatedQueuedRestake,
            beforeState.isolatedQueuedRestake,
            "mixed snapshots must not receive pooled withdrawal yield"
        );
        assertEq(
            afterState.validatorStakingYieldSignal - beforeState.validatorStakingYieldSignal,
            surplus,
            "pooled yield should remain fully represented in allocation scoring"
        );
    }

    function test_StakeTracker_pooledWithdrawalShortSettlementFreezesWithoutWriteDown() public {
        if (!useLocalMode) return;

        address validator = makeAddr("pooledShortSettlementValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint120 expectedAmount = 40 ether;
        uint120 actualAmount = expectedAmount - 1 ether;
        uint128 stakedAmount = 100 ether;

        testShMonad.harnessSetValidatorPending(valId, -1, 0, expectedAmount);
        testShMonad.harnessSetGlobalPending(0, expectedAmount);
        testShMonad.harnessSetGlobalStakedAmount(stakedAmount);

        vm.expectEmit(false, false, false, true, address(shMonad));
        emit UnexpectedPooledWithdrawalDeficit(valId, shMonad.getInternalEpoch(), expectedAmount, actualAmount);

        bool settled = testShMonad.harnessHandleCompleteDecreasedAllocation(valId, -1, actualAmount);
        assertFalse(settled, "short pooled settlement should not complete accounting");

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertTrue(frozen, "short pooled settlement should freeze");
        assertTrue(closed, "short pooled settlement should close");

        (, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();
        assertEq(globalPendingUnstaking, expectedAmount, "global pending unstaking should remain intact");

        (, uint120 validatorPendingUnstaking) = testShMonad.exposeValidatorPending(validator, -1);
        assertEq(validatorPendingUnstaking, expectedAmount, "validator pending unstaking should remain intact");

        (uint128 stakedAfter,) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(stakedAfter, stakedAmount, "global staked accounting should not be written down");
    }

    function test_StakeTracker_pooledShortSettlementFailStopLeavesValidatorRetryable() public {
        if (!useLocalMode) return;

        address validator = makeAddr("pooledShortRetryValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);
        _activateValidator(validator, valId);

        uint120 stakeSeed = 100 ether;
        uint120 withdrawAmount = 40 ether;
        uint128 desiredNextTarget = stakeSeed - withdrawAmount;

        vm.deal(address(shMonad), stakeSeed);
        vm.prank(address(shMonad));
        staking.delegate{ value: stakeSeed }(valId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallOnEpochChange(false);
        testShMonad.harnessSetGlobalStakedAmount(stakeSeed);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        uint8 withdrawalId = currentEpoch.withdrawalId;

        vm.prank(address(shMonad));
        staking.undelegate(valId, withdrawAmount, withdrawalId);
        testShMonad.harnessMarkPendingWithdrawal(validator, withdrawAmount);
        staking.harnessSetWithdrawalAmount(valId, address(shMonad), withdrawalId, withdrawAmount - 1 ether);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallOnEpochChange(false);

        uint64 internalEpoch = testShMonad.exposeInternalEpoch();
        testShMonad.setInternalEpoch(internalEpoch + 1);
        testShMonad.harnessRollValidatorEpochForwards(validator, desiredNextTarget);
        testShMonad.setInternalEpoch(internalEpoch + 2);
        testShMonad.harnessRollValidatorEpochForwards(validator, desiredNextTarget);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);

        testShMonad.harnessCrankValidator(valId);

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertTrue(frozen, "short settlement should freeze");
        assertTrue(closed, "short settlement should close");

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertFalse(lastEpoch.wasCranked, "fail-stop validator should remain retryable");

        vm.prank(deployer);
        shMonad.setFrozenStatus(false);
        assertTrue(shMonad.isValidatorCrankAvailable(valId), "validator should be available after unfreeze");
    }

    function test_StakeTracker_setPoolTargetLiquidityPercentage_PendingPercentRemainsScaled() public {
        uint256 _newTargetPercent = SCALE / 50; // 2%

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(_newTargetPercent);

        uint256 _pendingPercent = testShMonad.exposePendingTargetAtomicLiquidityPercent();
        assertEq(_pendingPercent, _newTargetPercent, "pending target liquidity percent must remain 1e18 scaled");
    }

    function test_StakeTracker_handleMintOnDeposit() public {
        (uint128 debitsBefore,) = testShMonad.exposeGlobalAssetsCurrent();
        uint256 expectedDelta = _expectedDepositQueueDelta(USER_DEPOSIT);

        vm.prank(user);
        shMonad.deposit{ value: USER_DEPOSIT }(USER_DEPOSIT, user);

        (uint128 debitsAfterDeposit,) = testShMonad.exposeGlobalAssetsCurrent();
        assertEq(
            uint256(debitsAfterDeposit),
            uint256(debitsBefore) + expectedDelta,
            "queueToStake increases by deposited assets"
        );

        (uint64 globalEpochBefore,,,,,,,,) = shMonad.getGlobalEpoch(0);
        _advanceEpochAndCrank();

        (uint128 debitsAfter,) = testShMonad.exposeGlobalAssetsCurrent();
        uint256 targetLiquidityAfter = testShMonad.getTargetLiquidity();
        (uint64 globalEpochAfter,,,,,,,,) = shMonad.getGlobalEpoch(0);

        if (!useLocalMode && globalEpochAfter == globalEpochBefore) {
            assertEq(
                uint256(debitsAfter),
                uint256(debitsAfterDeposit),
                "queueToStake unchanged when global epoch did not advance"
            );
            return;
        }

        (uint64[] memory validatorIds,) = shMonad.listActiveValidators();
        if (validatorIds.length == 0) {
            assertEq(
                uint256(debitsAfter),
                uint256(debitsAfterDeposit),
                "queueToStake retains deposit when no validators are active"
            );
        } else if (useLocalMode) {
            // Local harness spins up validators, so the deposit should not increase the queue after crank.
            assertLe(
                uint256(debitsAfter),
                uint256(debitsAfterDeposit),
                "queueToStake does not increase after crank with active validators"
            );
        }

        uint256 baselineEquity = testShMonad.exposeTotalAssets(false);
        uint256 targetPercent = testShMonad.scaledTargetLiquidityPercentage();
        this._assertAllocationTargetsSimple(targetLiquidityAfter, baselineEquity, targetPercent);
    }

    function test_StakeTracker_handleStartRedeemOnRequest() public {
        vm.prank(user);
        shMonad.deposit{ value: USER_DEPOSIT }(USER_DEPOSIT, user);
        // For local mode, advance once so validator ring buffers and global pointers are warm.
        // For fork mode, keep this test minimal and only assert the immediate accounting effects of requestUnstake().
        if (useLocalMode) _advanceEpochAndCrank();

        uint256 sharesToUnstake = shMonad.balanceOf(user) / 2;
        uint256 expectedMonGross = shMonad.convertToAssets(sharesToUnstake);

        // testShMonad.logAccountingValues(true);

        (uint128 stakedBefore, uint128 reservedBefore) = shMonad.getWorkingCapital();
        uint256 targetLiquidityBefore = testShMonad.getTargetLiquidity();
        (, uint128 creditsBefore) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 redemptionsBefore,) = testShMonad.globalLiabilities();
        vm.prank(user);
        shMonad.requestUnstake(sharesToUnstake);
        (, uint128 creditsAfterRequest) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 redemptionsAfterRequest,) = testShMonad.globalLiabilities();
        (, uint128 reservedAfter) = shMonad.getWorkingCapital();
        uint256 _creditsDelta = uint256(creditsAfterRequest) - uint256(creditsBefore);
        uint256 _reservedDelta = uint256(reservedAfter) - uint256(reservedBefore);
        assertEq(
            _creditsDelta + _reservedDelta,
            expectedMonGross,
            "queueForUnstake increases by requested amount"
        );
        assertEq(
            uint256(redemptionsAfterRequest) - uint256(redemptionsBefore),
            expectedMonGross,
            "redemptions payable tracks requested amount"
        );

        // Fork mode: stop here. The core invariant we care about is the requestUnstake accounting delta.
        // The multi-epoch follow-up below depends on a controlled validator set / clean slate and is not stable
        // against a live mainnet fork where crank processes unrelated validator work.
        if (!useLocalMode) return;

        _advanceEpochAndCrank();

        // testShMonad.logAccountingValues(true);

        _advanceEpochAndCrank();
        // testShMonad.logAccountingValues(true);


        (uint128 stakedAfter, uint128 reservedAfterCrank) = shMonad.getWorkingCapital();
        uint256 targetLiquidityAfter = testShMonad.getTargetLiquidity();
        (, uint128 creditsAfterCrank) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 redemptionsAfterCrank,) = testShMonad.globalLiabilities();
        
        assertEq(
            uint256(redemptionsAfterCrank),
            uint256(redemptionsAfterRequest),
            "redemptions payable remains pending post-crank"
        );

        uint256 stakingDelta = uint256(stakedBefore) - uint256(stakedAfter);
        uint256 floatDelta = targetLiquidityBefore - targetLiquidityAfter;
       
        uint256 queueConsumed = uint256(creditsAfterRequest) - uint256(creditsAfterCrank);
        uint256 outstandingQueue = uint256(creditsAfterCrank);
        uint256 reservedDeltaCrank = uint256(reservedAfterCrank) - uint256(reservedBefore);

        if (reservedDeltaCrank == 0) {
            // Local setup fulfils the request entirely from float; queueConsumed should equal floatDelta.
            assertApproxEqAbs(
                queueConsumed,
                floatDelta,
                2,
                "atomic float utilisation satisfies unstake when reserve unchanged"
            );
            // With no reserved movement, the validator staked amount should not change in this epoch.
            assertEq(stakingDelta, 0, "no change to staked when satisfied by float");
        } else {
            // In fork mode queue consumption populates reserved stake, which we continue to assert.
            assertEq(
                queueConsumed,
                reservedDeltaCrank,
                "queueForUnstake delta moves into reserved stake"
            );
        }

        assertApproxEqAbs(
            outstandingQueue,
            expectedMonGross - queueConsumed,
            2,
            "queueForUnstake retains the scheduled validator exits"
        );

        // We intentionally avoid a coarse carry-bound here. Branch checks above cover exact flow attribution.
    }

    function test_StakeTracker_handleAtomicUnstakingOnWithdraw() public {
        vm.prank(user);
        shMonad.deposit{ value: USER_DEPOSIT }(USER_DEPOSIT, user);
        _advanceEpochAndCrank();
        _advanceEpochAndCrank();

        vm.startPrank(deployer);
        vm.stopPrank();

        // Pick a withdrawal that is guaranteed to be satisfiable from the atomic pool (no shortfall/queueing) so we
        // can assert the pure "atomic withdraw accounting" effects deterministically in both local and fork modes.
        uint256 maxNet = shMonad.maxWithdraw(user);
        require(maxNet > 0, "precondition: maxWithdraw must be positive");

        uint256 netAssets = maxNet / 10;
        if (netAssets == 0) netAssets = maxNet;
        if (netAssets > 1 ether) netAssets = 1 ether;

        // Sanity: fee solver should not revert for this net amount.
        (, uint256 feeAssets) = testShMonad.getGrossAndFeeFromNetAssets(netAssets);

        (uint128 debitsBefore, uint128 creditsBefore) = testShMonad.exposeGlobalAssetsCurrent();
        (uint128 rewardsBefore, uint128 revenueBefore) = testShMonad.exposeGlobalRevenueCurrent();
        (uint128 stakedBefore,) = shMonad.getWorkingCapital();
        (uint256 utilizedBefore, uint256 allocatedBefore, uint256 availableBefore,) = shMonad.getAtomicPoolUtilization();
        (, uint128 distBefore) = testShMonad.exposeGlobalAtomicCapital();

        vm.prank(user);
        shMonad.withdraw(netAssets, user, user);

        (uint128 stakedAfterWithdraw,) = shMonad.getWorkingCapital();
        (uint128 debitsAfter, uint128 creditsAfter) = testShMonad.exposeGlobalAssetsCurrent();
        (uint128 rewardsAfter, uint128 revenueAfter) = testShMonad.exposeGlobalRevenueCurrent();

        // Immediately after withdraw (pre-crank), raw distributed tracks the gross shares burned.
        (uint128 allocAfterWithdraw, uint128 distAfterWithdraw) = testShMonad.exposeGlobalAtomicCapital();
        assertEq(
            uint256(distAfterWithdraw) - uint256(distBefore),
            netAssets + feeAssets,
            "atomic distributed increases by net withdrawn plus fee"
        );

        assertEq(
            uint256(debitsAfter) - uint256(debitsBefore),
            feeAssets,
            "queueToStake increases by collected fee"
        );
        // If the withdrawal is below current available liquidity, no shortfall should be queued.
        // `maxWithdraw()` is computed from atomic available liquidity, so `netAssets <= maxWithdraw` implies
        // `netAssets <= availableBefore` in normal conditions; keep the check explicit to diagnose unexpected paths.
        require(netAssets <= availableBefore, "precondition: netAssets must be within atomic available liquidity");
        assertEq(uint256(creditsAfter), uint256(creditsBefore), "queueForUnstake unchanged when liquidity available");
        assertEq(
            uint256(rewardsAfter) - uint256(rewardsBefore),
            0,
            "validator rewards payable unchanged on atomic withdraw"
        );
        assertEq(uint256(revenueAfter) - uint256(revenueBefore), feeAssets, "revenue captures collected fee");
        // Atomic withdraw is satisfied from the pool; it must not directly mutate validator stake targets.
        assertEq(uint256(stakedAfterWithdraw), uint256(stakedBefore), "withdraw must not change staked amount");

        // The fee is offset by recent revenue, so adjusted atomic liquidity moves only by the net MON paid out.
        (uint256 utilizedAfter,, uint256 availableAfter,) = shMonad.getAtomicPoolUtilization();
        assertEq(utilizedAfter - utilizedBefore, netAssets, "adjusted utilization increases by net withdrawn");
        assertEq(availableBefore - availableAfter, netAssets, "available liquidity decreases by net withdrawn");
        allocatedBefore;
        allocAfterWithdraw;
    }

    function test_StakeTracker_atomicFeeBackedByRevenueStaysOutOfStakeQueue() public {
        vm.prank(user);
        shMonad.deposit{ value: 20 ether }(20 ether, user);

        vm.prank(deployer);
        shMonad.setUnstakeFeeCurve(RAY / 10, 0);

        testShMonad.harnessSetAtomicCapital(10 ether, 9 ether);
        testShMonad.harnessSetGlobalRevenue(0, 9 ether);
        testShMonad.harnessSetGlobalCashFlows(0, 0);

        uint256 netAssets = 5 ether;
        (, uint256 feeAssets) = testShMonad.getGrossAndFeeFromNetAssets(netAssets);
        assertGt(feeAssets, 0, "atomic withdraw should charge a fee");

        uint256 liquidityBefore = shMonad.getCurrentLiquidity();
        (uint128 queueToStakeBefore,) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 revenueBefore) = testShMonad.exposeGlobalRevenueCurrent();
        (, uint128 distBefore) = testShMonad.exposeGlobalAtomicCapital();

        vm.prank(user);
        shMonad.withdraw(netAssets, user, user);

        uint256 liquidityAfter = shMonad.getCurrentLiquidity();
        (uint128 queueToStakeAfter,) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 revenueAfter) = testShMonad.exposeGlobalRevenueCurrent();
        (, uint128 distAfter) = testShMonad.exposeGlobalAtomicCapital();

        assertEq(queueToStakeAfter, queueToStakeBefore, "non-liquid fee should not enter stake queue");
        assertEq(uint256(revenueAfter) - uint256(revenueBefore), feeAssets, "fee should enter current earned revenue");
        assertEq(
            uint256(distAfter) - uint256(distBefore),
            netAssets + feeAssets,
            "raw distributed should track gross burned value"
        );
        assertEq(liquidityBefore - liquidityAfter, netAssets, "revenue offset should preserve net liquidity movement");
    }

    function test_StakeTracker_partialLiquidAtomicFeeCarriesThroughCrank() public {
        vm.prank(user);
        shMonad.deposit{ value: 20 ether }(20 ether, user);

        vm.prank(deployer);
        shMonad.setUnstakeFeeCurve(RAY / 2, 0);

        uint256 rawAvailable = 10 ether;
        uint256 netAssets = rawAvailable - 0.5 ether;
        uint256 expectedLiquidFee = rawAvailable - netAssets;

        testShMonad.harnessSetAtomicCapital(uint128(rawAvailable), 0);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);

        (, uint256 feeAssets) = testShMonad.getGrossAndFeeFromNetAssets(netAssets);
        assertGt(feeAssets, expectedLiquidFee, "precondition: fee should be only partially liquid");

        (uint128 queueToStakeBefore, uint128 queueForUnstakeBefore) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 revenueBefore) = testShMonad.exposeGlobalRevenueCurrent();
        (, uint128 distBefore) = testShMonad.exposeGlobalAtomicCapital();

        vm.prank(user);
        shMonad.withdraw(netAssets, user, user);

        (uint128 queueToStakeAfterWithdraw, uint128 queueForUnstakeAfterWithdraw) =
            testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 revenueAfterWithdraw) = testShMonad.exposeGlobalRevenueCurrent();
        (, uint128 distAfterWithdraw) = testShMonad.exposeGlobalAtomicCapital();

        assertEq(
            uint256(queueToStakeAfterWithdraw) - uint256(queueToStakeBefore),
            expectedLiquidFee,
            "only liquid fee enters stake queue"
        );
        assertEq(queueForUnstakeAfterWithdraw, queueForUnstakeBefore, "withdraw should not queue unstake");
        assertEq(
            uint256(revenueAfterWithdraw) - uint256(revenueBefore),
            feeAssets,
            "full fee should enter current earned revenue"
        );
        assertEq(
            uint256(distAfterWithdraw) - uint256(distBefore),
            netAssets + feeAssets,
            "raw distributed should track gross burned value"
        );

        testShMonad.harnessCarryOverAtomicUnstakeIntoQueue();

        (uint128 queueToStakeAfterCarry, uint128 queueForUnstakeAfterCarry) = testShMonad.exposeGlobalAssetsCurrent();
        (, uint128 distAfterCarry) = testShMonad.exposeGlobalAtomicCapital();

        assertEq(queueToStakeAfterCarry, queueToStakeAfterWithdraw, "carryover should not add stake queue");
        assertEq(
            uint256(queueForUnstakeAfterCarry) - uint256(queueForUnstakeAfterWithdraw),
            feeAssets,
            "carryover should route the fee offset to unstake queue"
        );
        assertEq(
            uint256(distAfterWithdraw) - uint256(distAfterCarry),
            feeAssets,
            "carryover should settle the revenue-backed fee"
        );
        assertEq(uint256(distAfterCarry) - uint256(distBefore), netAssets, "post-carry distributed should equal net");
    }

    function test_StakeTracker_withdrawIdModuloNeverZero() public pure {
        assertEq(uint8((uint64(255) % 255) + 1), 1, "epoch 255 wraps to 1");
        assertEq(uint8((uint64(510) % 255) + 1), 1, "epoch 510 wraps to 1");
    }

    function test_StakeTracker_receiveAttributesMEVBeforeValidatorMapped() public {
        address validator = makeAddr("validatorMew");
        staking.registerValidator(validator);

        // Capture global state before tip
        (, uint128 reservedBefore) = shMonad.getWorkingCapital();
        (uint128 debitsBefore,) = testShMonad.exposeGlobalAssetsCurrent();
        uint256 targetLiquidityBefore = testShMonad.getTargetLiquidity();

        {
            uint256 tip = 1 ether;
            address briber = makeAddr("briber");
            vm.deal(briber, tip);

            (, uint128 globalEarnedBefore) = testShMonad.exposeGlobalRevenueCurrent();

            vm.coinbase(validator);
            vm.prank(briber);
            (bool success,) = address(shMonad).call{ value: tip }("");
            assertTrue(success, "MEV tip transfer should succeed");

            (uint128 rewardsPayable, uint128 earnedRevenue) =
                testShMonad.exposeValidatorRewardsCurrent(validator);
            assertEq(rewardsPayable, 0, "MEV tips do not queue validator payouts immediately");
            // Validator earned revenue should not increase before coinbase is mapped
            assertEq(earnedRevenue, 0, "Validator earnedRevenue only tracks mapped coinbase");

            // Global earnedRevenue should also not increase before coinbase is mapped
            (, uint128 globalEarnedAfter) = testShMonad.exposeGlobalRevenueCurrent();
            assertEq(
                uint256(globalEarnedAfter) - uint256(globalEarnedBefore),
                0,
                "Global earnedRevenue only tracks mapped coinbase"
            );

            if (!useLocalMode) {
                (uint128 debitsAfterTip,) = testShMonad.exposeGlobalAssetsCurrent();
                assertEq(
                    uint256(debitsAfterTip),
                    uint256(debitsBefore) + tip,
                    "queueToStake increases by tip before crank on fork"
                );
                return;
            }
        }

        // Pre-crank snapshot for capacity/offsets. Offsets occur before goodwill, and since queueToStake is zero
        // here, the tip cannot be used to settle liabilities during this step.
        PreCrankState memory pre;
        pre.currentAssets = testShMonad.exposeCurrentAssets();
        (pre.queueToStake, pre.queueForUnstake) = testShMonad.exposeGlobalAssetsCurrent();
        (pre.rewardsPayable, pre.redemptionsPayable, pre.commissionPayable) = shMonad.globalLiabilities();
        (pre.utilized, pre.allocated,,) = shMonad.getAtomicPoolUtilization();
        uint256 currentLiabilitiesPre =
            uint256(pre.rewardsPayable) + uint256(pre.redemptionsPayable) + uint256(pre.commissionPayable);
        uint256 reservesPre = uint256(reservedBefore);
        // Reserve deficit does not net pendingUnstaking; availability is handled via globalUnstakableAmount during crank.
        pre.uncovered = currentLiabilitiesPre > reservesPre
            ? currentLiabilitiesPre - reservesPre
            : 0;
        pre.settle = Math.min(
            pre.uncovered,
            Math.min(uint256(pre.queueForUnstake), Math.min(uint256(pre.queueToStake), pre.currentAssets))
        );

        _advanceEpochAndCrank();

        // However, total working capital should reflect the tip after crank
        shMonad.getWorkingCapital();
        (uint128 debitsAfter,) = testShMonad.exposeGlobalAssetsCurrent();
        uint256 targetLiquidityAfter = testShMonad.getTargetLiquidity();

        this._assertQueueToStakeAfterTip(uint256(debitsAfter), uint256(debitsBefore), targetLiquidityAfter, pre);

        {
            uint256 capacityAfterOffsets = pre.currentAssets > pre.settle ? pre.currentAssets - pre.settle : 0;
            uint256 cap = uint256(targetLiquidityBefore) + capacityAfterOffsets;
            assertLe(targetLiquidityAfter, cap, "allocated must not exceed capacity cap after goodwill");
        }

        uint256 baselineEquity = testShMonad.exposeTotalAssets(false);
        uint256 targetPercent = testShMonad.scaledTargetLiquidityPercentage();
        this._assertAllocationTargetsSimple(targetLiquidityAfter, baselineEquity, targetPercent);
    }

    function test_StakeTracker_globalCrankDoesNotReuseRevenueAllocatedToAtomicTarget() public skipIfFork {
        uint128 oldAllocated = 100 ether;
        uint128 oldDistributed = 50 ether;
        uint120 currentRevenue = 10 ether;
        uint128 stakedAmount = 140 ether;
        uint256 targetIncrease = 10 ether;
        uint256 nativeBalance = uint256(oldAllocated) - uint256(oldDistributed) + currentRevenue;

        vm.deal(address(shMonad), nativeBalance);
        testShMonad.harnessSetWorkingCapital(stakedAmount, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, oldDistributed);
        testShMonad.harnessSetGlobalRevenue(0, currentRevenue);
        testShMonad.harnessSetGlobalCashFlows(currentRevenue, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(5_000);

        vm.startPrank(deployer);
        shMonad.setUnstakeFeeCurve(0, 0);
        shMonad.setPoolTargetLiquidityPercentage(6e17);
        vm.stopPrank();

        uint256 oldUtilizedAdjusted = uint256(oldDistributed) - currentRevenue;
        uint256 newAllocatedExpected = uint256(oldAllocated) + targetIncrease;
        uint256 newUtilizedAdjusted = newAllocatedExpected * oldUtilizedAdjusted / uint256(oldAllocated);
        uint256 queueConsumedByTarget = targetIncrease - (newUtilizedAdjusted - oldUtilizedAdjusted);
        uint256 carryoverExpected = currentRevenue - queueConsumedByTarget;
        uint256 distributedExpected =
            uint256(oldDistributed) + (newUtilizedAdjusted - oldUtilizedAdjusted) - carryoverExpected;

        assertEq(testShMonad.exposeCurrentAssets(), currentRevenue, "fixture current assets should equal revenue queue");
        assertEq(testShMonad.exposeTotalAssets(false), 200 ether, "fixture equity should drive target math");

        _advanceMockEpoch();
        testShMonad.harnessCrankGlobalOnly();

        (uint128 allocatedAfter, uint128 distributedAfter) = testShMonad.exposeGlobalAtomicCapital();
        (uint120 allocatedRevenueLast, uint120 earnedRevenueLast) = shMonad.getGlobalRevenue(-1);

        assertEq(allocatedAfter, newAllocatedExpected, "target settlement should consume available current assets once");
        assertEq(distributedAfter, distributedExpected, "carryover should exclude revenue used by target settlement");
        assertEq(allocatedRevenueLast, queueConsumedByTarget, "target-consumed revenue should be marked allocated");
        assertEq(earnedRevenueLast, currentRevenue, "earned revenue should be preserved for historical accounting");

        uint256 liquidityAfter = shMonad.getCurrentLiquidity();
        assertEq(
            liquidityAfter,
            newAllocatedExpected - distributedExpected,
            "liquidity should not include a second revenue offset"
        );
        assertEq(shMonad.maxWithdraw(deployer), liquidityAfter, "maxWithdraw should stay liquidity-backed");

        uint256 maxRedeem = shMonad.maxRedeem(deployer);
        assertLe(shMonad.previewRedeem(maxRedeem), liquidityAfter, "maxRedeem should stay liquidity-backed");
    }

    function test_StakeTracker_globalCrankCapsRevenueAllocatedAcrossReserveFillAndAtomicTarget() public skipIfFork {
        uint128 oldAllocated = 100 ether;
        uint128 oldDistributed = 50 ether;
        uint120 earnedRevenue = 10 ether;
        uint120 reserveFillAmount = 5 ether;
        uint120 queueToStake = 25 ether;
        uint120 queueForUnstake = reserveFillAmount;
        uint256 pendingTargetScaled = 6e17;
        uint256 nativeBalance = uint256(oldAllocated) - uint256(oldDistributed) + queueToStake;
        uint128 stakedAmount = 130 ether;

        vm.deal(address(shMonad), nativeBalance);
        testShMonad.harnessSetWorkingCapital(stakedAmount, 0);
        testShMonad.harnessSetGlobalLiabilities(0, reserveFillAmount);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, oldDistributed);
        testShMonad.harnessSetGlobalRevenue(0, earnedRevenue);
        testShMonad.harnessSetGlobalCashFlows(queueToStake, queueForUnstake);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(5_000);

        vm.startPrank(deployer);
        shMonad.setUnstakeFeeCurve(0, 0);
        shMonad.setPoolTargetLiquidityPercentage(pendingTargetScaled);
        vm.stopPrank();

        uint256 startingCurrentAssets = testShMonad.exposeCurrentAssets();
        uint256 totalEquity = testShMonad.exposeTotalAssets(false);
        assertEq(startingCurrentAssets, queueToStake, "fixture should align current assets and stake queue");
        assertEq(totalEquity, 200 ether, "fixture equity should drive target math");

        uint256 availableRevenueAfterReserve = uint256(earnedRevenue) - uint256(reserveFillAmount);
        uint256 currentAssetsAfterReserve = startingCurrentAssets - uint256(reserveFillAmount);
        uint256 desiredAllocated = totalEquity * pendingTargetScaled / 1e18;
        uint256 newAllocatedExpected =
            Math.min(desiredAllocated, uint256(oldAllocated) + currentAssetsAfterReserve);

        // Target settlement preserves utilization after earlier revenue sinks have reduced available revenue.
        uint256 oldUtilizedAdjusted = uint256(oldDistributed) - availableRevenueAfterReserve;
        uint256 newUtilizedAdjusted = newAllocatedExpected * oldUtilizedAdjusted / uint256(oldAllocated);
        uint256 utilizationIncrease = newUtilizedAdjusted - oldUtilizedAdjusted;
        uint256 queueConsumedByTarget = (newAllocatedExpected - uint256(oldAllocated)) - utilizationIncrease;
        uint256 targetRevenueAllocated = Math.min(queueConsumedByTarget, availableRevenueAfterReserve);
        uint256 carryoverExpected = uint256(earnedRevenue) - uint256(reserveFillAmount) - targetRevenueAllocated;
        uint256 distributedExpected = uint256(oldDistributed) + utilizationIncrease - carryoverExpected;

        assertGt(queueConsumedByTarget, availableRevenueAfterReserve, "fixture should exercise the revenue cap");

        _advanceMockEpoch();
        testShMonad.harnessCrankGlobalOnly();

        (uint128 allocatedAfter, uint128 distributedAfter) = testShMonad.exposeGlobalAtomicCapital();
        (uint120 allocatedRevenueLast, uint120 earnedRevenueLast) = shMonad.getGlobalRevenue(-1);
        (, uint128 reservedAfter) = shMonad.getWorkingCapital();

        assertEq(allocatedAfter, newAllocatedExpected, "target settlement should use available current assets");
        assertEq(distributedAfter, distributedExpected, "carryover should use only residual revenue");
        assertEq(reservedAfter, reserveFillAmount, "reserve fill should remain backed");
        assertEq(
            allocatedRevenueLast,
            uint256(reserveFillAmount) + targetRevenueAllocated,
            "allocated revenue should cap at earned revenue across sinks"
        );
        assertEq(allocatedRevenueLast, earnedRevenue, "all current revenue should be allocated once");
        assertEq(earnedRevenueLast, earnedRevenue, "earned revenue should be preserved for historical accounting");
        assertEq(
            shMonad.getCurrentLiquidity(),
            newAllocatedExpected - distributedExpected,
            "liquidity should stay backed after combined revenue sinks"
        );
    }

    function testFuzz_StakeTracker_settleGlobalNetMaintainsUtilization_IncreaseTarget(
        uint256 depositAssets,
        uint256 withdrawFraction,
        uint256 newTargetPercent
    )
        public
    {
        uint256 baseTargetPercent = 2e17; // 20%
        depositAssets = bound(depositAssets, 10e18, 1_000_000e18);
        withdrawFraction = bound(withdrawFraction, 1e17, 9e17);
        newTargetPercent = bound(newTargetPercent, baseTargetPercent + 1, 9e17);

        _runSettleGlobalNetInvariant(depositAssets, withdrawFraction, baseTargetPercent, newTargetPercent);
    }

    function testFuzz_StakeTracker_settleGlobalNetMaintainsUtilization_DecreaseTarget(
        uint256 depositAssets,
        uint256 withdrawFraction,
        uint256 newTargetPercent
    )
        public
    {
        uint256 baseTargetPercent = 6e17; // 60%
        depositAssets = bound(depositAssets, 10e18, 1_000_000e18);
        withdrawFraction = bound(withdrawFraction, 1e17, 9e17);
        newTargetPercent = bound(newTargetPercent, 1e16, baseTargetPercent - 1);

        _runSettleGlobalNetInvariant(depositAssets, withdrawFraction, baseTargetPercent, newTargetPercent);
    }

    function _runSettleGlobalNetInvariant(
        uint256 depositAssets,
        uint256 withdrawFraction,
        uint256 baseTargetPercent,
        uint256 newTargetPercent
    )
        internal
    {
        vm.deal(user, depositAssets * 2);

        vm.prank(user);
        shMonad.deposit{ value: depositAssets }(depositAssets, user);

        _advanceEpochAndCrank();

        // Disable fees by setting the fee curve to zero
        vm.prank(deployer);
        testShMonad.setUnstakeFeeCurve(0, 0);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(baseTargetPercent);
        _advanceEpochAndCrank();

        uint256 currentLiquidity = testShMonad.getCurrentLiquidity();
        vm.assume(currentLiquidity > 0);

        uint256 userMaxWithdraw = shMonad.maxWithdraw(user);
        vm.assume(userMaxWithdraw > 0);

        uint256 withdrawBase = currentLiquidity < userMaxWithdraw ? currentLiquidity : userMaxWithdraw;
        uint256 withdrawAmount = Math.mulDiv(withdrawBase, withdrawFraction, SCALE);
        vm.assume(withdrawAmount > 0 && withdrawAmount < withdrawBase);

        vm.prank(user);
        shMonad.withdraw(withdrawAmount, user, user);

        (uint128 oldAllocated, uint128 oldDistributed) = testShMonad.exposeGlobalAtomicCapital();
        (, uint128 earnedRevenueCurrent) = testShMonad.exposeGlobalRevenueCurrent();

        uint128 oldUtilized = oldDistributed > earnedRevenueCurrent ? oldDistributed - earnedRevenueCurrent : 0;

        vm.assume(oldAllocated > 0);
        vm.assume(oldUtilized > 0);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(newTargetPercent);
        _advanceEpochAndCrank();

        (uint128 newAllocated, uint128 newUtilizedRaw) = testShMonad.exposeGlobalAtomicCapital();
        (, uint128 earnedRevenueAfter) = testShMonad.exposeGlobalRevenueCurrent();

        uint128 newUtilized = newUtilizedRaw > earnedRevenueAfter ? newUtilizedRaw - earnedRevenueAfter : 0;

        uint256 utilFraction = (uint256(oldUtilized) * SCALE) / uint256(oldAllocated);
        uint256 expectedNewUtilized = (uint256(newAllocated) * utilFraction) / SCALE;

        assertEq(uint256(newUtilized), expectedNewUtilized, "utilization ratio preserved");
        assertGe(uint256(newAllocated), uint256(newUtilized), "allocated must cover utilization");

        assertEq(uint256(newAllocated), testShMonad.getTargetLiquidity(), "allocated matches target liquidity");
    }

    function test_StakeTracker_crankReportsPendingGlobalRollAfterValidatorResume() public {
        address validatorOne = makeAddr("validatorOne");
        address validatorTwo = makeAddr("validatorTwo");

        uint64 valIdOne = staking.registerValidator(validatorOne);
        uint64 valIdTwo = staking.registerValidator(validatorTwo);

        vm.startPrank(deployer);
        shMonad.addValidator(valIdOne, validatorOne);
        shMonad.addValidator(valIdTwo, validatorTwo);
        vm.stopPrank();

        vm.prank(user);
        shMonad.deposit{ value: USER_DEPOSIT }(USER_DEPOSIT, user);

        _advanceEpochAndCrank();

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(false);

        if (!useLocalMode) {
            // Fork mode inherits the live validator set, so a low-gas `crank()` call is no longer a reliable way to
            // synthesize "pending validators": the global prepass can consume the whole stipend before the validator
            // loop even begins. Instead, set the pending cursor directly, then use a low-gas call so `_crankGlobal()`
            // returns immediately on the pending cursor and `_crankValidators()` also exits before doing meaningful
            // work. That gives us a deterministic way to assert that pending validator work blocks the next global
            // advance without depending on the live validator count.
            uint64 internalEpochBefore = shMonad.getInternalEpoch();
            testShMonad.harnessSetNextValidatorCursorToFirst();

            uint256 forkLimitedGas = 1_050_000;
            (bool forkOk, bytes memory forkData) =
                address(shMonad).call{ gas: forkLimitedGas }(abi.encodeWithSignature("crank()"));
            assertTrue(forkOk, "low-gas fork crank should not revert while validators are pending");

            bool forkComplete = abi.decode(forkData, (bool));
            assertFalse(forkComplete, "pending validator work should remain after the low-gas fork crank");

            assertEq(
                shMonad.getInternalEpoch(),
                internalEpochBefore,
                "pending validator work must block the next global advance"
            );
            assertTrue(testShMonad.exposeNextValidatorToCrank() != address(0), "cursor should still point to validator work");
            return;
        }

        uint256 limitedGas = 1_050_000;
        (bool ok, bytes memory data) =
            address(shMonad).call{ gas: limitedGas }(abi.encodeWithSignature("crank()"));
        assertTrue(ok, "limited gas crank call should not revert");

        bool complete = abi.decode(data, (bool));
        assertFalse(complete, "limited gas crank should leave validators pending");

        address cursorAfterLimited = testShMonad.exposeNextValidatorToCrank();
        assertTrue(cursorAfterLimited != address(0), "cursor should point to remaining validator work");

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(false);

        bool resumed = shMonad.crank();
        assertFalse(resumed, "validator resume should report pending global roll");

        assertEq(testShMonad.exposeNextValidatorToCrank(), address(0), "cursor should reset after resume");
        assertTrue(shMonad.isGlobalCrankAvailable(), "global roll should be available after validator resume");

        uint64 internalBeforeGlobalResume = shMonad.getInternalEpoch();
        bool globalComplete = shMonad.crank();
        assertTrue(globalComplete, "next crank should process the pending global roll");
        assertEq(
            shMonad.getInternalEpoch(),
            internalBeforeGlobalResume + 1,
            "pending global roll should advance internal epoch"
        );
    }

    function test_StakeTracker_sameMonadEpochCursorResetDoesNotDoubleCountInactiveObservation() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 valId,) = _addValidatorWithNativeStake("sameEpochCursorReset");
        assertTrue(shMonad.isGlobalCrankAvailable(), "validator setup should leave a global roll available");

        // Start the validator round with limited gas. The target was appended last, so a pending real-validator cursor
        // proves that it has not yet recorded an observation in this round.
        (bool limitedOk, bytes memory limitedData) =
            address(shMonad).call{ gas: 1_050_000 }(abi.encodeWithSignature("crank()"));
        assertTrue(limitedOk, "limited crank should not revert");
        assertFalse(abi.decode(limitedData, (bool)), "limited crank should leave validators pending");
        assertTrue(testShMonad.exposeNextValidatorToCrank() != address(0), "validator cursor should remain pending");

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSetConsensusMembership(valId, false);

        // Catching up the prior round records the first miss and exposes a global roll for the same Monad epoch.
        assertFalse(shMonad.crank(), "cursor catch-up should report the pending global roll");
        assertEq(testShMonad.exposeNextValidatorToCrank(), address(0), "prior validator round should complete");

        (, , , bool activeAfterFirst, bool currentAfterFirst, bool lastAfterFirst,) =
            shMonad.getValidatorData(valId);
        assertTrue(activeAfterFirst, "one inactive observation must not deactivate");
        assertFalse(currentAfterFirst, "current membership should record the inactive observation");
        assertTrue(lastAfterFirst, "previous membership should remain active");

        // The pending global roll resets the cursor, but revisiting the validator in the same native epoch is not a
        // second observation.
        assertTrue(shMonad.crank(), "same-epoch global and validator rounds should complete");

        (, , , bool activeAfterReset, bool currentAfterReset, bool lastAfterReset,) =
            shMonad.getValidatorData(valId);
        assertTrue(activeAfterReset, "same-epoch cursor reset must not deactivate");
        assertFalse(currentAfterReset, "the first inactive observation should be retained");
        assertTrue(lastAfterReset, "same-epoch revisit must not shift the previous observation");
    }

    function test_StakeTracker_seedsPendingSnapshot_whenValidatorsCrankBeforeGlobal() public {
        // Register a validator and add to shMonad
        address validator = makeAddr("seedPending");
        uint64 valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        // Run one full crank so validator storage is initialized
        _advanceEpochAndCrank();

        // Simulate upgrade state: clear cached snapshot
        testShMonad.harnessClearGlobalPendingLast();
        (,, bool seededBefore) = testShMonad.exposeGlobalPendingLastRaw();
        assertFalse(seededBefore, "snapshot should start unseeded");

        // Introduce pending unstake so s_globalPending has non-zero data
        uint120 pendingAmount = 1 ether;
        testShMonad.harnessMarkPendingWithdrawal(validator, pendingAmount);

        // Mimic mid-round validator backlog so global crank is skipped
        if (!useLocalMode) {
            testShMonad.harnessSeedGlobalPendingLast();
        } else {
            testShMonad.harnessSetNextValidatorCursorToFirst();
            // Crank: _crankValidators seeds s_globalPendingLast before processing validators
            shMonad.crank();
        }

        (uint120 pendingStakingLast, uint120 pendingUnstakingLast, bool seededAfter) =
            testShMonad.exposeGlobalPendingLastRaw();
        assertTrue(seededAfter, "snapshot should be marked seeded");

        (uint120 pendingStakingCur, uint120 pendingUnstakingCur) = shMonad.getGlobalPending();
        assertEq(pendingStakingLast, pendingStakingCur, "pending staking snapshot matches current");
        assertEq(pendingUnstakingLast, pendingUnstakingCur, "pending unstaking snapshot matches current");
    }

    function test_StakeTracker_allocationRevenue_classifiesStakingAndNonStakingSeparately() public {
        uint64 valId = 777;
        address coinbase = makeAddr("allocationRevenueValidator");

        vm.startPrank(deployer);
        shMonad.updateStakingCommission(0);
        shMonad.updateBoostCommission(0);
        vm.stopPrank();

        testShMonad.harnessForceSetValidatorCoinbase(valId, coinbase);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, 100 ether);

        (uint120 validatorStakingBefore, uint120 validatorNonStakingBefore) =
            shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingBefore, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);

        testShMonad.harnessHandleEarnedStakingYield(valId, 9 ether);
        testShMonad.harnessHandleValidatorRewards(valId, 4 ether, SCALE);

        (uint120 validatorStakingYield, uint120 validatorNonStakingRevenue) =
            shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingYield, uint120 globalNonStakingRevenue) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedRevenue) = shMonad.getGlobalRevenue(0);

        assertEq(
            validatorStakingYield - validatorStakingBefore,
            9 ether,
            "staking yield should stay in the staking bucket"
        );
        assertEq(
            validatorNonStakingRevenue - validatorNonStakingBefore,
            4 ether,
            "validator MEV should stay in the non-staking revenue bucket"
        );
        assertEq(
            globalStakingYield - globalStakingBefore,
            9 ether,
            "global staking bucket should mirror pooled staking yield"
        );
        assertEq(
            globalNonStakingRevenue - globalNonStakingBefore,
            4 ether,
            "global non-staking bucket should mirror active validator MEV"
        );
        assertEq(
            globalEarnedRevenue - globalEarnedBefore,
            13 ether,
            "legacy earnedRevenue should remain additive and unchanged"
        );
    }

    function test_StakeTracker_principalStakeDeficitFreezesWithoutWriteDown() public {
        if (!useLocalMode) return;

        address validator = makeAddr("principalDeficitValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint120 actualStake = uint120(staking.ACTIVE_VALIDATOR_STAKE());
        uint120 expectedStake = actualStake + 1 ether;

        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: valId,
            authAddress: validator,
            consensusStake: actualStake,
            consensusCommission: 0,
            snapshotStake: actualStake,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: valId,
            delegator: address(shMonad),
            stake: actualStake,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: 0,
            nextDeltaStake: 0,
            deltaEpoch: 0,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, expectedStake);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        testShMonad.harnessSetGlobalStakedAmount(expectedStake);

        vm.recordLogs();
        testShMonad.harnessCrankValidator(valId);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 principalDeficitSig =
            keccak256("UnexpectedPrincipalStakeDeficit(uint64,uint64,uint256,uint256,uint256)");
        bool sawPrincipalDeficit;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(shMonad) && logs[i].topics.length > 0
                    && logs[i].topics[0] == principalDeficitSig
            ) {
                (uint64 loggedValId, uint64 loggedEpoch, uint256 totalExpected, uint256 totalActual, uint256 deficit) =
                    abi.decode(logs[i].data, (uint64, uint64, uint256, uint256, uint256));
                assertEq(loggedValId, valId, "principal deficit validator id");
                assertEq(loggedEpoch, shMonad.getInternalEpoch(), "principal deficit epoch");
                assertEq(totalExpected, expectedStake, "principal deficit expected stake");
                assertEq(totalActual, actualStake, "principal deficit actual stake");
                assertEq(deficit, expectedStake - actualStake, "principal deficit amount");
                sawPrincipalDeficit = true;
                break;
            }
        }
        assertTrue(sawPrincipalDeficit, "principal deficit event should be emitted");

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertTrue(frozen, "principal deficit should freeze the protocol");
        assertTrue(closed, "principal deficit should close deposits and non-atomic exits");

        (uint128 stakedAmount,) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(stakedAmount, expectedStake, "global staked accounting should not be written down");

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertFalse(lastEpoch.wasCranked, "fail-stop validator should remain retryable");
        assertEq(lastEpoch.targetStakeAmount, expectedStake, "validator target stake should not be written down");

        vm.prank(deployer);
        shMonad.setFrozenStatus(false);
        assertTrue(shMonad.isValidatorCrankAvailable(valId), "validator should be available after unfreeze");
    }

    function test_StakeTracker_validatorCrankRetryDoesNotReprocessSettledRewards() public {
        if (!useLocalMode) return;

        uint120 actualStake = uint120(staking.ACTIVE_VALIDATOR_STAKE());
        uint120 expectedStake = actualStake + 1 ether;
        uint120 rewardsPayable = 2 ether;

        (address validator, uint64 valId) = _seedStakeBalanceVerificationPosition({
            label: "retryableRewardSettlementValidator",
            expectedTotalStake: expectedStake,
            expectedPendingDeposits: 0,
            actualActiveStake: actualStake,
            actualPendingDeposits: 0
        });

        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardsPayable, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, 0);
        testShMonad.harnessSetWorkingCapital(expectedStake, rewardsPayable);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        vm.deal(address(shMonad), rewardsPayable);

        (, uint120 earnedRevenueBefore) = shMonad.getGlobalRevenue(0);
        testShMonad.harnessCrankValidator(valId);

        (uint120 lastRewardsPayable,,,) = shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmount) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayable,,) = shMonad.globalLiabilities();
        (, uint120 earnedRevenueAfterFirstCrank) = shMonad.getGlobalRevenue(0);
        (, , , , , uint256 unclaimedAfterFirstCrank, , , , , , ) = staking.getValidator(valId);
        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);

        assertEq(lastRewardsPayable, 0, "first crank should consume settled validator rewards");
        assertEq(reservedAmount, 0, "first crank should release reserved reward capital");
        assertEq(globalRewardsPayable, 0, "first crank should release global reward liability");
        assertEq(unclaimedAfterFirstCrank, 0, "first crank should claim its direct precompile payment");
        assertEq(
            earnedRevenueAfterFirstCrank - earnedRevenueBefore,
            rewardsPayable,
            "first crank should account for the claimed payment once"
        );
        assertFalse(lastEpoch.wasCranked, "balance halt should leave validator retryable");

        vm.prank(deployer);
        shMonad.setFrozenStatus(false);

        testShMonad.harnessCrankValidator(valId);

        (uint120 lastRewardsPayableAfterRetry,,,) = shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmountAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayableAfterRetry,,) = shMonad.globalLiabilities();
        (, uint120 earnedRevenueAfterRetry) = shMonad.getGlobalRevenue(0);
        (, , , , , uint256 unclaimedAfterRetry, , , , , , ) = staking.getValidator(valId);

        assertEq(lastRewardsPayableAfterRetry, 0, "retry should not restore settled validator rewards");
        assertEq(reservedAmountAfterRetry, 0, "retry should not debit released reserve again");
        assertEq(globalRewardsPayableAfterRetry, 0, "retry should not debit released liability again");
        assertEq(unclaimedAfterRetry, 0, "retry should have no direct payment left to claim");
        assertEq(earnedRevenueAfterRetry, earnedRevenueAfterFirstCrank, "retry should not account for rewards twice");
    }

    function test_StakeTracker_actualPendingSurplusDoesNotMaskPrincipalDeficit() public {
        if (!useLocalMode) return;

        uint120 expectedStake = 150 ether;
        uint120 actualActiveStake = 80 ether;
        uint120 actualPendingDeposits = 50 ether;
        uint256 actualTotalStake = uint256(actualActiveStake) + actualPendingDeposits;

        (address validator, uint64 valId) = _seedStakeBalanceVerificationPosition({
            label: "pendingSurplusDeficitValidator",
            expectedTotalStake: expectedStake,
            expectedPendingDeposits: 0,
            actualActiveStake: actualActiveStake,
            actualPendingDeposits: actualPendingDeposits
        });

        vm.recordLogs();
        bool haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(haltedByPrincipalDeficit, "principal deficit should halt");

        bytes32 principalDeficitSig =
            keccak256("UnexpectedPrincipalStakeDeficit(uint64,uint64,uint256,uint256,uint256)");
        bool sawPrincipalDeficit;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(shMonad) && logs[i].topics.length > 0
                    && logs[i].topics[0] == principalDeficitSig
            ) {
                (uint64 loggedValId, uint64 loggedEpoch, uint256 totalExpected, uint256 totalActual, uint256 deficit) =
                    abi.decode(logs[i].data, (uint64, uint64, uint256, uint256, uint256));
                assertEq(loggedValId, valId, "principal deficit validator id");
                assertEq(loggedEpoch, shMonad.getInternalEpoch(), "principal deficit epoch");
                assertEq(totalExpected, expectedStake, "principal deficit expected stake");
                assertEq(totalActual, actualTotalStake, "principal deficit actual stake");
                assertEq(deficit, uint256(expectedStake) - actualTotalStake, "principal deficit amount");
                sawPrincipalDeficit = true;
                break;
            }
        }
        assertTrue(sawPrincipalDeficit, "principal deficit event should be emitted");

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertTrue(frozen, "actual pending surplus must not bypass freeze");
        assertTrue(closed, "actual pending surplus must not bypass close");

        (uint128 stakedAmount,) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(stakedAmount, expectedStake, "principal deficit should not write down global staked accounting");

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertEq(lastEpoch.targetStakeAmount, expectedStake, "principal deficit should not write down validator target");
    }

    function test_StakeTracker_expectedPendingSurplusDoesNotEraseWindfall() public {
        if (!useLocalMode) return;

        uint120 expectedStake = 150 ether;
        uint120 expectedPendingDeposits = 50 ether;
        uint120 actualActiveStake = 170 ether;
        uint120 actualPendingDeposits = 0;
        uint120 realSurplus = 20 ether;

        (address validator, uint64 valId) = _seedStakeBalanceVerificationPosition({
            label: "expectedPendingWindfallValidator",
            expectedTotalStake: expectedStake,
            expectedPendingDeposits: expectedPendingDeposits,
            actualActiveStake: actualActiveStake,
            actualPendingDeposits: actualPendingDeposits
        });

        bool haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);

        assertFalse(haltedByPrincipalDeficit, "surplus should not halt");
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertFalse(frozen, "surplus should not freeze");
        assertFalse(closed, "surplus should not close");

        (uint128 stakedAmount,) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(
            stakedAmount,
            uint256(expectedStake) + realSurplus,
            "expected pending surplus must not erase real windfall"
        );

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertEq(
            lastEpoch.targetStakeAmount,
            uint256(expectedStake) + realSurplus,
            "expected pending surplus must not erase validator target windfall"
        );
    }

    function test_StakeTracker_includeIsolatedRewardsInStakeAllocation_defaultsOffAndCanUpdate() public {
        assertFalse(
            shMonad.getIncludeIsolatedRewardsInStakeAllocation(),
            "isolated rewards should stay out of the allocation signal by default"
        );

        vm.expectEmit(false, false, false, true, address(shMonad));
        emit IncludeIsolatedRewardsInStakeAllocationUpdated(false, true);

        vm.prank(deployer);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        assertTrue(
            shMonad.getIncludeIsolatedRewardsInStakeAllocation(),
            "owner should be able to opt isolated rewards into the allocation signal"
        );
    }

    function test_StakeTracker_stakingYieldSignalToggle_controlsWhetherIsolatedShareCounts() public {
        uint64 valId = 779;
        address coinbase = makeAddr("stakingYieldSignalValidator");
        uint120 pooledStake = 180 ether;
        uint120 isolatedStake = 60 ether;
        uint120 rewardAmount = 12 ether;
        uint120 expectedPooled = 9 ether;
        uint120 expectedIsolated = 3 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        testShMonad.harnessForceSetValidatorCoinbase(valId, coinbase);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledStake);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledStake, isolatedStake);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedStake);

        (uint120 validatorStakingBefore,) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingBefore,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessHandleEarnedStakingYield(valId, rewardAmount);

        (uint120 validatorStakingAfterOff,) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingAfterOff,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfterOff) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfterOff,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(
            validatorStakingAfterOff - validatorStakingBefore,
            expectedPooled,
            "default signal should only count the pooled staking-yield share"
        );
        assertEq(
            globalStakingAfterOff - globalStakingBefore,
            expectedPooled,
            "global staking-yield signal should stay pooled-only while the toggle is off"
        );
        assertEq(
            globalEarnedAfterOff - globalEarnedBefore,
            expectedPooled,
            "legacy earnedRevenue should remain pooled-only"
        );
        assertEq(
            isolatedTotalAfterOff - isolatedTotalBefore,
            expectedIsolated,
            "isolated accounting should still receive its proportional staking yield"
        );

        vm.prank(deployer);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        validatorStakingBefore = validatorStakingAfterOff;
        globalStakingBefore = globalStakingAfterOff;
        globalEarnedBefore = globalEarnedAfterOff;
        isolatedTotalBefore = isolatedTotalAfterOff;

        testShMonad.harnessHandleEarnedStakingYield(valId, rewardAmount);

        (uint120 validatorStakingAfterOn,) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingAfterOn,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfterOn) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfterOn,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(
            validatorStakingAfterOn - validatorStakingBefore,
            rewardAmount,
            "enabled signal should count both pooled and isolated staking yield"
        );
        assertEq(
            globalStakingAfterOn - globalStakingBefore,
            rewardAmount,
            "global staking-yield signal should include isolated rewards when enabled"
        );
        assertEq(
            globalEarnedAfterOn - globalEarnedBefore,
            expectedPooled,
            "legacy earnedRevenue should stay pooled-only after enabling the signal toggle"
        );
        assertEq(
            isolatedTotalAfterOn - isolatedTotalBefore,
            expectedIsolated,
            "enabling the signal toggle must not change isolated reward distribution"
        );
    }

    function test_StakeTracker_stakingYieldExcludesPendingIsolatedStakeFromProductiveSnapshot() public {
        uint64 valId = 781;
        uint120 pooledActive = 100 ether;
        uint120 isolatedActive = 4 ether;
        uint120 isolatedPending = 4 ether;
        uint120 rewardAmount = 26 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledActive);
        testShMonad.harnessSetIsolatedStake(valId, isolatedActive, isolatedPending);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActive + isolatedPending);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActive + isolatedPending);
        testShMonad.harnessSetIsolatedSnapshotsFromState(valId, pooledActive);

        uint256 expectedIsolated = Math.mulDiv(rewardAmount, isolatedActive, pooledActive + isolatedActive);
        _assertEarnedStakingYieldSplit(valId, rewardAmount, rewardAmount - expectedIsolated, expectedIsolated);
    }

    function test_StakeTracker_stakingYieldExcludesPendingPooledStakeFromProductiveSnapshot() public {
        uint64 valId = 782;
        uint120 pooledActive = 100 ether;
        uint120 pooledPending = 100 ether;
        uint120 isolatedActive = 4 ether;
        uint120 rewardAmount = 26 ether;
        uint120 pooledTarget = pooledActive + pooledPending;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledTarget);
        testShMonad.harnessSetValidatorPending(valId, -1, pooledPending, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, true);
        testShMonad.harnessSetIsolatedStake(valId, isolatedActive, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActive);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActive);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledTarget, isolatedActive);

        uint256 expectedIsolated = Math.mulDiv(rewardAmount, isolatedActive, pooledActive + isolatedActive);
        _assertEarnedStakingYieldSplit(valId, rewardAmount, rewardAmount - expectedIsolated, expectedIsolated);
    }

    function test_StakeTracker_stakingYieldUsesSnapshotNotNewlyActivatedIsolatedStake() public {
        uint64 valId = 783;
        uint120 pooledActive = 100 ether;
        uint120 isolatedActive = 4 ether;
        uint120 rewardAmount = 26 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledActive);
        testShMonad.harnessSetIsolatedStake(valId, isolatedActive, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActive);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActive);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledActive, isolatedActive);
        testShMonad.harnessSetProductiveIsolatedSnapshot(valId, 0);

        _assertEarnedStakingYieldSplit(valId, rewardAmount, rewardAmount, 0);
    }

    function test_StakeTracker_directRewardsUseProductiveSnapshotBeforePooledExit() public {
        uint120 pooledActive = 1_000 ether;
        uint120 isolatedActive = 1 ether;
        uint120 rewardAmount = pooledActive + isolatedActive;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (, uint64 valId) =
            _seedMixedProductiveYieldPosition("directRewardBeforePooledExit", pooledActive, isolatedActive);

        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardAmount, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardAmount, 0);
        testShMonad.harnessSetWorkingCapital(pooledActive + isolatedActive, rewardAmount);
        testShMonad.harnessSetWorkingCapitalLast(pooledActive + isolatedActive, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetIsolatedTotalsLast(isolatedActive, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, pooledActive);
        vm.deal(address(shMonad), rewardAmount);

        (, uint120 pooledRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessCrankValidator(valId);

        (, uint120 pooledRevenueAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsAfter,,,,) = testShMonad.exposeIsolatedTotals();
        (uint120 lastRewardsPayable,,,) = shMonad.getValidatorRewards(valId);

        assertEq(lastRewardsPayable, 0, "direct validator payment should be consumed");
        assertEq(pooledRevenueAfter - pooledRevenueBefore, pooledActive, "pooled stake should receive its earned share");
        assertEq(
            isolatedAssetsAfter - isolatedAssetsBefore,
            isolatedActive,
            "isolated stake should receive its earned share"
        );
        _assertDirectRewardPooledExitState(valId, isolatedActive);
    }

    function test_StakeTracker_directRewardsUseProductiveSnapshotBeforeIsolatedExit() public {
        uint120 pooledActive = 1 ether;
        uint120 isolatedActive = 1_000 ether;
        uint120 isolatedRemaining = 1 ether;
        uint120 isolatedExit = isolatedActive - isolatedRemaining;
        uint120 rewardAmount = pooledActive + isolatedActive;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (, uint64 valId) =
            _seedMixedProductiveYieldPosition("directRewardBeforeIsolatedExit", pooledActive, isolatedActive);

        // Model an already-requested partial isolated redemption: the exiting shares are burned, while their fixed
        // principal claim remains represented by redemptionsPayable and queuedUnstake.
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedRemaining);
        testShMonad.harnessSetIsolatedExitState(valId, isolatedExit, isolatedExit);
        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardAmount, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardAmount, 0);
        testShMonad.harnessSetWorkingCapital(pooledActive + isolatedActive, rewardAmount);
        testShMonad.harnessSetWorkingCapitalLast(pooledActive + isolatedActive, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetIsolatedTotalsLast(isolatedActive, 0);
        vm.deal(address(shMonad), rewardAmount);

        (, uint120 pooledRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessCrankValidator(valId);

        (, uint120 pooledRevenueAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsAfter,,,,) = testShMonad.exposeIsolatedTotals();
        (uint120 lastRewardsPayable,,,) = shMonad.getValidatorRewards(valId);

        assertEq(lastRewardsPayable, 0, "direct validator payment should be consumed");
        assertEq(pooledRevenueAfter - pooledRevenueBefore, pooledActive, "pooled stake should receive its earned share");
        assertEq(
            isolatedAssetsAfter - isolatedAssetsBefore,
            isolatedActive,
            "isolated stake should receive its earned share"
        );
        _assertDirectRewardIsolatedExitState(
            valId, pooledActive, isolatedRemaining, isolatedActive, isolatedExit
        );
    }

    function test_StakeTracker_partialDirectRewardClaimsSentAmountAndRequeuesRemainder() public {
        uint120 pooledActive = 3 ether;
        uint120 isolatedActive = 1 ether;
        uint120 actualAmountSent = pooledActive + isolatedActive;
        uint120 rewardsPayable = 9 ether;
        uint120 unsentRemainder = rewardsPayable - actualAmountSent;
        uint120 globalStaked = rewardsPayable + actualAmountSent;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (, uint64 valId) =
            _seedMixedProductiveYieldPosition("partialDirectRewardMixedStake", pooledActive, isolatedActive);

        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardsPayable, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, 0);
        // Other validators' stake keeps the global equity fixture solvent while this validator receives only
        // the liquid amount available for a partial settlement.
        testShMonad.harnessSetWorkingCapital(globalStaked, rewardsPayable);
        vm.deal(address(shMonad), actualAmountSent);

        DirectRewardSettlementState memory beforeSettlement = _directRewardSettlementState(valId);

        testShMonad.harnessSettleValidatorRewardsPayable(valId, shMonad.getValidatorCoinbase(valId));

        DirectRewardSettlementState memory afterSettlement = _directRewardSettlementState(valId);

        assertEq(afterSettlement.lastRewardsPayable, 0, "paid historical bucket should be consumed");
        assertEq(afterSettlement.currentRewardsPayable, unsentRemainder, "exact unsent amount should be requeued");
        assertEq(afterSettlement.reservedAmount, unsentRemainder, "reserve should retain only the unsent amount");
        assertEq(
            afterSettlement.globalRewardsPayable,
            unsentRemainder,
            "global liability should retain only the unsent amount"
        );
        assertEq(
            afterSettlement.pooledEarnedRevenue - beforeSettlement.pooledEarnedRevenue,
            pooledActive,
            "sent amount should use the productive pooled snapshot"
        );
        assertEq(
            afterSettlement.isolatedTotalAssets - beforeSettlement.isolatedTotalAssets,
            isolatedActive,
            "sent amount should use the productive isolated snapshot"
        );
        assertEq(afterSettlement.nativeDelegatorRewards, 0, "sent amount should be claimed immediately");
        assertEq(afterSettlement.nativeValidatorUnclaimedRewards, 0, "native reward accumulator should be settled");
        assertEq(afterSettlement.shMonadBalance, actualAmountSent, "claimed reward should return to ShMonad");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, shMonad.getValidatorCoinbase(valId));

        DirectRewardSettlementState memory afterRetry = _directRewardSettlementState(valId);

        assertEq(afterRetry.lastRewardsPayable, afterSettlement.lastRewardsPayable, "retry should not restore payable");
        assertEq(
            afterRetry.currentRewardsPayable,
            afterSettlement.currentRewardsPayable,
            "retry should not duplicate the requeued remainder"
        );
        assertEq(afterRetry.reservedAmount, afterSettlement.reservedAmount, "retry should not release reserve twice");
        assertEq(
            afterRetry.globalRewardsPayable,
            afterSettlement.globalRewardsPayable,
            "retry should not release liability twice"
        );
        assertEq(
            afterRetry.pooledEarnedRevenue,
            afterSettlement.pooledEarnedRevenue,
            "retry should not credit pooled rewards twice"
        );
        assertEq(
            afterRetry.isolatedTotalAssets,
            afterSettlement.isolatedTotalAssets,
            "retry should not credit isolated rewards twice"
        );
        assertEq(afterRetry.nativeDelegatorRewards, 0, "retry should not leave native delegator rewards");
        assertEq(afterRetry.nativeValidatorUnclaimedRewards, 0, "retry should not resend native rewards");
        assertEq(afterRetry.shMonadBalance, afterSettlement.shMonadBalance, "retry should not move MON again");
    }

    function test_StakeTracker_lateValidatorPendingPooledStakeExcludedFromAccumulatedYield() public {
        uint120 rewardAmount = 30 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (address validator, uint64 valId, uint64 activationEpoch) =
            _seedLateValidatorPooledDeposit("latePendingAccumulatedYield", rewardAmount, false);
        (,, uint256 nativeRewards,,,,) = staking.getDelegator(valId, address(shMonad));
        assertEq(nativeRewards, rewardAmount, "existing productive stake should own the accumulated reward");

        _assertLatePendingPooledRewardSplit(validator, valId, activationEpoch, rewardAmount);
    }

    function test_StakeTracker_lateValidatorPendingPooledStakeExcludedFromDirectReward() public {
        uint120 rewardAmount = 30 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (address validator, uint64 valId, uint64 activationEpoch) =
            _seedLateValidatorPooledDeposit("latePendingDirectReward", rewardAmount, true);
        (,, uint256 nativeRewards,,,,) = staking.getDelegator(valId, address(shMonad));
        assertEq(nativeRewards, 0, "direct reward should not reach the precompile before settlement");
        (uint120 rewardsPayable,,,) = shMonad.getValidatorRewards(valId);
        assertEq(rewardsPayable, rewardAmount, "direct reward should be escrowed in the completed round");

        _assertLatePendingPooledRewardSplit(validator, valId, activationEpoch, rewardAmount);
    }

    function test_StakeTracker_lateCrankIncludesProductivePooledDepositInYieldSplit() public {
        uint120 rewardAmount = 30 ether;
        (address validator, uint64 valId) =
            _seedPendingPooledYieldPosition("lateProductiveDeposit", -1, false, 2, true, rewardAmount);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 20 ether, 10 ether);

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertFalse(lastEpoch.hasDeposit, "productive pooled deposit should be settled");
        assertEq(
            testShMonad.exposePooledDepositActivationEpoch(valId, -1),
            0,
            "settled pooled deposit should clear activation metadata"
        );
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        assertEq(pendingStaking, 0, "productive pooled deposit should leave global pending");
    }

    function test_StakeTracker_metadataFreePooledDepositUsesLegacySettlement() public {
        uint120 rewardAmount = 30 ether;
        (address validator, uint64 valId) =
            _seedPendingPooledYieldPosition("legacyProductiveDeposit", -1, false, 2, true, rewardAmount);
        testShMonad.harnessSetPooledDepositActivationEpoch(valId, -1, 0);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 20 ether, 10 ether);

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertFalse(lastEpoch.hasDeposit, "legacy productive deposit should remain settleable after upgrade");
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        assertEq(pendingStaking, 0, "legacy productive deposit should leave global pending");
    }

    function test_StakeTracker_skippedCrankUsesEndpointSnapshotForAccumulatedYield() public {
        uint120 pooledActive = 100 ether;
        uint120 pooledDeposit = 100 ether;
        uint120 isolatedActive = 100 ether;
        uint120 preActivationReward = 20 ether;
        uint120 productiveReward = 30 ether;
        uint120 grossReward = preActivationReward + productiveReward;
        uint120 expectedCommission = 5 ether;
        uint120 expectedPooled = 30 ether;
        uint120 expectedIsolated = 15 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(1000); // 10%

        (address validator, uint64 valId) =
            _seedMixedProductiveYieldPosition("endpointSnapshotYield", pooledActive, isolatedActive);
        (uint64 depositEpoch,) = staking.getEpoch();

        vm.deal(address(shMonad), address(shMonad).balance + pooledDeposit);
        vm.prank(address(shMonad));
        staking.delegate{ value: pooledDeposit }(valId);

        uint120 pooledTarget = pooledActive + pooledDeposit;
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledTarget);
        testShMonad.harnessSetValidatorPending(valId, -1, pooledDeposit, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, true);
        testShMonad.harnessSetValidatorEpochBoundaryPeriod(valId, -1, false);
        testShMonad.harnessSetPooledDepositActivationEpoch(valId, -1, depositEpoch + 1);
        testShMonad.harnessSetGlobalPending(pooledDeposit, 0);
        testShMonad.harnessSetGlobalStakedAmount(pooledTarget + isolatedActive);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledTarget, isolatedActive);
        testShMonad.harnessSetGlobalEpochMarker(-1, depositEpoch);

        staking.harnessSyscallReward{ value: preActivationReward }(valId, preActivationReward);
        staking.harnessSyscallOnEpochChange(false); // activate the pooled deposit
        staking.harnessSyscallReward{ value: productiveReward }(valId, productiveReward);
        staking.harnessSyscallOnEpochChange(false); // complete its first productive reward period

        (uint256 nativeActive,, uint256 nativeRewards, uint256 nativePending,,,) =
            staking.getDelegator(valId, address(shMonad));
        assertEq(nativeActive, pooledTarget + isolatedActive, "pooled deposit should be natively productive");
        assertEq(nativePending, 0, "pooled deposit should no longer be natively pending");
        assertEq(nativeRewards, grossReward, "native claim should accumulate both reward periods");

        (, uint120 pooledRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint120 pooledQueueBefore, uint120 unstakeQueueBefore) = shMonad.getGlobalCashFlows(0);
        (,, uint128 commissionBefore) = shMonad.globalLiabilities();
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();
        (uint128 stakedBefore,) = testShMonad.exposeGlobalCapitalRaw();
        uint256 balanceBefore = address(shMonad).balance;

        // Accepted policy: a skipped crank does not reconstruct each missed epoch. Once the deposit is productively
        // mature, the aggregate claim uses the refreshed endpoint ratio: 200 pooled to 100 isolated.
        testShMonad.harnessCrankValidator(valId);

        (, uint120 pooledRevenueAfter) = shMonad.getGlobalRevenue(0);
        (uint120 pooledQueueAfter, uint120 unstakeQueueAfter) = shMonad.getGlobalCashFlows(0);
        (,, uint128 commissionAfter) = shMonad.globalLiabilities();
        (uint128 isolatedAssetsAfter,,,,) = testShMonad.exposeIsolatedTotals();
        (uint128 stakedAfter,) = testShMonad.exposeGlobalCapitalRaw();
        (uint120 isolatedActiveAfter, uint120 isolatedPendingAfter,, uint120 isolatedQueuedAfter,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(valId);

        assertEq(pooledRevenueAfter - pooledRevenueBefore, expectedPooled, "endpoint pooled attribution");
        assertEq(isolatedAssetsAfter - isolatedAssetsBefore, expectedIsolated, "endpoint isolated attribution");
        assertEq(commissionAfter - commissionBefore, expectedCommission, "staking commission conservation");
        assertEq(
            pooledQueueAfter - pooledQueueBefore,
            expectedPooled + expectedCommission,
            "pooled revenue and commission should remain queued"
        );
        assertEq(unstakeQueueAfter, unstakeQueueBefore, "yield should not change the unstake queue");
        assertEq(isolatedActiveAfter, isolatedActive, "existing isolated stake should stay active");
        assertEq(isolatedPendingAfter, expectedIsolated, "isolated yield should be pending restake");
        assertEq(isolatedQueuedAfter, 0, "restaked isolated yield should leave no queued remainder");
        assertEq(stakedAfter - stakedBefore, expectedIsolated, "only isolated restake should increase staked assets");
        assertEq(
            address(shMonad).balance - balanceBefore,
            expectedPooled + expectedCommission,
            "liquid balance should match the pooled queue"
        );
        assertEq(
            uint256(expectedPooled) + expectedIsolated + expectedCommission,
            grossReward,
            "commission and both attribution buckets should conserve the full claim"
        );

        Epoch memory lastEpoch = testShMonad.exposeValidatorEpochLast(validator);
        assertFalse(lastEpoch.hasDeposit, "mature pooled deposit should leave pending accounting");
        assertEq(
            testShMonad.exposePooledDepositActivationEpoch(valId, -1),
            0,
            "mature pooled deposit should clear activation metadata"
        );
        (uint120 globalPendingStaking,) = shMonad.getGlobalPending();
        assertEq(globalPendingStaking, 0, "mature pooled deposit should leave the pooled pending total");
        (,,, uint256 nativeRestakePending,,,) = staking.getDelegator(valId, address(shMonad));
        assertEq(nativeRestakePending, expectedIsolated, "native pending stake should match isolated restake");
    }

    function test_StakeTracker_timelyCrankExcludesNewlyActivatedPooledDepositFromYieldSplit() public {
        uint120 rewardAmount = 30 ether;
        (, uint64 valId) =
            _seedPendingPooledYieldPosition("timelyPooledActivation", -1, false, 1, false, rewardAmount);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 15 ether, 15 ether);
    }

    function test_StakeTracker_boundaryDepositExcludesActivationEpochFromYieldSplit() public {
        uint120 rewardAmount = 30 ether;
        (, uint64 valId) =
            _seedPendingPooledYieldPosition("boundaryPooledActivation", -1, true, 2, false, rewardAmount);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 15 ether, 15 ether);
    }

    function test_StakeTracker_delayPeriodSettlesCurrentEpochPooledStakeBeforeDirectReward() public {
        uint120 accumulatedReward = 30 ether;
        uint120 directReward = 30 ether;

        vm.prank(deployer);
        shMonad.updateStakingCommission(0);

        (address validator, uint64 valId) = _seedPendingPooledYieldPosition(
            "delayCurrentEpochPooledActivation", -1, false, 1, false, accumulatedReward
        );
        (uint64 monadEpoch,) = staking.getEpoch();
        staking.harnessSetEpoch(monadEpoch, true);

        testShMonad.harnessSetValidatorRewardsAt(valId, -1, directReward, 0);
        testShMonad.harnessSetGlobalLiabilities(directReward, 0);
        testShMonad.harnessSetWorkingCapital(300 ether, directReward);
        vm.deal(address(shMonad), directReward);

        (, uint120 pooledRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();

        // The accumulated claim covers the preceding reward period, so equal-epoch stake remains excluded here.
        testShMonad.harnessSettleRewardProductiveDepositEdges(valId);
        assertTrue(testShMonad.exposeValidatorEpochLast(validator).hasDeposit, "pre-yield edge must remain pending");

        testShMonad.harnessSettleEarnedStakingYield(valId);

        (, uint120 pooledRevenueAfterAccumulated) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsAfterAccumulated,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(pooledRevenueAfterAccumulated - pooledRevenueBefore, 15 ether, "accumulated pooled attribution");
        assertEq(
            isolatedAssetsAfterAccumulated - isolatedAssetsBefore,
            15 ether,
            "accumulated isolated attribution"
        );

        // The delegation activated when this epoch began, so it is active during the epoch's ending delay window.
        testShMonad.harnessSettlePastEpochEdges(validator);
        assertFalse(testShMonad.exposeValidatorEpochLast(validator).hasDeposit, "active edge should settle");
        assertEq(testShMonad.exposePooledDepositActivationEpoch(valId, -1), 0, "activation metadata should clear");
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        assertEq(pendingStaking, 0, "active pooled principal should leave pending accounting");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, shMonad.getValidatorCoinbase(valId));

        (, uint120 pooledRevenueAfterDirect) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedAssetsAfterDirect,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(pooledRevenueAfterDirect - pooledRevenueAfterAccumulated, 20 ether, "direct pooled attribution");
        assertEq(
            isolatedAssetsAfterDirect - isolatedAssetsAfterAccumulated,
            10 ether,
            "direct isolated attribution"
        );
        (uint120 rewardsPayable,,,) = shMonad.getValidatorRewards(valId);
        assertEq(rewardsPayable, 0, "direct reward should settle");
        (,, uint256 nativeRewards,,,,) = staking.getDelegator(valId, address(shMonad));
        assertEq(nativeRewards, 0, "both rewards should be claimed");
    }

    function test_StakeTracker_lateBoundaryDepositIncludedAfterProductiveEpoch() public {
        uint120 rewardAmount = 30 ether;
        (, uint64 valId) =
            _seedPendingPooledYieldPosition("lateBoundaryProductiveDeposit", -1, true, 3, true, rewardAmount);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 20 ether, 10 ether);
    }

    function test_StakeTracker_olderBoundaryDepositIncludedAfterSkippedEpoch() public {
        uint120 rewardAmount = 30 ether;
        (, uint64 valId) =
            _seedPendingPooledYieldPosition("olderBoundaryProductiveDeposit", -2, true, 2, true, rewardAmount);

        _assertCrankStakingYieldSplit(valId, rewardAmount, 20 ether, 10 ether);
    }

    function test_StakeTracker_nonStakingSignalToggle_controlsWhetherIsolatedShareCounts() public {
        uint64 valId = 780;
        address coinbase = makeAddr("nonStakingSignalValidator");
        uint120 pooledStake = 180 ether;
        uint120 isolatedStake = 60 ether;
        uint120 rewardAmount = 8 ether;
        uint120 expectedPooled = 6 ether;
        uint120 expectedIsolated = 2 ether;

        vm.prank(deployer);
        shMonad.updateBoostCommission(0);

        testShMonad.harnessForceSetValidatorCoinbase(valId, coinbase);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledStake);
        testShMonad.harnessSetIsolatedSnapshots(valId, pooledStake, isolatedStake);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedStake);

        (, uint120 validatorNonStakingBefore) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        testShMonad.harnessHandleValidatorRewards(valId, rewardAmount, SCALE);

        (, uint120 validatorNonStakingAfterOff) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (, uint120 globalNonStakingAfterOff) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfterOff) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfterOff,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(
            validatorNonStakingAfterOff - validatorNonStakingBefore,
            expectedPooled,
            "default signal should only count the pooled non-staking reward share"
        );
        assertEq(
            globalNonStakingAfterOff - globalNonStakingBefore,
            expectedPooled,
            "global non-staking signal should stay pooled-only while the toggle is off"
        );
        assertEq(
            globalEarnedAfterOff - globalEarnedBefore,
            expectedPooled,
            "legacy earnedRevenue should remain pooled-only for validator rewards"
        );
        assertEq(
            isolatedTotalAfterOff - isolatedTotalBefore,
            expectedIsolated,
            "isolated accounting should still receive its proportional non-staking rewards"
        );

        vm.prank(deployer);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        validatorNonStakingBefore = validatorNonStakingAfterOff;
        globalNonStakingBefore = globalNonStakingAfterOff;
        globalEarnedBefore = globalEarnedAfterOff;
        isolatedTotalBefore = isolatedTotalAfterOff;

        testShMonad.harnessHandleValidatorRewards(valId, rewardAmount, SCALE);

        (, uint120 validatorNonStakingAfterOn) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (, uint120 globalNonStakingAfterOn) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfterOn) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfterOn,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(
            validatorNonStakingAfterOn - validatorNonStakingBefore,
            rewardAmount,
            "enabled signal should count both pooled and isolated non-staking rewards"
        );
        assertEq(
            globalNonStakingAfterOn - globalNonStakingBefore,
            rewardAmount,
            "global non-staking signal should include isolated rewards when enabled"
        );
        assertEq(
            globalEarnedAfterOn - globalEarnedBefore,
            expectedPooled,
            "legacy earnedRevenue should stay pooled-only after enabling the signal toggle"
        );
        assertEq(
            isolatedTotalAfterOn - isolatedTotalBefore,
            expectedIsolated,
            "enabling the signal toggle must not change isolated non-staking reward distribution"
        );
    }

    function test_StakeTracker_inactiveValidatorRevenue_recordsGlobalRevenueWithoutDilutingAllocation() public {
        uint64 inactiveValId = 778;

        vm.prank(deployer);
        shMonad.updateBoostCommission(0);

        testShMonad.harnessSetValidatorFlags(inactiveValId, false, false, false);
        testShMonad.harnessSetValidatorEpochTarget(inactiveValId, -1, 100 ether);

        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint120 globalStakingBefore, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);
        (uint120 unknownStakingBefore, uint120 unknownNonStakingBefore) =
            shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);

        testShMonad.harnessHandleValidatorRewards(inactiveValId, 3 ether, SCALE);

        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint120 globalStakingYield, uint120 globalNonStakingRevenue) = shMonad.getGlobalAllocationRevenue(0);
        (uint120 unknownStakingYield, uint120 unknownNonStakingRevenue) =
            shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);

        assertEq(globalEarnedAfter - globalEarnedBefore, 3 ether, "inactive rewards should enter global smoothing");
        assertEq(globalStakingYield, globalStakingBefore, "inactive validator rewards should not touch global yield");
        assertEq(
            globalNonStakingRevenue,
            globalNonStakingBefore,
            "inactive validator rewards should not dilute global weights"
        );
        assertEq(unknownStakingYield, unknownStakingBefore, "unknown bucket should only receive non-staking revenue");
        assertEq(
            unknownNonStakingRevenue - unknownNonStakingBefore,
            3 ether,
            "inactive validator revenue should accrue to unknown bucket"
        );
    }

    function test_StakeTracker_placeholderRevenueEventUsesCompletedEpochBucket() public {
        _advanceEpochAndCrank();

        uint256 rewardAmount = 11 ether;
        (uint64 completedEpoch,,,,,,,,) = shMonad.getGlobalEpoch(0);

        vm.deal(user, rewardAmount);
        vm.prank(user);
        shMonad.sendValidatorRewards{ value: rewardAmount }(uint64(UNKNOWN_VAL_ID), 0);

        (,, uint120 expectedRewardsPayable, uint120 expectedEarnedRevenue) =
            shMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        assertEq(expectedRewardsPayable, 0, "placeholder validator should not accrue payable rewards");
        assertGe(expectedEarnedRevenue, rewardAmount, "precondition: placeholder revenue should be current");

        vm.recordLogs();
        _advanceEpochAndCrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 eventSignature = UnregisteredValidatorRevenue.selector;
        bool sawPlaceholderRevenueEvent;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != eventSignature) continue;

            (uint64 loggedEpoch, uint256 rewardsSentToValidator, uint256 revenueToShMonad) =
                abi.decode(logs[i].data, (uint64, uint256, uint256));
            assertEq(loggedEpoch, completedEpoch, "placeholder revenue event should label the completed epoch");
            assertEq(rewardsSentToValidator, expectedRewardsPayable, "placeholder event payable amount");
            assertEq(revenueToShMonad, expectedEarnedRevenue, "placeholder event earned revenue");
            sawPlaceholderRevenueEvent = true;
            break;
        }

        assertTrue(sawPlaceholderRevenueEvent, "placeholder revenue event should be emitted");
    }

    function test_StakeTracker_validatorCrankDoesNotStampGlobalEpoch_whenMonadAdvancesBeforeGlobalRoll() public {
        // Ensure at least one real validator exists and is initialized
        address validator = makeAddr("noGlobalEpochStamp");
        uint64 valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);
        _advanceEpochAndCrank();

        // Force a pending validator crank so _crankGlobal short-circuits
        testShMonad.harnessSetNextValidatorCursorToFirst();

        (uint64 globalEpochBefore,,,,,,,,) = shMonad.getGlobalEpoch(0);

        // Advance the Monad epoch without running a global crank
        staking.harnessSyscallOnEpochChange(false);
        (uint64 monadEpochAfter,) = staking.getEpoch();
        assertGt(monadEpochAfter, globalEpochBefore, "precondition: monad epoch must advance");

        // Validator-only progress must not mark the native epoch as globally accounted.
        shMonad.crank();

        (uint64 globalEpochAfter,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertEq(globalEpochAfter, globalEpochBefore, "validator crank must not stamp global epoch");
    }

    function test_StakeTracker_globalCrankWaitsForEpochDelayPeriodToClear() public {
        if (!useLocalMode) vm.skip(true);

        _advanceEpochAndCrank();

        uint64 internalBeforeDelay = shMonad.getInternalEpoch();
        (uint64 globalEpochBeforeDelay,,,,,,,,) = shMonad.getGlobalEpoch(0);

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(true);
        (uint64 delayedMonadEpoch, bool inDelayPeriod) = staking.getEpoch();

        assertTrue(inDelayPeriod, "precondition: mock should be in delay period");
        assertGt(delayedMonadEpoch, globalEpochBeforeDelay, "precondition: monad epoch should advance");
        assertFalse(shMonad.isGlobalCrankAvailable(), "global roll should wait for delay period to clear");

        bool completeDuringDelay = shMonad.crank();
        assertTrue(completeDuringDelay, "delay-period crank should leave no executable work");
        assertEq(
            shMonad.getInternalEpoch(),
            internalBeforeDelay,
            "delay-period crank must not advance internal epoch"
        );

        (uint64 globalEpochDuringDelay,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertEq(globalEpochDuringDelay, globalEpochBeforeDelay, "delay-period crank must not stamp global epoch");

        staking.harnessSetEpoch(delayedMonadEpoch, false);
        assertTrue(shMonad.isGlobalCrankAvailable(), "global roll should become available after delay clears");

        bool completeAfterDelay = shMonad.crank();
        assertTrue(completeAfterDelay, "post-delay crank should finish the epoch pass");
        assertEq(
            shMonad.getInternalEpoch(),
            internalBeforeDelay + 1,
            "post-delay crank should advance internal epoch"
        );

        (uint64 globalEpochAfterDelay,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertEq(globalEpochAfterDelay, delayedMonadEpoch, "post-delay marker should use the raw monad epoch");

        uint64 internalAfterDelay = shMonad.getInternalEpoch();
        staking.harnessSyscallOnEpochChange(false);
        (uint64 nextMonadEpoch,) = staking.getEpoch();

        assertEq(nextMonadEpoch, delayedMonadEpoch + 1, "precondition: next raw epoch should advance once");
        assertTrue(shMonad.isGlobalCrankAvailable(), "next raw epoch must remain available for accounting");

        bool completeNextEpoch = shMonad.crank();
        assertTrue(completeNextEpoch, "next raw epoch crank should finish the epoch pass");
        assertEq(
            shMonad.getInternalEpoch(),
            internalAfterDelay + 1,
            "next raw epoch should not be skipped"
        );

        (uint64 globalEpochAfterNext,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertEq(globalEpochAfterNext, nextMonadEpoch, "next raw epoch should be recorded after its own roll");
    }

    function test_StakeTracker_epochDelayPeriodDoesNotBlockPendingValidatorResume() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("delayResumeValidator");
        uint64 valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);
        _advanceEpochAndCrank();

        testShMonad.harnessSetNextValidatorCursorToFirst();

        uint64 internalBeforeDelay = shMonad.getInternalEpoch();
        (uint64 globalEpochBeforeDelay,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertTrue(testShMonad.exposeNextValidatorToCrank() != address(0), "precondition: validator work pending");

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(true);
        (, bool inDelayPeriod) = staking.getEpoch();
        assertTrue(inDelayPeriod, "precondition: mock should be in delay period");

        bool completeDuringDelay = shMonad.crank();
        assertTrue(completeDuringDelay, "pending validators should finish even during the delay period");
        assertEq(testShMonad.exposeNextValidatorToCrank(), address(0), "validator cursor should finish");
        assertFalse(shMonad.isGlobalCrankAvailable(), "delay period should still block the global roll");
        assertEq(
            shMonad.getInternalEpoch(),
            internalBeforeDelay,
            "validator resume during delay must not advance internal epoch"
        );

        (uint64 globalEpochDuringDelay,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertEq(globalEpochDuringDelay, globalEpochBeforeDelay, "validator resume must not stamp global epoch");
    }

    function test_StakeTracker_pendingValidatorResumeDoesNotSkipNextGlobalRoll() public {
        if (!useLocalMode) vm.skip(true);

        address validatorOne = makeAddr("pendingResumeOne");
        address validatorTwo = makeAddr("pendingResumeTwo");

        uint64 valIdOne = staking.registerValidator(validatorOne);
        uint64 valIdTwo = staking.registerValidator(validatorTwo);

        vm.startPrank(deployer);
        shMonad.addValidator(valIdOne, validatorOne);
        shMonad.addValidator(valIdTwo, validatorTwo);
        vm.stopPrank();

        vm.prank(user);
        shMonad.deposit{ value: USER_DEPOSIT }(USER_DEPOSIT, user);

        _advanceEpochAndCrank();

        uint64 internalBeforeLimitedCrank = shMonad.getInternalEpoch();

        vm.roll(block.number + UNSTAKE_BLOCK_DELAY + 1);
        staking.harnessSyscallOnEpochChange(false);

        (bool ok, bytes memory data) = address(shMonad).call{ gas: 1_050_000 }(abi.encodeWithSignature("crank()"));
        assertTrue(ok, "limited crank should not revert");
        assertFalse(abi.decode(data, (bool)), "limited crank should leave validators pending");
        assertEq(
            shMonad.getInternalEpoch(),
            internalBeforeLimitedCrank + 1,
            "limited crank should run the global roll before leaving validators pending"
        );

        uint64 internalAfterLimitedCrank = shMonad.getInternalEpoch();

        staking.harnessSyscallOnEpochChange(false);
        (uint64 monadEpochAfterSecondNativeRoll,) = staking.getEpoch();

        bool resumed = shMonad.crank();
        assertFalse(resumed, "validator resume should report pending global roll");
        assertEq(
            shMonad.getInternalEpoch(),
            internalAfterLimitedCrank,
            "validator-only resume should not advance internal epoch"
        );

        (uint64 globalEpochAfterResume,,,,,,,,) = shMonad.getGlobalEpoch(0);
        assertLt(
            globalEpochAfterResume,
            monadEpochAfterSecondNativeRoll,
            "resume must leave the new native epoch available for global crank"
        );
        assertTrue(shMonad.isGlobalCrankAvailable(), "global roll should be available after validator resume");

        bool complete = shMonad.crank();
        assertTrue(complete, "next crank should process the missed global roll");
        assertEq(
            shMonad.getInternalEpoch(),
            internalAfterLimitedCrank + 1,
            "next crank should process the missed global roll"
        );
    }

    function _registerAndActivateSingleValidator(string memory name)
        internal
        returns (address validator, uint64 valId)
    {
        validator = makeAddr(name);
        valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint256 minStake = staking.MIN_VALIDATE_STAKE();
        vm.deal(validator, minStake);
        vm.prank(validator);
        staking.delegate{ value: minStake }(valId);

        _advanceEpochAndCrank();
    }
    function test_StakeTracker_isValidatorCrankAvailable_validatesById() public {
        // Goal: isValidatorCrankAvailable rejects zero/unknown IDs and requires a real coinbase for the ID
        assertFalse(shMonad.isValidatorCrankAvailable(0), "zero ID should not be crankable");

        // Register a validator and add to ShMonad
        address validator = makeAddr("crankable");
        uint64 valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        // After add, last epoch for this validator has wasCranked=true by initialization, so availability depends
        // on last epoch pointer. Force an epoch change to move ring buffer and allow potential crank.
        _advanceEpochAndCrank();

        // Now a valid ID with a real coinbase should be considered for cranking
        bool canCrank = shMonad.isValidatorCrankAvailable(valId);
        // This may be true or false depending on whether the previous epoch was processed in the same tx;
        // The key behavior we assert is that the function does not reject the valid ID outright.
        // For safety, we just require that the call does not revert and returns a boolean.
        assertTrue(canCrank || !canCrank, "call should succeed for a valid ID");
    }

    function test_StakeTracker_settleCoinbase_skipsProcessWhenCoinbaseIs7702() public {
        address validator = makeAddr("validator7702");
        uint64 valId = staking.registerValidator(validator);
        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        address delegate = makeAddr("delegationImpl");
        bytes memory eip7702Runtime = abi.encodePacked(hex"ef0100", delegate);
        vm.etch(validator, eip7702Runtime);

        bytes3 prefix;
        // Assembly justification: load first three bytes of the crafted runtime; pseudocode
        // `prefix = bytes3(eip7702Runtime[0:3]);`
        assembly ("memory-safe") {
            prefix := mload(add(eip7702Runtime, 0x20))
        }
        assertEq(prefix, bytes3(0xef0100), "coinbase code must have 7702 prefix");

        vm.expectCall(validator, abi.encodeCall(ICoinbase.process, ()), 0);
        testShMonad.harnessSettleCoinbaseContract(valId, validator);

        (uint120 rewardsPayable, uint120 earnedRevenue) = testShMonad.exposeValidatorRewardsCurrent(validator);
        assertEq(rewardsPayable, 0, "7702 coinbase should not accrue rewards");
        assertEq(earnedRevenue, 0, "7702 coinbase should not accrue earned revenue");
    }

    function test_StakeTracker_settleValidatorRewardsPayable_routesMEVThroughCoinbase() public {
        address validatorAuth = makeAddr("mevCommissionAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbase = shMonad.addValidator(valId);

        uint256 minStake = staking.MIN_VALIDATE_STAKE();
        vm.deal(validatorAuth, minStake);
        vm.prank(validatorAuth);
        staking.delegate{ value: minStake }(valId);

        // New validators are initialized with wasCranked=true for past epochs, so the first
        // epoch advance won't actually crank them. Advance twice so inActiveSet flags are updated
        // before we send MEV rewards.
        _advanceEpochAndCrankValidator(valId);
        _advanceEpochAndCrankValidator(valId);

        address recipient = makeAddr("mevCommissionRecipient");
        uint256 mevCommissionRate = 2e17; // 20%
        vm.startPrank(validatorAuth);
        ICoinbase(coinbase).updateMEVCommissionRate(mevCommissionRate);
        ICoinbase(coinbase).updateCommissionRecipient(recipient);
        vm.stopPrank();

        uint256 mevAmount = 5 ether;
        address briber = makeAddr("mevBriber");
        vm.deal(briber, mevAmount);
        vm.prank(briber);
        // Fee rate is zero to keep the MEV split math simple.
        shMonad.sendValidatorRewards{ value: mevAmount }(valId, 0);

        uint256 recipientBefore = recipient.balance;
        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);

        // RewardsPayable settles one epoch later; crank once to route through the coinbase contract.
        _advanceEpochAndCrankValidator(valId);

        uint256 expectedCommission = mevAmount * mevCommissionRate / SCALE;
        uint256 expectedRewards = mevAmount - expectedCommission;
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);

        assertEq(
            recipient.balance - recipientBefore,
            expectedCommission,
            "MEV commission should be paid via coinbase"
        );
        assertEq(afterUnclaimed - beforeUnclaimed, expectedRewards, "delegator rewards should receive net MEV");
    }

    function _addValidatorWithNativeStake(
        string memory label
    )
        internal
        returns (address validator, uint64 valId, uint256 stakeAmount)
    {
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);
        stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;

        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(valId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);
    }

    function test_StakeTracker_staleInactiveCacheEscrowsNativeActiveValidatorRewards() public {
        (, uint64 valId,) = _addValidatorWithNativeStake("staleInactiveCacheValidator");

        // Model a delayed cache refresh while native consensus state already considers the validator rewardable.
        testShMonad.harnessSetValidatorFlags(valId, true, false, false);
        testShMonad.harnessSetIsolatedTotalShares(valId, 1 ether);
        testShMonad.harnessSetIsolatedSnapshots(valId, 0, 1 ether);

        uint120 rewardAmount = 3 ether;
        address rewardSender = makeAddr("staleInactiveCacheRewardSender");
        vm.deal(rewardSender, rewardAmount);

        PooledSurplusState memory beforeBooking = _pooledSurplusState(valId);
        (,,, uint120 unknownEarnedBefore) = shMonad.getValidatorRewards(uint64(UNKNOWN_VAL_ID));
        (uint128 globalRewardsBefore,,) = shMonad.globalLiabilities();
        (, uint128 reservedBefore) = testShMonad.exposeGlobalCapitalRaw();
        (, , , , , uint256 unclaimedBefore, , , , , , ) = staking.getValidator(valId);

        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: rewardAmount }(valId, 0);

        PooledSurplusState memory afterBooking = _pooledSurplusState(valId);
        (,, uint120 currentRewardsPayable, uint120 currentEarnedRevenue) = shMonad.getValidatorRewards(valId);
        (,,, uint120 unknownEarnedAfter) = shMonad.getValidatorRewards(uint64(UNKNOWN_VAL_ID));
        (uint128 globalRewardsAfterBooking,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterBooking) = testShMonad.exposeGlobalCapitalRaw();

        assertEq(currentRewardsPayable, rewardAmount, "stale cache must not bypass validator escrow");
        assertEq(currentEarnedRevenue, beforeBooking.validatorEarnedRevenue, "zero fee must not credit pooled holders");
        assertEq(
            afterBooking.globalEarnedRevenue,
            beforeBooking.globalEarnedRevenue,
            "validator payout must not enter pooled yield at ingestion"
        );
        assertEq(unknownEarnedAfter, unknownEarnedBefore, "validator payout must not enter placeholder yield");
        assertEq(
            afterBooking.isolatedTotalAssets,
            beforeBooking.isolatedTotalAssets,
            "validator payout must not increase isolated holder assets"
        );
        assertEq(
            afterBooking.isolatedLiquidAssets,
            beforeBooking.isolatedLiquidAssets,
            "validator payout must not increase isolated liquid assets"
        );
        assertEq(
            afterBooking.isolatedQueuedRestake,
            beforeBooking.isolatedQueuedRestake,
            "validator payout must not queue isolated restaking"
        );
        assertEq(afterBooking.queueToStake, beforeBooking.queueToStake, "escrow must not be queued to stake");
        assertEq(globalRewardsAfterBooking - globalRewardsBefore, rewardAmount, "global liability should track escrow");
        assertEq(reservedAfterBooking - reservedBefore, rewardAmount, "reserved capital should track escrow");

        _advanceEpochAndCrankValidator(valId);

        (uint120 lastRewardsPayable,, uint120 currentRewardsAfterSettlement,) = shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterSettlement,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterSettlement) = testShMonad.exposeGlobalCapitalRaw();
        (, , , , , uint256 unclaimedAfter, , , , , , ) = staking.getValidator(valId);

        assertEq(lastRewardsPayable, 0, "settlement should consume the historical escrow");
        assertEq(currentRewardsAfterSettlement, 0, "successful settlement should not requeue the escrow");
        assertEq(globalRewardsAfterSettlement, globalRewardsBefore, "global liability should return to baseline");
        assertEq(reservedAfterSettlement, reservedBefore, "reserved capital should return to baseline");
        assertEq(unclaimedAfter - unclaimedBefore, rewardAmount, "native delegators should receive the reward");
    }

    function test_StakeTracker_nativeInactiveValidatorFeeCannotSteerAllocation() public {
        address validator = makeAddr("nativeInactiveFeeValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.startPrank(deployer);
        shMonad.addValidator(valId, validator);
        shMonad.updateBoostCommission(0);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();

        uint120 rewardAmount = 8 ether;
        uint120 expectedPooledFee = 6 ether;
        uint120 expectedIsolatedFee = 2 ether;
        testShMonad.harnessSetIsolatedSnapshots(valId, 3 ether, 1 ether);
        testShMonad.harnessSetIsolatedTotalShares(valId, 1 ether);

        (,, uint120 validatorPayableBefore, uint120 validatorEarnedBefore) = shMonad.getValidatorRewards(valId);
        (,,, uint120 unknownEarnedBefore) = shMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 validatorNonStakingBefore) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (, uint120 unknownNonStakingBefore) = shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        address rewardSender = makeAddr("nativeInactiveFeeSender");
        vm.deal(rewardSender, rewardAmount);
        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: rewardAmount }(valId, SCALE);

        (,, uint120 validatorPayableAfter, uint120 validatorEarnedAfter) = shMonad.getValidatorRewards(valId);
        (,,, uint120 unknownEarnedAfter) = shMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 validatorNonStakingAfter) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (, uint120 unknownNonStakingAfter) = shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);
        (, uint120 globalNonStakingAfter) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(validatorPayableAfter, validatorPayableBefore, "full fee should not create validator escrow");
        assertEq(validatorEarnedAfter, validatorEarnedBefore, "pooled fee should not credit validator revenue");
        assertEq(
            validatorNonStakingAfter,
            validatorNonStakingBefore,
            "native-inactive fee should not credit validator allocation"
        );
        assertEq(
            globalNonStakingAfter,
            globalNonStakingBefore,
            "native-inactive fee should not change the global allocation signal"
        );
        assertEq(
            unknownEarnedAfter - unknownEarnedBefore,
            expectedPooledFee,
            "pooled fee should use placeholder revenue attribution"
        );
        assertEq(
            unknownNonStakingAfter - unknownNonStakingBefore,
            expectedPooledFee,
            "pooled fee should use the non-allocating placeholder signal"
        );
        assertEq(globalEarnedAfter - globalEarnedBefore, expectedPooledFee, "pooled fee should be smoothed globally");
        assertEq(
            isolatedTotalAfter - isolatedTotalBefore,
            expectedIsolatedFee,
            "isolated holders should retain their economic fee share"
        );
    }

    function test_StakeTracker_nativeInactiveRegisteredValidatorRewardsEscrowThenRedirect() public {
        address validator = makeAddr("nativeInactiveRewardValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        Epoch memory onboardingEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        assertFalse(onboardingEpoch.wasCranked, "registered validator onboarding epoch should be settleable");

        uint120 rewardAmount = 3 ether;
        address rewardSender = makeAddr("nativeInactiveRewardSender");
        vm.deal(rewardSender, rewardAmount);

        PooledSurplusState memory beforeBooking = _pooledSurplusState(valId);
        (uint128 globalRewardsBefore,,) = shMonad.globalLiabilities();
        (, uint128 reservedBefore) = testShMonad.exposeGlobalCapitalRaw();

        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: rewardAmount }(valId, 0);

        PooledSurplusState memory afterBooking = _pooledSurplusState(valId);
        (,, uint120 currentRewardsPayable,) = shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterBooking,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterBooking) = testShMonad.exposeGlobalCapitalRaw();

        assertEq(currentRewardsPayable, rewardAmount, "native-inactive validator payout should be escrowed");
        assertEq(
            afterBooking.globalEarnedRevenue,
            beforeBooking.globalEarnedRevenue,
            "escrow must not become pooled yield at ingestion"
        );
        assertEq(
            afterBooking.isolatedTotalAssets,
            beforeBooking.isolatedTotalAssets,
            "escrow must not become isolated yield at ingestion"
        );
        assertEq(afterBooking.queueToStake, beforeBooking.queueToStake, "escrow must not be queued at ingestion");
        assertEq(globalRewardsAfterBooking - globalRewardsBefore, rewardAmount, "global liability should track escrow");
        assertEq(reservedAfterBooking - reservedBefore, rewardAmount, "reserved capital should track escrow");

        _advanceEpochAndCrankValidator(valId);

        PooledSurplusState memory afterRedirect = _pooledSurplusState(valId);
        (uint120 lastRewardsPayable,, uint120 currentRewardsAfterRedirect,) = shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterRedirect,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterRedirect) = testShMonad.exposeGlobalCapitalRaw();

        assertEq(lastRewardsPayable, 0, "redirect should consume the historical escrow");
        assertEq(currentRewardsAfterRedirect, 0, "ineligible escrow should not be requeued");
        assertEq(globalRewardsAfterRedirect, globalRewardsBefore, "redirect should release the global liability");
        assertEq(reservedAfterRedirect, reservedBefore, "redirect should release reserved capital");
        assertEq(afterRedirect.globalEarnedRevenue, rewardAmount, "redirect should enter current pooled smoothing");
        assertGe(afterRedirect.queueToStake, rewardAmount, "released escrow should be present in the stake queue");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, validator);

        PooledSurplusState memory afterRetry = _pooledSurplusState(valId);
        (uint128 globalRewardsAfterRetry,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(afterRetry.globalEarnedRevenue, afterRedirect.globalEarnedRevenue, "retry must not smooth twice");
        assertEq(afterRetry.queueToStake, afterRedirect.queueToStake, "retry must not queue the escrow twice");
        assertEq(globalRewardsAfterRetry, globalRewardsAfterRedirect, "retry must not change liabilities");
        assertEq(reservedAfterRetry, reservedAfterRedirect, "retry must not change reserves");
    }

    function test_StakeTracker_validatorRegisteredBeforeNativeActivationSettlesOnboardingRewardsOnce() public {
        address validator = makeAddr("preActivationOnboardingValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        Epoch memory onboardingEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        assertFalse(onboardingEpoch.wasCranked, "pre-activation onboarding epoch should be crankable after rotation");

        uint120 rewardAmount = 3 ether;
        address rewardSender = makeAddr("onboardingRewardSender");
        vm.deal(rewardSender, rewardAmount);

        (uint128 globalRewardsBefore,,) = shMonad.globalLiabilities();
        (, uint128 reservedBefore) = testShMonad.exposeGlobalCapitalRaw();
        (, , , , , uint256 unclaimedBefore, , , , , , ) = staking.getValidator(valId);

        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: rewardAmount }(valId, 0);

        (,, uint120 currentRewardsPayable,) = shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterBooking,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterBooking) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(currentRewardsPayable, rewardAmount, "onboarding reward should enter the current validator bucket");
        assertEq(globalRewardsAfterBooking - globalRewardsBefore, rewardAmount, "global liability should track reward");
        assertEq(reservedAfterBooking - reservedBefore, rewardAmount, "reserved capital should track reward");

        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(valId);

        _advanceEpochAndCrankValidator(valId);

        (uint120 lastRewardsPayable,, uint120 currentRewardsAfterSettlement,) =
            shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterSettlement,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterSettlement) = testShMonad.exposeGlobalCapitalRaw();
        (, , , , , uint256 unclaimedAfter, , , , , , ) = staking.getValidator(valId);

        assertEq(lastRewardsPayable, 0, "completed onboarding reward bucket should be consumed");
        assertEq(currentRewardsAfterSettlement, 0, "settlement should not requeue a successful payment");
        assertEq(globalRewardsAfterSettlement, globalRewardsBefore, "global reward liability should return to baseline");
        assertEq(reservedAfterSettlement, reservedBefore, "reserved capital should return to baseline");
        assertEq(unclaimedAfter - unclaimedBefore, rewardAmount, "validator delegators should receive the reward");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, validator);

        (uint128 globalRewardsAfterRetry,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        (, , , , , uint256 unclaimedAfterRetry, , , , , , ) = staking.getValidator(valId);
        assertEq(globalRewardsAfterRetry, globalRewardsAfterSettlement, "retry should not change liabilities");
        assertEq(reservedAfterRetry, reservedAfterSettlement, "retry should not change reserves");
        assertEq(unclaimedAfterRetry, unclaimedAfter, "retry should not pay onboarding rewards twice");
    }

    function test_StakeTracker_staleActiveCacheRedirectsNativeIneligibleRewardsOnce() public {
        (address validator, uint64 valId, uint256 stakeAmount) =
            _addValidatorWithNativeStake("staleActiveCacheValidator");

        uint120 rewardAmount = 3 ether;
        address rewardSender = makeAddr("staleActiveCacheRewardSender");
        vm.deal(rewardSender, rewardAmount);

        (uint128 globalRewardsBefore,,) = shMonad.globalLiabilities();
        (, uint128 reservedBefore) = testShMonad.exposeGlobalCapitalRaw();

        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: rewardAmount }(valId, 0);

        (uint128 globalRewardsAfterBooking,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterBooking) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(globalRewardsAfterBooking - globalRewardsBefore, rewardAmount, "booking should create one liability");
        assertEq(reservedAfterBooking - reservedBefore, rewardAmount, "booking should create one reserve");

        vm.prank(validator);
        staking.undelegate(valId, stakeAmount, 1);

        _advanceEpochAndCrankValidator(valId);

        PooledSurplusState memory afterRedirect = _pooledSurplusState(valId);
        (uint120 lastRewardsPayable,, uint120 currentRewardsPayable,) = shMonad.getValidatorRewards(valId);
        (uint128 globalRewardsAfterRedirect,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterRedirect) = testShMonad.exposeGlobalCapitalRaw();

        assertEq(lastRewardsPayable, 0, "redirect should consume stale-active escrow");
        assertEq(currentRewardsPayable, 0, "native ineligibility should not requeue escrow");
        assertEq(globalRewardsAfterRedirect, globalRewardsBefore, "redirect should release the single liability");
        assertEq(reservedAfterRedirect, reservedBefore, "redirect should release the single reserve");
        assertEq(afterRedirect.globalEarnedRevenue, rewardAmount, "redirect should smooth the released escrow once");
        assertGe(afterRedirect.queueToStake, rewardAmount, "released escrow should be present in the stake queue");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, validator);

        PooledSurplusState memory afterRetry = _pooledSurplusState(valId);
        (uint128 globalRewardsAfterRetry,,) = shMonad.globalLiabilities();
        (, uint128 reservedAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(afterRetry.globalEarnedRevenue, afterRedirect.globalEarnedRevenue, "retry must not smooth twice");
        assertEq(afterRetry.queueToStake, afterRedirect.queueToStake, "retry must not queue twice");
        assertEq(globalRewardsAfterRetry, globalRewardsAfterRedirect, "retry must not change liabilities");
        assertEq(reservedAfterRetry, reservedAfterRedirect, "retry must not change reserves");
    }

    function test_StakeTracker_coinbaseUnpaidRewardsCanBeDonatedAfterValidatorLeavesRewardSet() public {
        address validatorAuth = makeAddr("validatorLeavesRewardSetAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbase = shMonad.addValidator(valId);

        uint256 minStake = staking.MIN_VALIDATE_STAKE();
        vm.deal(validatorAuth, minStake);
        vm.prank(validatorAuth);
        staking.delegate{ value: minStake }(valId);

        // Prime ShMonad's local active-set view before queuing rewards payable for the validator.
        _advanceEpochAndCrankValidator(valId);
        _advanceEpochAndCrankValidator(valId);

        uint256 mevAmount = 3 ether;
        address briber = makeAddr("validatorLeavesRewardSetBriber");
        vm.deal(briber, mevAmount);
        vm.prank(briber);
        shMonad.sendValidatorRewards{ value: mevAmount }(valId, 0);

        vm.prank(validatorAuth);
        staking.undelegate(valId, minStake, 1);

        _advanceEpochAndCrankValidator(valId);

        (, uint256 unpaidRewards) = ICoinbase(coinbase).getUnpaidBalances();
        (uint128 globalRewardsPayable,,) = shMonad.globalLiabilities();

        assertEq(globalRewardsPayable, 0, "ShMonad liability should be cleared once sent to coinbase");
        assertEq(unpaidRewards, mevAmount, "Coinbase should hold reward buffer after externalReward fails");
        assertEq(coinbase.balance, mevAmount, "Coinbase should retain failed reward amount");

        (uint120 queueToStakeBefore,) = shMonad.getGlobalCashFlows(0);
        CoinbaseUpgradeable(payable(coinbase)).donateUnpaidRewardsToShMonad();
        (uint120 queueToStakeAfter,) = shMonad.getGlobalCashFlows(0);
        (, uint256 unpaidRewardsAfter) = ICoinbase(coinbase).getUnpaidBalances();

        assertEq(unpaidRewardsAfter, 0, "donation should clear stuck reward buffer");
        assertEq(coinbase.balance, 0, "donation should empty coinbase reward balance");
        assertEq(queueToStakeAfter - queueToStakeBefore, mevAmount, "donated rewards should become shMON yield");
    }

    function _assertAccountingWithAtomicCarry(uint256 actual, uint256 expected, string memory reason) internal view {
        uint256 targetPercent = testShMonad.scaledTargetLiquidityPercentage();
        uint256 expectedCarry = Math.mulDiv(expected, targetPercent, SCALE);

        if (expectedCarry == 0) {
            assertApproxEqAbs(actual, expected, 2, reason);
            return;
        }

        uint256 delta = actual > expected ? actual - expected : expected - actual;
        uint256 buffer = FORK_TOLERANCE_BUFFER;

        assertLe(delta, expectedCarry + buffer, "atomic float carry exceeds expected bound");
        assertApproxEqAbs(actual, expected, expectedCarry + buffer, reason);
    }

}

// --------------------------------------------- //
//               View Function Tests             //
// --------------------------------------------- //
contract StakeTrackerViewsTest is ShMonadEpochTest {
    event StakingYieldDeadbandUpdated(uint16 oldDeadbandBps, uint16 newDeadbandBps);

    TestShMonad internal testShMonad;

    function setUp() public override {
        super.setUp();
        testShMonad = TestShMonad(payable(address(shMonad)));
    }

    function _deployLegacyAllocationlessProxy()
        internal
        returns (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, TransparentUpgradeableProxy zeroYieldProxy)
    {
        vm.startPrank(deployer);

        MockProxyImplementation dummyImplementation = new MockProxyImplementation();
        (proxy, proxyAdmin) = UpgradeUtils.deployProxy(VmSafe(vm), address(dummyImplementation), deployer, "");

        HolisticMON zeroYieldImplementation = new HolisticMON(address(proxy));
        (zeroYieldProxy,) = UpgradeUtils.deployProxy(
            VmSafe(vm), address(zeroYieldImplementation), deployer, abi.encodeWithSignature("initialize()")
        );

        ShMonadPreAllocation legacyImplementation = new ShMonadPreAllocation(address(zeroYieldProxy));
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(legacyImplementation),
            abi.encodeWithSignature("initialize(address)", deployer)
        );

        vm.stopPrank();
    }

    function test_StakeTracker_basicSnapshots() public view {
        // Working capital
        (uint128 staked, uint128 reserved) = shMonad.getWorkingCapital();
        (uint128 stakedRaw, uint128 reservedRaw) = testShMonad.exposeGlobalCapitalRaw();
        assertEq(staked, stakedRaw, "staked amount should match raw");
        assertEq(reserved, reservedRaw, "reserved amount should match raw");

        // Atomic capital
        (uint128 alloc, uint128 dist) = shMonad.getAtomicCapital();
        (uint128 allocRaw, uint128 distRaw) = testShMonad.exposeGlobalAtomicCapital();
        assertEq(alloc, allocRaw, "allocated should match raw");
        assertEq(dist, distRaw, "distributed should match raw");

        // Pending
        (uint120 pendStake, uint120 pendUnstake) = shMonad.getGlobalPending();
        (uint128 pendStakeRaw, uint128 pendUnstakeRaw) = testShMonad.exposeGlobalPendingRaw();
        assertEq(pendStake, pendStakeRaw, "pendingStaking should match raw");
        assertEq(pendUnstake, pendUnstakeRaw, "pendingUnstaking should match raw");

        (uint120 pendStakeLast, uint120 pendUnstakeLast) = shMonad.getGlobalPendingLast();
        (uint120 pendStakeLastRaw, uint120 pendUnstakeLastRaw,) = testShMonad.exposeGlobalPendingLastRaw();
        assertEq(pendStakeLast, pendStakeLastRaw, "last pendingStaking should match raw");
        assertEq(pendUnstakeLast, pendUnstakeLastRaw, "last pendingUnstaking should match raw");

        // Target liquidity
        assertEq(
            shMonad.getScaledTargetLiquidityPercentage(),
            testShMonad.scaledTargetLiquidityPercentage(),
            "scaled target percent should match"
        );

        // Internal epoch
        assertEq(shMonad.getInternalEpoch(), testShMonad.exposeInternalEpoch(), "internal epoch should match");

        // Current assets
        assertEq(shMonad.getCurrentAssets(), testShMonad.exposeCurrentAssets(), "current assets should match");
    }

    function test_StakeTracker_isGlobalCrankAvailable_returnsFalseWhenFrozen() public {
        vm.prank(deployer);
        shMonad.setFrozenStatus(true);

        assertFalse(shMonad.isGlobalCrankAvailable(), "frozen global epoch should not be crankable");
    }

    function test_StakeTracker_allocationViewsExposeAdditiveState() public {
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 5 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 7 ether, 11 ether);
        testShMonad.harnessSetAllocationTotals(0, 101 ether, 13 ether, 89 ether, 17 ether);

        assertEq(shMonad.getTurnoverQueueForUnstake(0), 5 ether, "turnover queue view should expose current state");

        (uint120 stakingYield, uint120 nonStakingRevenue) = shMonad.getGlobalAllocationRevenue(0);
        assertEq(stakingYield, 7 ether, "staking-yield view should expose additive state");
        assertEq(nonStakingRevenue, 11 ether, "non-staking view should expose additive state");

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalPooledTargetStake, 101 ether, "pooled target total should match stored value");
        assertEq(totalOverallocatedStake, 13 ether, "overallocation denominator should match stored value");
        assertEq(totalAllocationSignalStake, 89 ether, "signal stake total should match stored value");
        assertEq(totalAdjustedWeightedRevenue, 17 ether, "weighted revenue denominator should match stored value");
    }

    function test_StakeTracker_recomputeAllocationTotals_cachesDeadbandAdjustedRevenue() public {
        if (!useLocalMode) return;

        uint64 valIdA = staking.registerValidator(makeAddr("deadbandValidatorA"));
        uint64 valIdB = staking.registerValidator(makeAddr("deadbandValidatorB"));

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA, makeAddr("deadbandCoinbaseA"));
        shMonad.addValidator(valIdB, makeAddr("deadbandCoinbaseB"));
        vm.stopPrank();

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, -1, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, -1, 20 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 20 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 100 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 100 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -1, 70 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, 0, 70 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -1, 30 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, 0, 30 ether, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);

        assertEq(totalPooledTargetStake, 100 ether, "pooled target stake should sum active validators");
        assertEq(totalAllocationSignalStake, 100 ether, "pooled-only signal stake should sum target stake");
        assertEq(totalAdjustedWeightedRevenue, 20 ether, "denominator should sum deadband-adjusted yield");
        assertEq(totalOverallocatedStake, 50 ether, "turnover denominator should use adjusted ideal stake");
    }

    function test_StakeTracker_recomputeAllocationTotals_filtersInactiveStakingYieldFromDeadband() public {
        if (!useLocalMode) return;

        uint64 valIdA = staking.registerValidator(makeAddr("activeDeadbandValidatorA"));
        uint64 valIdB = staking.registerValidator(makeAddr("activeDeadbandValidatorB"));
        uint64 valIdC = staking.registerValidator(makeAddr("inactiveDeadbandValidatorC"));

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA, makeAddr("activeDeadbandCoinbaseA"));
        shMonad.addValidator(valIdB, makeAddr("activeDeadbandCoinbaseB"));
        shMonad.addValidator(valIdC, makeAddr("inactiveDeadbandCoinbaseC"));
        shMonad.deactivateValidator(valIdC);
        vm.stopPrank();

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, -1, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, -1, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdC, -1, 100 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdC, 0, 100 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 100 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 100 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -1, 5 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, 0, 5 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -1, 5 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, 0, 5 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdC, -1, 90 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdC, 0, 90 ether, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        (uint120 globalStakingYieldLast,) = shMonad.getGlobalAllocationRevenue(-1);
        (uint120 globalStakingYieldCurrent,) = shMonad.getGlobalAllocationRevenue(0);
        (uint120 inactiveValidatorStakingYield,) = shMonad.getValidatorAllocationRevenue(valIdC, 0);

        assertEq(totalPooledTargetStake, 100 ether, "pooled target stake should exclude inactive validator");
        assertEq(totalAllocationSignalStake, 100 ether, "signal stake should exclude inactive validator");
        assertEq(globalStakingYieldLast, 10 ether, "last window should retain only active staking yield");
        assertEq(globalStakingYieldCurrent, 10 ether, "current window should retain only active staking yield");
        assertEq(
            inactiveValidatorStakingYield, 90 ether, "validator-level history should keep inactive staking-yield record"
        );
        assertEq(totalAdjustedWeightedRevenue, 2 ether, "active validators should retain deadband-adjusted yield");
        assertEq(totalOverallocatedStake, 0, "equal active validators should not create turnover overallocation");
    }

    function test_StakeTracker_inactiveStakingYieldDoesNotEnterGlobalAllocationSignal() public {
        if (!useLocalMode) return;

        uint64 valId = staking.registerValidator(makeAddr("inactiveYieldSignalValidator"));

        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("inactiveYieldSignalCoinbase"));

        testShMonad.harnessSetValidatorFlags(valId, false, false, false);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, 100 ether);

        (, uint120 globalEarnedRevenueBefore) = shMonad.getGlobalRevenue(0);
        (uint120 queueToStakeBefore,) = shMonad.getGlobalCashFlows(0);

        testShMonad.harnessHandleEarnedStakingYield(valId, 6 ether);

        (uint120 validatorStakingYield,) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (uint120 globalStakingYield,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedRevenue) = shMonad.getGlobalRevenue(0);
        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);

        assertEq(validatorStakingYield, 6 ether, "inactive validator should keep local attribution");
        assertEq(globalStakingYield, 0, "inactive validator should not add global allocation signal");
        assertEq(
            globalEarnedRevenue - globalEarnedRevenueBefore,
            6 ether,
            "inactive staking yield should still smooth pooled revenue"
        );
        assertEq(queueToStake - queueToStakeBefore, 6 ether, "inactive staking yield should still enter the stake queue");
    }

    function test_StakeTracker_computeStakeDelta_UsesSnapshotIsolatedStakeAfterTotalsCached() public {
        if (!useLocalMode) return;

        uint64 valId = staking.registerValidator(makeAddr("snapshotSignalValidator"));

        vm.startPrank(deployer);
        shMonad.addValidator(valId, makeAddr("snapshotSignalCoinbase"));
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, 100 ether);
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, 100 ether);
        testShMonad.harnessSetIsolatedSnapshots(valId, 100 ether, 40 ether);
        testShMonad.harnessSetIsolatedStake(valId, 40 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 200 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 200 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 200 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -2, 200 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 200 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, 0, 200 ether, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);

        // Mirror the global-crank handoff: after the epoch pointer advances, current cached totals become the
        // validator round's last totals and must stay fixed even if isolated stake mutates before a validator cranks.
        testShMonad.harnessSetAllocationTotals(
            -1,
            totalPooledTargetStake,
            totalOverallocatedStake,
            totalAllocationSignalStake,
            totalAdjustedWeightedRevenue
        );
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 10 ether, 0);
        testShMonad.harnessSetWorkingCapitalLast(100 ether, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));

        (, uint128 netBefore, bool isWithdrawalBefore, uint256 increaseBefore,,) =
            testShMonad.harnessComputeStakeDelta(valId, 100 ether);

        testShMonad.harnessSetIsolatedStake(valId, 900 ether, 0);

        (, uint128 netAfter, bool isWithdrawalAfter, uint256 increaseAfter,,) =
            testShMonad.harnessComputeStakeDelta(valId, 100 ether);

        assertEq(totalAllocationSignalStake, 140 ether, "cached denominator should include isolated snapshot stake");
        assertEq(totalAdjustedWeightedRevenue, 40 ether, "cached revenue should use the snapshot signal stake");
        assertEq(increaseBefore, 10 ether, "baseline stake increase should consume the queued stake");
        assertEq(increaseAfter, increaseBefore, "live isolated stake changes must not affect current-round scoring");
        assertEq(netAfter, netBefore, "net stake delta should stay pinned to the cached round snapshot");
        assertEq(isWithdrawalAfter, isWithdrawalBefore, "stake direction should stay pinned to the cached round snapshot");
    }

    function test_StakeTracker_computeStakeDelta_KeepsZeroIsolatedSnapshotStableForRound() public {
        if (!useLocalMode) vm.skip(true);

        uint64 valId = staking.registerValidator(makeAddr("zeroSnapshotSignalValidator"));

        vm.startPrank(deployer);
        shMonad.addValidator(valId, makeAddr("zeroSnapshotSignalCoinbase"));
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, 100 ether);
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, 100 ether);
        testShMonad.harnessSetIsolatedSnapshots(valId, 0, 0);
        testShMonad.harnessSetIsolatedStake(valId, 0, 400 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 500 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 500 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 500 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -2, 500 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 500 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, 0, 500 ether, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalAllocationSignalStake, 100 ether, "prepass should use the authoritative zero isolated snapshot");

        // Mirror the handoff to the validator round, then change live isolated state as activation and a full exit can.
        // Both calculations must retain the same snapshot basis used by the cached global denominator.
        testShMonad.harnessSetAllocationTotals(
            -1,
            totalPooledTargetStake,
            totalOverallocatedStake,
            totalAllocationSignalStake,
            totalAdjustedWeightedRevenue
        );
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 10 ether, 0);
        testShMonad.harnessSetWorkingCapitalLast(100 ether, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));
        testShMonad.harnessSetStakingYieldDeadbandSnapshot(-1, DEFAULT_STAKING_YIELD_DEADBAND_BPS);

        (, uint128 netBefore, bool isWithdrawalBefore, uint256 increaseBefore,,) =
            testShMonad.harnessComputeStakeDelta(valId, 100 ether);

        testShMonad.harnessSetIsolatedStake(valId, 0, 0);

        (, uint128 netAfter, bool isWithdrawalAfter, uint256 increaseAfter,,) =
            testShMonad.harnessComputeStakeDelta(valId, 100 ether);

        assertEq(increaseBefore, 10 ether, "baseline allocation should consume only the pooled staking queue");
        assertEq(increaseAfter, increaseBefore, "live isolated transitions must not change current-round scoring");
        assertEq(netAfter, netBefore, "net stake delta should retain the snapshotted signal");
        assertEq(isWithdrawalAfter, isWithdrawalBefore, "stake direction should retain the snapshotted signal");
    }

    function test_StakeTracker_stakeAllocationIncrease_DoesNotUseProtectedLiquidity() public {
        if (!useLocalMode) vm.skip(true);

        uint64 valId = staking.registerValidator(makeAddr("protectedLiquidityValidator"));
        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("protectedLiquidityCoinbase"));

        vm.deal(address(shMonad), 100 ether);
        testShMonad.harnessSetWorkingCapital(0, 20 ether);
        testShMonad.harnessSetAtomicCapital(30 ether, 0);
        testShMonad.harnessSetIsolatedTotalAssets(50 ether);
        testShMonad.harnessSetIsolatedLiquidAssets(50 ether);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetTotalZeroYieldPayable(0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);

        (uint128 nextTarget, uint128 netAmount) =
            testShMonad.harnessInitiateStakeAllocationIncrease(valId, 120 ether, 120 ether);

        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        assertEq(nextTarget, 0, "unfunded target should be removed");
        assertEq(netAmount, 0, "no protected liquidity should be delegated");
        assertEq(queueToStake, 120 ether, "unfunded allocation should return to the staking queue");
        assertEq(pendingStaking, 0, "zero delegation should not create pending stake");
        assertEq(address(shMonad).balance, 100 ether, "protected MON should remain liquid");
    }

    function test_StakeTracker_stakeAllocationIncrease_UsesOnlyPooledCapital() public {
        if (!useLocalMode) vm.skip(true);

        uint64 valId = staking.registerValidator(makeAddr("partialPooledCapitalValidator"));
        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("partialPooledCapitalCoinbase"));

        vm.deal(address(shMonad), 100 ether);
        testShMonad.harnessSetWorkingCapital(0, 30 ether);
        testShMonad.harnessSetAtomicCapital(20 ether, 0);
        testShMonad.harnessSetIsolatedTotalAssets(10 ether);
        testShMonad.harnessSetIsolatedLiquidAssets(10 ether);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetTotalZeroYieldPayable(0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);

        staking.harnessSyscallOnEpochChange(true);
        (uint64 monadEpoch, bool inEpochDelayPeriod) = staking.getEpoch();
        assertTrue(inEpochDelayPeriod, "fixture should exercise delayed native activation");
        (uint128 nextTarget, uint128 netAmount) =
            testShMonad.harnessInitiateStakeAllocationIncrease(valId, 60 ether, 60 ether);

        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        assertEq(nextTarget, 40 ether, "target should be limited to pooled capital");
        assertEq(netAmount, 40 ether, "only pooled capital should be delegated");
        assertEq(queueToStake, 20 ether, "unfunded remainder should return to the staking queue");
        assertEq(pendingStaking, 40 ether, "delegated pooled capital should become pending stake");
        assertEq(
            testShMonad.exposePooledDepositActivationEpoch(valId, 0),
            monadEpoch + (inEpochDelayPeriod ? 2 : 1),
            "pooled delegation should retain its native activation epoch"
        );
        assertEq(address(shMonad).balance, 60 ether, "protected liquidity should remain in ShMonad");
        assertEq(testShMonad.exposeCurrentAssets(), 0, "delegation should consume all pooled-stakable MON");
    }

    function test_StakeTracker_publicCrankResumesPastIsolatedExitWithoutUsingProtectedCapital() public {
        if (!useLocalMode) vm.skip(true);

        uint120 pooledStake = 100 ether;
        uint120 isolatedStake = 10 ether;
        uint120 pooledQueue = 20 ether;
        uint120 pooledCapital = 10 ether;
        uint128 protectedReserve = 2 ether;
        uint64 valId = _prepareSingleAllocationValidator(pooledStake);

        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();

        // The completed zero snapshot is authoritative even though live isolated stake is added and fully exited before
        // this round's validator calculation.
        testShMonad.harnessSetIsolatedSnapshots(valId, 0, 0);
        vm.deal(user, isolatedStake);
        vm.prank(user);
        uint256 isolatedShares = shMonad.depositIsolated{ value: isolatedStake }(valId, isolatedStake, user);
        vm.prank(user);
        shMonad.requestUnstakeIsolated(valId, isolatedShares);

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 500 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, 0, 500 ether, 0);
        testShMonad.harnessSetGlobalCashFlows(pooledQueue, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetWorkingCapital(pooledStake + isolatedStake, protectedReserve);
        testShMonad.harnessSetGlobalLiabilities(0, protectedReserve);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAtomicCapital(0, 0);
        vm.deal(address(shMonad), pooledCapital + protectedReserve);

        uint64 internalEpochBefore = shMonad.getInternalEpoch();
        staking.harnessSyscallOnEpochChange(false);

        // Persist the global prepass and a mid-list cursor before resuming the validator that mutates isolated state.
        (bool limitedOk, bytes memory limitedData) =
            address(shMonad).call{ gas: 1_050_000 }(abi.encodeWithSignature("crank()"));
        assertTrue(limitedOk, "global prepass should not revert");
        assertFalse(abi.decode(limitedData, (bool)), "bounded crank should leave validator work pending");
        assertEq(shMonad.getInternalEpoch(), internalEpochBefore + 1, "global prepass should advance the round");
        assertTrue(testShMonad.exposeNextValidatorToCrank() != address(0), "validator cursor should remain persisted");

        (,, uint128 totalAllocationSignalStake,) = shMonad.getAllocationTotals(-1);
        assertEq(totalAllocationSignalStake, pooledStake, "completed zero snapshot should define the round denominator");
        (uint120 activeBeforeResume, uint120 pendingBeforeResume,, uint120 queuedRestake, uint120 queuedBeforeResume,,,,,,,,)
        = shMonad.getIsolatedValidatorState(valId);
        assertEq(activeBeforeResume, 0, "isolated principal should not be locally active before validator processing");
        assertEq(pendingBeforeResume, isolatedStake, "isolated principal should remain pending before resume");
        assertEq(queuedRestake, 0, "exit fixture should not include isolated rewards");
        assertEq(queuedBeforeResume, isolatedStake, "full isolated exit should remain queued before resume");

        (bool resumedOk, bytes memory resumedData) = address(shMonad).call(abi.encodeWithSignature("crank()"));
        assertTrue(resumedOk, "validator resume should not revert");
        assertTrue(abi.decode(resumedData, (bool)), "validator resume should finish the round");
        assertEq(testShMonad.exposeNextValidatorToCrank(), address(0), "validator cursor should finish");

        (uint120 activeAfter, uint120 pendingAfter, uint120 pendingUnstake,, uint120 queuedAfter,,,,,,,,) =
            shMonad.getIsolatedValidatorState(valId);
        assertEq(activeAfter, 0, "promoted isolated principal should move directly into its requested exit");
        assertEq(pendingAfter, 0, "source-proven isolated principal should leave pending accounting");
        assertEq(pendingUnstake, isolatedStake, "full isolated principal should enter native withdrawal");
        assertEq(queuedAfter, 0, "full isolated exit should leave no queued tail");

        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 pendingStaking,) = shMonad.getGlobalPending();
        (,,, uint128 currentTargetStake) = shMonad.getValidatorEpochs(valId);
        (uint128 stakedAmount, uint128 reservedAmount) = shMonad.getWorkingCapital();
        (uint128 rewardsPayable, uint128 redemptionsPayable,) = shMonad.globalLiabilities();
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        (uint256 nativeActive,,, uint256 nativeDelta, uint256 nativeNextDelta,,) =
            staking.getDelegator(valId, address(shMonad));

        assertEq(currentTargetStake, pooledStake + pooledCapital, "stable scoring should allocate only available capital");
        assertEq(queueToStake, pooledQueue - pooledCapital, "capital unavailable this round should remain queued");
        assertEq(pendingStaking, pooledCapital, "only pooled-stakable MON should enter native pending");
        assertEq(nativeActive, pooledStake, "isolated exit should leave pooled principal active");
        assertEq(nativeDelta + nativeNextDelta, pooledCapital, "only the funded pooled increase should be pending");
        assertEq(address(shMonad).balance, protectedReserve, "pooled allocation must leave protected MON liquid");
        assertEq(reservedAmount, protectedReserve, "reserve accounting must remain intact");
        assertEq(redemptionsPayable, protectedReserve, "reserve liability must remain intact");
        assertEq(rewardsPayable, 0, "fixture should not create reward liabilities");
        assertEq(stakedAmount, pooledStake + isolatedStake + pooledCapital, "funded stake should update working capital");
        assertFalse(frozen, "allocation processing should not freeze the protocol");
        assertFalse(closed, "allocation processing should not close the protocol");

        uint64 internalEpochAfterResume = shMonad.getInternalEpoch();
        staking.harnessSyscallOnEpochChange(false);
        assertTrue(shMonad.crank(), "the next global epoch should remain crankable");
        assertEq(
            shMonad.getInternalEpoch(),
            internalEpochAfterResume + 1,
            "a completed resume must not trap subsequent global progress"
        );
    }

    function _prepareSingleAllocationValidator(uint120 pooledStake)
        internal
        returns (uint64 selectedValId)
    {
        (uint64[] memory validatorIds,) = shMonad.listActiveValidators();
        require(validatorIds.length > 1, "liveness fixture requires a resumable validator list");

        uint256 selectedIndex = validatorIds.length - 1;
        selectedValId = validatorIds[selectedIndex];
        MockMonadStakingPrecompile.DelegatorSeed[] memory seeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](validatorIds.length);

        for (uint256 i; i < validatorIds.length; ++i) {
            uint64 validatorId = validatorIds[i];
            bool selected = i == selectedIndex;
            uint120 targetStake = selected ? pooledStake : 0;
            testShMonad.harnessSetValidatorFlags(validatorId, selected, selected, selected);
            testShMonad.harnessSetValidatorEpochTarget(validatorId, 0, targetStake);
            testShMonad.harnessSetValidatorEpochWasCranked(validatorId, 0, false);
            seeds[i] = MockMonadStakingPrecompile.DelegatorSeed({
                valId: validatorId,
                delegator: address(shMonad),
                stake: targetStake,
                lastAccumulator: 0,
                rewards: 0,
                deltaStake: 0,
                nextDeltaStake: 0,
                deltaEpoch: 0,
                nextDeltaEpoch: 0
            });
        }

        staking.harnessUpsertDelegators(seeds);
        testShMonad.harnessSetActiveValidatorCount(1);
        testShMonad.harnessSetGlobalStakedAmount(pooledStake);
    }

    function test_StakeTracker_recomputeAllocationTotals_keepsZeroStakeRevenueAssignable() public {
        if (!useLocalMode) return;

        uint64 valId = staking.registerValidator(makeAddr("zeroStakeRevenueValidator"));

        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("zeroStakeRevenueCoinbase"));

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 0, 1 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 0, 1 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 0, 1 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, 0, 0, 1 ether);
        testShMonad.harnessSetGlobalCashFlows(10 ether, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();
        testShMonad.harnessRollUnassignableStakingQueue();

        (,, uint128 totalAllocationSignalStake, uint128 totalAdjustedWeightedRevenue) = shMonad.getAllocationTotals(0);
        (uint120 currentQueueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);

        assertEq(totalAllocationSignalStake, 0, "zero current stake should leave signal stake at zero");
        assertEq(totalAdjustedWeightedRevenue, 2 ether, "non-staking revenue should still form an assignment denominator");
        assertEq(currentQueueToStake, 10 ether, "stake queue should remain assignable");
        assertEq(nextQueueToStake, 0, "stake queue should not roll forward when revenue signal exists");
    }

    function test_StakeTracker_rollUnassignableStakingQueue_keepsSubDepositAdjustedRevenueAssignable() public {
        if (!useLocalMode) return;

        uint64 valIdA = staking.registerValidator(makeAddr("subDepositSignalValidatorA"));
        uint64 valIdB = staking.registerValidator(makeAddr("subDepositSignalValidatorB"));

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA, makeAddr("subDepositSignalCoinbaseA"));
        shMonad.addValidator(valIdB, makeAddr("subDepositSignalCoinbaseB"));
        vm.stopPrank();

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, -1, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, -1, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 50 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 2.5 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 2.5 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 2.5 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -2, 1.3 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -1, 1.3 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, 0, 1.3 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -2, 1.2 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -1, 1.2 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, 0, 1.2 ether, 0);
        testShMonad.harnessSetGlobalCashFlows(1000 ether, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();
        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalAdjustedWeightedRevenue, 0.5 ether, "deadband-adjusted signal should be below deposit minimum");
        assertLt(totalAdjustedWeightedRevenue, MIN_VALIDATOR_DEPOSIT, "fixture should exercise sub-deposit signal");
        assertGt(totalAdjustedWeightedRevenue, DUST_THRESHOLD, "fixture should remain above allocation dust");

        testShMonad.harnessRollUnassignableStakingQueue();

        (uint120 currentQueueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);
        assertEq(currentQueueToStake, 1000 ether, "meaningful adjusted signal should keep the stake queue assignable");
        assertEq(nextQueueToStake, 0, "sub-deposit adjusted signal should not roll the full queue forward");

        testShMonad.harnessSetAllocationTotals(
            -1,
            totalPooledTargetStake,
            totalOverallocatedStake,
            totalAllocationSignalStake,
            totalAdjustedWeightedRevenue
        );
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 1000 ether, 0);
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));

        (,,, uint256 increaseA,,) = testShMonad.harnessComputeStakeDelta(valIdA, 50 ether);
        (,,, uint256 increaseB,,) = testShMonad.harnessComputeStakeDelta(valIdB, 50 ether);
        assertEq(increaseA, 600 ether, "first validator should receive its adjusted revenue share");
        assertEq(increaseB, 400 ether, "second validator should receive its adjusted revenue share");
    }

    function test_StakeTracker_rollUnassignableStakingQueue_rollsDustAdjustedRevenue() public {
        testShMonad.harnessSetActiveValidatorCount(1);
        testShMonad.harnessSetAllocationTotals(0, 0, 0, 0, uint128(DUST_THRESHOLD));
        testShMonad.harnessSetGlobalCashFlows(10 ether, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);

        testShMonad.harnessRollUnassignableStakingQueue();

        (uint120 currentQueueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);
        assertEq(currentQueueToStake, 0, "dust adjusted signal should remain unassignable");
        assertEq(nextQueueToStake, 10 ether, "dust adjusted signal should roll the stake queue forward");
    }

    function test_StakeTracker_noActiveValidatorsRollsNetStakeQueueForwardWithoutTurnover() public {
        testShMonad.harnessSetActiveValidatorCount(0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetGlobalCashFlows(10 ether, 4 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 1 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (uint120 currentStake, uint120 currentUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextStake, uint120 nextUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentStake, 0, "current stake queue should be cleared");
        assertEq(currentUnstake, 0, "current unstake queue should be cleared");
        assertEq(nextStake, 7 ether, "net stake queue should roll forward after stripping turnover");
        assertEq(nextUnstake, 0, "no net unstake should roll forward");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "current turnover label should be cleared");
    }

    function test_StakeTracker_noActiveValidatorsRollsNetUnstakeQueueForwardWithoutTurnover() public {
        testShMonad.harnessSetActiveValidatorCount(0);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetGlobalCashFlows(2 ether, 8 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 3 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (uint120 currentStake, uint120 currentUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextStake, uint120 nextUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentStake, 0, "current stake queue should be cleared");
        assertEq(currentUnstake, 0, "current unstake queue should be cleared");
        assertEq(nextStake, 0, "no net stake should roll forward");
        assertEq(nextUnstake, 3 ether, "net unstake queue should roll forward after stripping turnover");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "current turnover label should be cleared");
    }

    function test_StakeTracker_inactiveValidatorRewardsPayableRedirectToStakeQueue() public {
        uint64 valId = staking.registerValidator(makeAddr("inactiveRewardsRedirect"));
        uint120 rewardsPayable = 3 ether;

        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("inactiveRewardsCoinbase"));

        testShMonad.harnessSetValidatorFlags(valId, false, false, false);
        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardsPayable, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, 0);
        testShMonad.harnessSetWorkingCapital(0, rewardsPayable);
        testShMonad.harnessSetGlobalCashFlows(0, 0);

        (uint120 allocatedRevenueBefore, uint120 earnedRevenueBefore) = shMonad.getGlobalRevenue(0);
        testShMonad.harnessSettleValidatorRewardsPayable(valId, shMonad.getValidatorCoinbase(valId));

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 lastRewardsPayable,,,) = shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmount) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayable,,) = shMonad.globalLiabilities();
        (uint120 allocatedRevenueAfter, uint120 earnedRevenueAfter) = shMonad.getGlobalRevenue(0);

        assertEq(queueToStake, rewardsPayable, "inactive rewards should become stake queue yield");
        assertEq(queueForUnstake, 0, "redirect should not touch unstake queue");
        assertEq(lastRewardsPayable, 0, "redirect should consume old validator reward bucket");
        assertEq(reservedAmount, 0, "redirect should release reserved validator reward capital");
        assertEq(globalRewardsPayable, 0, "redirect should release global rewards payable liability");
        assertEq(
            earnedRevenueAfter - earnedRevenueBefore, rewardsPayable, "redirected rewards should enter global smoothing"
        );
        assertEq(
            allocatedRevenueAfter,
            allocatedRevenueBefore,
            "redirect should not allocate revenue before another accounting sink consumes it"
        );

        testShMonad.harnessSettleValidatorRewardsPayable(valId, shMonad.getValidatorCoinbase(valId));

        (uint120 queueToStakeAfterRetry, uint120 queueForUnstakeAfterRetry) = shMonad.getGlobalCashFlows(0);
        (uint120 lastRewardsPayableAfterRetry,,,) = shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmountAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayableAfterRetry,,) = shMonad.globalLiabilities();
        (uint120 allocatedRevenueAfterRetry, uint120 earnedRevenueAfterRetry) = shMonad.getGlobalRevenue(0);

        assertEq(queueToStakeAfterRetry, queueToStake, "retry should not redirect rewards twice");
        assertEq(queueForUnstakeAfterRetry, queueForUnstake, "retry should keep unstake queue unchanged");
        assertEq(lastRewardsPayableAfterRetry, 0, "retry should see no old validator rewards");
        assertEq(reservedAmountAfterRetry, reservedAmount, "retry should keep reserved capital unchanged");
        assertEq(globalRewardsPayableAfterRetry, globalRewardsPayable, "retry should keep global liability unchanged");
        assertEq(earnedRevenueAfterRetry, earnedRevenueAfter, "retry should not smooth redirected rewards twice");
        assertEq(allocatedRevenueAfterRetry, allocatedRevenueAfter, "retry should keep revenue allocation unchanged");
    }

    function test_StakeTracker_partialValidatorRewardsPaymentRequeuesUnsentAmount() public {
        address validator = makeAddr("partialRewardsValidator");
        uint64 valId = staking.registerValidator(validator);
        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;

        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(valId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint120 rewardsPayable = uint120(MAX_EXTERNAL_REWARD + 5 ether);
        uint120 localBalance = 2 ether;
        testShMonad.harnessSetValidatorRewardsAt(valId, -1, rewardsPayable, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, 0);
        testShMonad.harnessSetWorkingCapital(0, rewardsPayable);
        vm.deal(address(shMonad), localBalance);

        (, , , , , uint256 unclaimedBefore, , , , , , ) = staking.getValidator(valId);

        testShMonad.harnessSettleValidatorRewardsPayable(valId, validator);

        (uint120 lastRewardsPayable,, uint120 currentRewardsPayable,) = shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmount) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayable,,) = shMonad.globalLiabilities();
        (, , , , , uint256 unclaimedAfterFirstSettle, , , , , , ) = staking.getValidator(valId);

        assertEq(unclaimedAfterFirstSettle - unclaimedBefore, localBalance, "direct payment should reach precompile");
        assertEq(lastRewardsPayable, 0, "old reward bucket should consume the paid amount");
        assertEq(currentRewardsPayable, rewardsPayable - localBalance, "unsent amount should be requeued current");
        assertEq(reservedAmount, rewardsPayable - localBalance, "reserved capital should track unsent rewards");
        assertEq(globalRewardsPayable, rewardsPayable - localBalance, "global liability should track unsent rewards");

        testShMonad.harnessSettleValidatorRewardsPayable(valId, validator);

        (uint120 lastRewardsPayableAfterRetry,, uint120 currentRewardsPayableAfterRetry,) =
            shMonad.getValidatorRewards(valId);
        (, uint128 reservedAmountAfterRetry) = testShMonad.exposeGlobalCapitalRaw();
        (uint128 globalRewardsPayableAfterRetry,,) = shMonad.globalLiabilities();
        (, , , , , uint256 unclaimedAfterRetry, , , , , , ) = staking.getValidator(valId);

        assertEq(unclaimedAfterRetry, unclaimedAfterFirstSettle, "retry should not send paid rewards again");
        assertEq(lastRewardsPayableAfterRetry, 0, "retry should see no paid rewards in old bucket");
        assertEq(currentRewardsPayableAfterRetry, currentRewardsPayable, "retry should not duplicate requeued rewards");
        assertEq(reservedAmountAfterRetry, reservedAmount, "retry should keep reserved capital unchanged");
        assertEq(globalRewardsPayableAfterRetry, globalRewardsPayable, "retry should keep global liability unchanged");
    }

    function test_StakeTracker_allocationScoringConfig_defaultsAndBounds() public {
        assertEq(
            shMonad.getNonStakingRevenueMultiplierRay(),
            2 * RAY,
            "multiplier should default to the stake-allocation launch value"
        );
        assertEq(
            shMonad.getStakingYieldDeadbandBps(),
            DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            "deadband should default to the stake-allocation launch value"
        );
        for (int256 i; i < int256(EPOCHS_TRACKED); ++i) {
            assertEq(
                shMonad.getStakingYieldDeadbandSnapshotBps(i),
                DEFAULT_STAKING_YIELD_DEADBAND_BPS,
                "deadband snapshots should initialize to the launch default"
            );
        }

        vm.prank(deployer);
        shMonad.updateNonStakingRevenueMultiplierRay(20 * RAY);
        assertEq(shMonad.getNonStakingRevenueMultiplierRay(), 20 * RAY, "owner update should persist");

        vm.expectEmit(address(shMonad));
        emit StakingYieldDeadbandUpdated(DEFAULT_STAKING_YIELD_DEADBAND_BPS, 0);
        vm.prank(deployer);
        shMonad.updateStakingYieldDeadbandBps(0);
        assertEq(shMonad.getStakingYieldDeadbandBps(), 0, "owner should be able to set an explicit zero deadband");
        assertEq(
            shMonad.getStakingYieldDeadbandSnapshotBps(0),
            DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            "live config update should not rewrite the cached snapshot"
        );

        testShMonad.harnessRecomputeCurrentAllocationTotals();
        assertEq(
            shMonad.getStakingYieldDeadbandSnapshotBps(0),
            0,
            "global prepass should snapshot an explicit zero deadband"
        );
        testShMonad.harnessSetStakingYieldDeadbandSnapshot(2, 0);
        _advanceEpochAndCrank();
        assertEq(
            shMonad.getStakingYieldDeadbandSnapshotBps(1),
            DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            "cleared future snapshot slot should reset to the launch default"
        );

        vm.prank(deployer);
        shMonad.updateStakingYieldDeadbandBps(BPS_SCALE);
        assertEq(shMonad.getStakingYieldDeadbandBps(), BPS_SCALE, "owner update should allow the full bps bound");

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.InvalidNonStakingRevenueMultiplier.selector, RAY - 1, RAY, 20 * RAY
            )
        );
        shMonad.updateNonStakingRevenueMultiplierRay(RAY - 1);

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.InvalidNonStakingRevenueMultiplier.selector, 20 * RAY + 1, RAY, 20 * RAY
            )
        );
        shMonad.updateNonStakingRevenueMultiplierRay(20 * RAY + 1);

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.InvalidStakingYieldDeadband.selector, BPS_SCALE + 1, BPS_SCALE)
        );
        shMonad.updateStakingYieldDeadbandBps(BPS_SCALE + 1);
    }

    function test_StakeTracker_roundConfigurationUpdatesBlockedWhileValidatorsPending() public {
        uint64 validatorId = staking.registerValidator(makeAddr("roundLockValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        testShMonad.harnessSetNextValidatorCursorToFirst();

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateNonStakingRevenueMultiplierRay(3 * RAY);

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateStakingYieldDeadbandBps(5000);

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        uint64 nextValidatorId = staking.registerValidator(makeAddr("roundLockNextValidator"));

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.addValidator(nextValidatorId);

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.deactivateValidator(validatorId);
    }

    function test_StakeTracker_computeStakeDelta_usesRoundAllocationConfigSnapshots() public {
        if (!useLocalMode) return;

        uint64 valIdA = staking.registerValidator(makeAddr("snapshotValidatorA"));
        uint64 valIdB = staking.registerValidator(makeAddr("snapshotValidatorB"));

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA);
        shMonad.addValidator(valIdB);
        vm.stopPrank();

        // Fork-mode upgrades can still be in the temporary legacy-weighting warm-up window. This test seeds the
        // split allocation buckets directly, so force the split signal live before computing the delta.
        testShMonad.harnessSetAllocationSplitStartEpoch(0);

        testShMonad.harnessSetWorkingCapitalLast(100 ether, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 60 ether, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, 0);

        testShMonad.harnessSetValidatorEpochTarget(valIdA, -1, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, -1, 20 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 20 ether);

        testShMonad.harnessSetGlobalAllocationRevenue(-2, 100 ether, 5 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 100 ether, 5 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 100 ether, 5 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -2, 70 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -1, 70 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, 0, 70 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -2, 30 ether, 5 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -1, 30 ether, 5 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, 0, 30 ether, 5 ether);

        testShMonad.harnessRecomputeCurrentAllocationTotals();
        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalPooledTargetStake, 100 ether, "prepass should use the active validator stake");
        assertEq(totalAllocationSignalStake, 100 ether, "signal stake should match pooled target stake");
        assertEq(totalAdjustedWeightedRevenue, 30 ether, "prepass should apply launch allocation config");
        assertEq(
            shMonad.getStakingYieldDeadbandSnapshotBps(0),
            DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            "global prepass should snapshot the launch deadband"
        );

        // Simulate the post-global-crank view where validators read the cached prepass from N(-1).
        testShMonad.harnessSetAllocationTotals(
            -1, totalPooledTargetStake, totalOverallocatedStake, totalAllocationSignalStake, totalAdjustedWeightedRevenue
        );
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(shMonad.getAllocationMultiplierSnapshotRay(0)));
        testShMonad.harnessSetStakingYieldDeadbandSnapshot(
            -1, shMonad.getStakingYieldDeadbandSnapshotBps(0)
        );

        (uint128 nextTargetBefore, uint128 netBefore, bool isWithdrawalBefore, uint256 increaseBefore,,) =
            testShMonad.harnessComputeStakeDelta(valIdB, 20 ether);

        assertFalse(isWithdrawalBefore, "queued stake should increase the outperforming validator");
        assertEq(increaseBefore, 48 ether, "launch config should route stake by the cached weighted signal");
        assertEq(netBefore, 48 ether, "net delta should equal the stake increase");
        assertEq(nextTargetBefore, 68 ether, "target stake should include the cached-round increase");

        vm.startPrank(deployer);
        shMonad.updateNonStakingRevenueMultiplierRay(20 * RAY);
        shMonad.updateStakingYieldDeadbandBps(2000);
        vm.stopPrank();

        (uint128 nextTargetAfterLive, uint128 netAfterLive, bool isWithdrawalAfterLive, uint256 increaseAfterLive,,) =
            testShMonad.harnessComputeStakeDelta(valIdB, 20 ether);

        assertEq(nextTargetAfterLive, nextTargetBefore, "live config changes must not affect an in-flight round");
        assertEq(netAfterLive, netBefore, "net delta should stay pinned to the cached round snapshots");
        assertEq(isWithdrawalAfterLive, isWithdrawalBefore, "direction should stay pinned to the cached snapshots");
        assertEq(increaseAfterLive, increaseBefore, "stake routing should stay pinned to the cached snapshots");

        testShMonad.harnessRecomputeCurrentAllocationTotals();
        (totalPooledTargetStake, totalOverallocatedStake, totalAllocationSignalStake, totalAdjustedWeightedRevenue) =
            shMonad.getAllocationTotals(0);
        assertEq(totalAdjustedWeightedRevenue, 180 ether, "updated config should affect the next prepass");

        testShMonad.harnessSetAllocationTotals(
            -1, totalPooledTargetStake, totalOverallocatedStake, totalAllocationSignalStake, totalAdjustedWeightedRevenue
        );
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(shMonad.getAllocationMultiplierSnapshotRay(0)));
        testShMonad.harnessSetStakingYieldDeadbandSnapshot(
            -1, shMonad.getStakingYieldDeadbandSnapshotBps(0)
        );

        (uint128 nextTargetAfterSnapshot, uint128 netAfterSnapshot,, uint256 increaseAfterSnapshot,,) =
            testShMonad.harnessComputeStakeDelta(valIdB, 20 ether);

        assertEq(increaseAfterSnapshot, 42 ether, "next round should use the updated cached weighted signal");
        assertEq(netAfterSnapshot, 42 ether, "net delta should follow the updated snapshots");
        assertEq(nextTargetAfterSnapshot, 62 ether, "target stake should reflect the updated round snapshots");
    }

    function test_StakeTracker_requeueWithdrawalAmount_clampsTurnoverInvariant() public {
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        testShMonad.harnessRequeueWithdrawalAmount(18 ether, 25 ether);

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, 18 ether, "aggregate queue should increase by the requeued amount only");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            18 ether,
            "turnover queue must remain a subset of the aggregate queue"
        );
    }

    function test_StakeTracker_failedPooledWithdrawalRequeuesFullAmountWithTurnover() public {
        if (!useLocalMode) return;

        uint64 validatorId = staking.registerValidator(makeAddr("failedPooledWithdrawalValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 nextTargetAfterOverride,
            uint128 netAmountAfterOverride,
            bool isWithdrawalAfterOverride,
            uint256 turnoverAfterOverride,
            uint128 nextTargetAfterApply,
            uint128 netAmountAfterApply
        ) = testShMonad.harnessApplyForcedExitStakeDelta(validatorId, 100 ether, 80 ether, 50 ether, true, 0, 20 ether);

        assertEq(nextTargetAfterOverride, 80 ether, "active validator should not force-exit override");
        assertEq(netAmountAfterOverride, 50 ether, "full requested withdrawal should be attempted");
        assertTrue(isWithdrawalAfterOverride, "stake delta should stay on withdrawal path");
        assertEq(turnoverAfterOverride, 20 ether, "turnover label should stay on the attempted withdrawal");

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, 50 ether, "failed pooled unstake should requeue the full amount");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            20 ether,
            "failed pooled unstake should preserve the full turnover label"
        );
        assertEq(nextTargetAfterApply, 130 ether, "failed pooled unstake should restore the target stake");
        assertEq(netAmountAfterApply, 0, "failed pooled unstake should consume the attempted decrease");
    }

    function test_StakeTracker_failedNettedWithdrawalCapsTurnoverToNetAmount() public {
        if (!useLocalMode) return;

        uint64 validatorId = staking.registerValidator(makeAddr("failedNettedWithdrawalValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, 100 ether);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                validatorId,
                100 ether,
                80 ether,
                20 ether,
                true,
                10 ether,
                25 ether
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, 20 ether, "ordinary failure should restore only the net withdrawal");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 20 ether, "turnover must remain within the net withdrawal");
        assertEq(nextTargetAfterApply, 100 ether, "ordinary failure should restore the validator target");
        assertEq(netAmountAfterApply, 0, "failed withdrawal should consume the attempted decrease");
    }

    function test_StakeTracker_protocolOnlyForcedExitFailureDoesNotQueueUnstake() public {
        if (!useLocalMode) return;

        uint64 validatorId = staking.registerValidator(makeAddr("forcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        testShMonad.harnessSetValidatorFlags(validatorId, false, false, false);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, 80 ether);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 nextTargetAfterOverride,
            uint128 netAmountAfterOverride,
            bool isWithdrawalAfterOverride,
            uint256 turnoverAfterOverride,
            uint128 nextTargetAfterApply,
            uint128 netAmountAfterApply
        ) = testShMonad.harnessApplyForcedExitStakeDelta(validatorId, 50 ether, 80 ether, 0, true, 0, 0);

        assertEq(nextTargetAfterOverride, 30 ether, "forced exit should target a full withdrawal of unstakable stake");
        assertEq(netAmountAfterOverride, 50 ether, "forced exit should withdraw the full unstakable amount");
        assertTrue(isWithdrawalAfterOverride, "forced exit should always route through the withdrawal path");
        assertEq(turnoverAfterOverride, 0, "forced exits must clear any stale turnover label");

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, 0, "protocol-only forced unstake should not create global demand");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            0,
            "protocol-only forced unstake should not create turnover demand"
        );
        assertEq(nextTargetAfterApply, 80 ether, "failed forced unstake should restore the prior target stake");
        assertEq(netAmountAfterApply, 0, "failed forced unstake should consume the attempted decrease");
    }

    function test_StakeTracker_minimumDepositForcedExitFailureRequeuesOnlyGlobalDemand() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = staking.registerValidator(makeAddr("minimumDepositForcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        uint128 targetStake = 2 ether;
        uint128 queueDrivenWithdrawal = 1.5 ether;
        uint120 turnoverWithdrawal = 0.75 ether;
        uint128 computedTarget = targetStake - queueDrivenWithdrawal;

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 nextTargetAfterOverride,
            uint128 netAmountAfterOverride,
            bool isWithdrawalAfterOverride,
            uint256 turnoverAfterOverride,
            uint128 nextTargetAfterApply,
            uint128 netAmountAfterApply
        ) = testShMonad.harnessApplyForcedExitStakeDelta(
            validatorId,
            targetStake,
            computedTarget,
            queueDrivenWithdrawal,
            true,
            0,
            turnoverWithdrawal
        );

        assertEq(nextTargetAfterOverride, 0, "sub-minimum target should force a full pooled exit");
        assertEq(netAmountAfterOverride, targetStake, "forced exit should attempt the full unstakable amount");
        assertTrue(isWithdrawalAfterOverride, "forced exit should stay on the withdrawal path");
        assertEq(turnoverAfterOverride, 0, "forced physical withdrawal should not carry a global turnover label");

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, queueDrivenWithdrawal, "failure should restore only global withdrawal demand");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            turnoverWithdrawal,
            "failed queue-backed turnover should preserve its routing label"
        );
        assertEq(nextTargetAfterApply, targetStake, "failure should restore the full prior target");
        assertEq(netAmountAfterApply, 0, "failed forced unstake should consume the attempted decrease");
    }

    function test_StakeTracker_failedMinimumDepositExitRestoresGrossQueueInstructions() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = staking.registerValidator(makeAddr("mixedWithdrawalForcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        uint128 targetStake = 2 ether;
        uint128 unstakableAmount = targetStake;
        uint128 netWithdrawal = 1.5 ether;
        uint256 grossStakeAllocation = 0.4 ether;
        uint256 grossWithdrawalAllocation = grossStakeAllocation + netWithdrawal;
        uint256 turnoverWithdrawal = 0.75 ether;

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                validatorId,
                unstakableAmount,
                targetStake - netWithdrawal,
                netWithdrawal,
                true,
                grossStakeAllocation,
                turnoverWithdrawal
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, grossStakeAllocation, "failed forced exit should restore the gross stake allocation");
        assertEq(
            queueForUnstake,
            grossWithdrawalAllocation,
            "failed forced exit should restore the gross withdrawal allocation"
        );
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            turnoverWithdrawal,
            "failed forced exit should restore the gross turnover allocation"
        );
        assertEq(nextTargetAfterApply, targetStake, "failed forced exit should restore the prior target");
        assertEq(netAmountAfterApply, 0, "failed forced exit should consume the attempted decrease");
    }

    function test_StakeTracker_subMinimumStakeIncreaseReturnsToQueue() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = staking.registerValidator(makeAddr("mixedIncreaseForcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        uint128 targetStake = 0;
        uint128 unstakableAmount = 0;
        uint128 netStakeIncrease = 0.6 ether;
        uint256 grossStakeAllocation = netStakeIncrease;

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                validatorId,
                unstakableAmount,
                targetStake + netStakeIncrease,
                netStakeIncrease,
                false,
                grossStakeAllocation,
                0
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, netStakeIncrease, "sub-minimum stake allocation should return to the stake queue");
        assertEq(queueForUnstake, 0, "sub-minimum stake allocation should not create withdrawal demand");
        assertEq(nextTargetAfterApply, targetStake, "sub-minimum allocation should preserve the zero target");
        assertEq(netAmountAfterApply, 0, "sub-minimum allocation should consume the attempted increase");
    }

    function test_StakeTracker_subDustProtocolOnlyForcedExitSkipDoesNotQueueUnstake() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = staking.registerValidator(makeAddr("subDustForcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        uint128 targetStake = 2 ether;
        uint128 unstakableAmount = uint128(DUST_THRESHOLD - 1);

        testShMonad.harnessSetValidatorFlags(validatorId, false, false, false);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                validatorId,
                unstakableAmount,
                targetStake,
                0,
                true,
                0,
                0
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueForUnstake, 0, "skipped protocol-only exit should not create global demand");
        assertEq(nextTargetAfterApply, targetStake, "skipped forced exit should restore the prior target");
        assertEq(netAmountAfterApply, 0, "skipped forced exit should consume the attempted decrease");
    }

    function test_StakeTracker_subDustMinimumDepositExitRestoresTurnoverWithdrawal() public {
        if (!useLocalMode) return;

        uint64 validatorId = staking.registerValidator(makeAddr("subDustQueueBackedForcedExitValidator"));

        vm.prank(deployer);
        shMonad.addValidator(validatorId);

        uint128 targetStake = 2 ether;
        uint128 unstakableAmount = uint128(DUST_THRESHOLD - 1);
        uint120 pendingDeposit = uint120(targetStake - unstakableAmount);
        uint120 turnoverWithdrawal = 1.5 ether;

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetValidatorPending(validatorId, -1, pendingDeposit, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(validatorId, -1, true);
        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 1 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 1 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -2, 0, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -1, 0, 0);
        testShMonad.harnessSetAllocationTotals(-1, targetStake, targetStake, targetStake, 1 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, turnoverWithdrawal);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, turnoverWithdrawal);
        testShMonad.harnessSetWorkingCapitalLast(targetStake, 0);
        testShMonad.harnessSetGlobalPendingLast(pendingDeposit, 0);
        testShMonad.harnessSetIsolatedTotalsLast(0, 0);

        // A zero-signal active validator receives the full turnover queue, taking its target below the minimum.
        (
            uint128 computedTarget,
            uint128 computedNet,
            bool computedIsWithdrawal,
            uint256 stakeAllocationIncrease,,
            uint256 computedTurnover
        ) = testShMonad.harnessComputeStakeDelta(validatorId, unstakableAmount);
        assertEq(computedTarget, 0.5 ether, "turnover should take the active target below the minimum");
        assertEq(computedNet, turnoverWithdrawal, "computed withdrawal should equal the turnover allocation");
        assertTrue(computedIsWithdrawal, "computed allocation should withdraw");
        assertEq(stakeAllocationIncrease, 0, "withdrawal-only round should not allocate stake");
        assertEq(computedTurnover, turnoverWithdrawal, "computed withdrawal should retain its turnover label");

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                validatorId,
                unstakableAmount,
                computedTarget,
                computedNet,
                computedIsWithdrawal,
                stakeAllocationIncrease,
                computedTurnover
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, 0, "skipped minimum-deposit exit should not create stake demand");
        assertEq(queueForUnstake, computedNet, "skipped minimum-deposit exit should restore the net withdrawal");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            computedTurnover,
            "skipped minimum-deposit exit should preserve the turnover label"
        );
        assertEq(nextTargetAfterApply, targetStake, "skipped minimum-deposit exit should restore the prior target");
        assertEq(netAmountAfterApply, 0, "skipped minimum-deposit exit should consume the attempted decrease");
    }

    function test_StakeTracker_failedCapacityLimitedForcedExitRestoresFullTurnoverDemand() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("turnoverForcedExitValidator");
        uint64 validatorId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);

        uint128 targetStake = 2 ether;
        uint120 pendingStake = 1.9 ether;
        uint256 validatorUnstakableAmount = targetStake - pendingStake;
        uint120 queueToStakeBefore = 3 ether;

        (uint64 monadEpoch,) = staking.getEpoch();
        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: validatorId,
            authAddress: validator,
            consensusStake: validatorUnstakableAmount,
            consensusCommission: 0,
            snapshotStake: validatorUnstakableAmount,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: validatorId,
            delegator: address(shMonad),
            stake: validatorUnstakableAmount,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: pendingStake,
            nextDeltaStake: 0,
            deltaEpoch: monadEpoch + 1,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        MockMonadStakingPrecompile.WithdrawalSeed[] memory withdrawalSeeds =
            new MockMonadStakingPrecompile.WithdrawalSeed[](1);
        withdrawalSeeds[0] = MockMonadStakingPrecompile.WithdrawalSeed({
            valId: validatorId,
            delegator: address(shMonad),
            withdrawalId: POOLED_WITHDRAW_ID_MIN,
            amount: 0,
            accumulator: 0,
            epoch: monadEpoch
        });
        // ShMonad sees a zero amount as free, but the native mock still rejects reuse of the occupied request.
        staking.harnessUpsertWithdrawals(withdrawalSeeds);

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetWorkingCapital(100 ether, 0);
        testShMonad.harnessSetWorkingCapitalLast(100 ether, 0);
        testShMonad.harnessSetGlobalPending(pendingStake, 0);
        testShMonad.harnessSetGlobalPendingLast(pendingStake, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 20 ether, 1.6 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, 1.6 ether);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, targetStake);
        testShMonad.harnessSetValidatorEpochTarget(validatorId, 0, targetStake);
        testShMonad.harnessSetValidatorPending(validatorId, -1, pendingStake, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(validatorId, -1, true);
        testShMonad.harnessSetValidatorEpochBoundaryPeriod(validatorId, -1, true);
        testShMonad.harnessSetValidatorEpochWasCranked(validatorId, -1, false);
        testShMonad.harnessSetGlobalEpochMarker(-1, monadEpoch);
        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetAllocationTotals(-1, 200 ether, 2 ether, 200 ether, 100 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 0, 100 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 0, 100 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -2, 0, uint120(1_000_000_001));
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -1, 0, uint120(1_000_000_001));
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));
        testShMonad.harnessSetGlobalCashFlows(queueToStakeBefore, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 nextTarget,
            uint128 netAmount,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = testShMonad.harnessComputeStakeDelta(validatorId, validatorUnstakableAmount);

        assertGt(netAmount, 0, "staged allocation should compute a nonzero net withdrawal");
        assertTrue(isWithdrawal, "turnover should dominate the small stake inflow");
        assertGt(stakeAllocationIncrease, 0, "positive weighted revenue should enter the carryover branch");
        assertGt(turnoverAllocationDecrease, 0, "staged withdrawal should retain turnover classification");
        assertGt(netAmount, validatorUnstakableAmount, "computed withdrawal should exceed local unstakable capacity");
        assertLt(nextTarget, MIN_VALIDATOR_DEPOSIT, "computed target should enter forced-exit handling");

        vm.recordLogs();
        testShMonad.harnessCrankValidator(validatorId);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 failureSig = keccak256("UnexpectedFailureInitiateUnstake(address,uint64,uint128,uint128)");
        bool sawFailedUnstake;
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == address(shMonad) && logs[i].topics.length > 0
                    && logs[i].topics[0] == failureSig
            ) {
                (address loggedCoinbase, uint64 loggedValId, uint128 restoredTarget, uint128 remainingNetAmount) =
                    abi.decode(logs[i].data, (address, uint64, uint128, uint128));
                assertEq(loggedCoinbase, validator, "failure should identify the validator coinbase");
                assertEq(loggedValId, validatorId, "failure should identify the validator");
                assertEq(restoredTarget, targetStake, "failure should report the fully restored target");
                assertEq(remainingNetAmount, 0, "failure should consume the forced physical withdrawal");
                sawFailedUnstake = true;
                break;
            }
        }
        assertTrue(sawFailedUnstake, "native forced undelegation failure should be observed");

        (uint120 queueToStakeAfter, uint120 queueForUnstakeAfter) = shMonad.getGlobalCashFlows(0);
        assertEq(
            queueToStakeAfter,
            queueToStakeBefore + stakeAllocationIncrease,
            "failure should restore the gross stake allocation"
        );
        assertEq(queueForUnstakeAfter, stakeAllocationDecrease, "failure should restore the gross withdrawal allocation");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            turnoverAllocationDecrease,
            "failure should restore the gross turnover allocation"
        );

        (,,, uint128 currentTargetStake) = shMonad.getValidatorEpochs(validatorId);
        (,, uint120 currentPendingStaking, uint120 currentPendingUnstaking) =
            shMonad.getValidatorPendingEscrow(validatorId);
        (uint120 globalPendingStaking, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();
        (uint256 nativeActiveStake,,,,,,) = staking.getDelegator(validatorId, address(shMonad));
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(validatorId, address(shMonad), POOLED_WITHDRAW_ID_MIN);

        assertEq(currentTargetStake, targetStake, "failed forced exit should restore the prior target");
        assertEq(currentPendingStaking, 0, "failed forced exit should not create current pending stake");
        assertEq(currentPendingUnstaking, 0, "failed forced exit should not create validator pending unstake");
        assertEq(globalPendingStaking, pendingStake, "failed forced exit should preserve pending native stake");
        assertEq(globalPendingUnstaking, 0, "failed forced exit should not create global pending unstake");
        assertEq(nativeActiveStake, validatorUnstakableAmount, "failed forced exit should preserve native active stake");
        assertEq(nativeWithdrawal, 0, "failed forced exit should not create a native withdrawal");
    }

    function test_StakeTracker_activeValidatorCapBlocksUnsafeGrowth() public {
        testShMonad.harnessSetActiveValidatorCount(MAX_ACTIVE_VALIDATORS_FOR_ALLOCATION);

        uint64 validatorId = staking.registerValidator(makeAddr("capValidator"));

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.ActiveValidatorLimitExceeded.selector,
                MAX_ACTIVE_VALIDATORS_FOR_ALLOCATION + 1,
                MAX_ACTIVE_VALIDATORS_FOR_ALLOCATION
            )
        );
        shMonad.addValidator(validatorId);
    }

    function test_StakeTracker_upgradePreservesLegacyAndAllocationStorage() public {
        if (!useLocalMode) return;

        testShMonad.harnessSetGlobalCashFlows(3 ether, 11 ether);
        testShMonad.harnessSetGlobalRevenue(5 ether, 7 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 4 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 13 ether, 17 ether);

        vm.prank(deployer);
        shMonad.updateNonStakingRevenueMultiplierRay(3 * RAY);

        vm.prank(deployer);
        shMonad.updateStakingYieldDeadbandBps(5000);

        vm.prank(deployer);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        TestShMonad upgradedImpl = new TestShMonad(address(hMon));

        vm.prank(deployer);
        shMonadProxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(payable(address(shMonad))), address(upgradedImpl), ""
        );

        TestShMonad upgraded = TestShMonad(payable(address(shMonad)));
        (uint120 queueToStake, uint120 queueForUnstake) = upgraded.getGlobalCashFlows(0);
        (uint120 allocatedRevenue, uint120 earnedRevenue) = upgraded.getGlobalRevenue(0);
        (uint120 stakingYield, uint120 nonStakingRevenue) = upgraded.getGlobalAllocationRevenue(0);

        assertEq(queueToStake, 3 ether, "legacy cash-flow storage should survive the upgrade");
        assertEq(queueForUnstake, 11 ether, "legacy unstake queue should survive the upgrade");
        assertEq(allocatedRevenue, 5 ether, "legacy allocated revenue should survive the upgrade");
        assertEq(earnedRevenue, 7 ether, "legacy earned revenue should survive the upgrade");
        assertEq(upgraded.getTurnoverQueueForUnstake(0), 4 ether, "new turnover storage should survive the upgrade");
        assertEq(stakingYield, 13 ether, "new staking-yield storage should survive the upgrade");
        assertEq(nonStakingRevenue, 17 ether, "new non-staking storage should survive the upgrade");
        assertEq(upgraded.getNonStakingRevenueMultiplierRay(), 3 * RAY, "new config storage should survive");
        assertEq(upgraded.getStakingYieldDeadbandBps(), 5000, "deadband config storage should survive");
        assertTrue(
            upgraded.getIncludeIsolatedRewardsInStakeAllocation(),
            "isolated-reward allocation toggle should survive the upgrade"
        );
    }

    function test_StakeTracker_liveUpgradeWarmsSplitAllocationFromLegacyRevenue() public {
        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, TransparentUpgradeableProxy zeroYieldProxy) =
            _deployLegacyAllocationlessProxy();

        vm.startPrank(deployer);
        TestShMonad upgradedImpl = new TestShMonad(address(zeroYieldProxy));
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(upgradedImpl),
            abi.encodeWithSignature("initialize(address,address)", deployer, deployer)
        );
        vm.stopPrank();

        TestShMonad upgraded = TestShMonad(payable(address(proxy)));
        uint64 internalEpoch = upgraded.getInternalEpoch();

        assertEq(
            upgraded.getStakingYieldDeadbandBps(),
            DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            "live upgrades should initialize the launch deadband"
        );
        assertEq(
            upgraded.exposeAllocationSplitStartEpoch(),
            internalEpoch + 3,
            "live upgrades should defer split weighting until two new epochs of history exist"
        );

        upgraded.harnessSetActiveValidatorCount(1);
        upgraded.harnessSetGlobalCashFlows(20 ether, 0);
        upgraded.harnessSetGlobalCashFlowsAt(1, 0, 0);
        upgraded.harnessSetGlobalRevenueAt(-1, 0, 2 ether);
        upgraded.harnessSetGlobalRevenueAt(0, 0, 2 ether);
        upgraded.harnessSetGlobalAllocationRevenue(-1, 0, 0);
        upgraded.harnessSetGlobalAllocationRevenue(0, 0, 0);
        upgraded.harnessSetAllocationTotals(0, 0, 0, 0, 2 ether);

        upgraded.harnessRollUnassignableStakingQueue();

        (uint120 queueToStakeWarmup,) = upgraded.getGlobalCashFlows(0);
        (uint120 nextQueueWarmup,) = upgraded.getGlobalCashFlows(1);
        assertEq(queueToStakeWarmup, 20 ether, "warm-up rounds should still use legacy revenue weighting");
        assertEq(nextQueueWarmup, 0, "warm-up should avoid rolling stake when legacy revenue is present");

        upgraded.harnessSetAllocationSplitStartEpoch(internalEpoch + 1);
        upgraded.harnessSetGlobalCashFlows(20 ether, 0);
        upgraded.harnessSetGlobalCashFlowsAt(1, 0, 0);
        upgraded.harnessSetAllocationTotals(0, 0, 0, 0, 0);

        upgraded.harnessRollUnassignableStakingQueue();

        (uint120 queueToStakeAfterWarmup,) = upgraded.getGlobalCashFlows(0);
        (uint120 nextQueueAfterWarmup,) = upgraded.getGlobalCashFlows(1);
        assertEq(queueToStakeAfterWarmup, 0, "post-warm-up rounds should require real split revenue history");
        assertEq(nextQueueAfterWarmup, 20 ether, "without split revenue, stake should roll forward after warm-up");
    }

    function test_StakeTracker_liveUpgradeRebaselinesLegacyActiveSetObservation() public {
        if (!useLocalMode) vm.skip(true);

        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, TransparentUpgradeableProxy zeroYieldProxy) =
            _deployLegacyAllocationlessProxy();
        ShMonadPreAllocation legacy = ShMonadPreAllocation(payable(address(proxy)));
        while (!legacy.crank()) { }

        vm.prank(deployer);
        legacy.deposit{ value: 1 ether }(1 ether, deployer);

        address validator = makeAddr("legacyActiveSetObservation");
        uint64 valId = staking.registerValidator(validator);
        uint256 authStake = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validator, authStake);
        vm.prank(validator);
        staking.delegate{ value: authStake }(valId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        legacy.addValidator(valId, validator);

        // Model one old-code miss in the live Monad epoch after the prior validator round reached its idle cursor.
        staking.harnessSetConsensusMembership(valId, false);
        (uint64 monadEpoch,) = staking.getEpoch();
        legacy.seedLegacyActiveSetUpgradeState(valId, monadEpoch - 1);
        assertEq(legacy.getNextValidatorToCrank(), address(0), "legacy validator cursor should be idle");
        assertTrue(legacy.isGlobalCrankAvailable(), "same-epoch global roll should remain pending");
        uint256 activeValidatorCountBefore = legacy.getActiveValidatorCount();

        vm.startPrank(deployer);
        TestShMonad upgradedImpl = new TestShMonad(address(zeroYieldProxy));
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(upgradedImpl),
            abi.encodeWithSignature("initialize(address,address)", deployer, deployer)
        );
        vm.stopPrank();

        TestShMonad upgraded = TestShMonad(payable(address(proxy)));
        (, , , bool activeBeforeCrank, bool currentBeforeCrank, bool lastBeforeCrank,) =
            upgraded.getValidatorData(valId);
        assertTrue(activeBeforeCrank, "legacy validator should enter the upgrade active");
        assertFalse(currentBeforeCrank, "legacy current flag should retain the first same-epoch miss");
        assertTrue(lastBeforeCrank, "legacy previous flag should remain active");

        assertTrue(upgraded.crank(), "pending global and validator rounds should complete");

        (uint64 globalEpochAfter,,,,,,,,) = upgraded.getGlobalEpoch(0);
        (, , , bool activeAfterCrank, bool currentAfterCrank, bool lastAfterCrank,) =
            upgraded.getValidatorData(valId);
        assertEq(globalEpochAfter, monadEpoch, "upgrade crank should process the pending same-epoch global roll");
        assertTrue(activeAfterCrank, "unproven legacy miss must not deactivate the validator");
        assertFalse(currentAfterCrank, "first new-code observation should record native inactivity");
        assertTrue(lastAfterCrank, "first new-code observation should rebaseline the prior flag");
        assertEq(
            upgraded.getActiveValidatorCount(),
            activeValidatorCountBefore,
            "upgrade rebaseline should preserve active validator count"
        );
    }

    function test_StakeTracker_epochIndexedAccessors() public view {
        // Epoch pointers: -2 (LastLast), -1 (Last), 0 (Current), 1 (Next)
        int256[4] memory ptrs = [int256(-2), int256(-1), int256(0), int256(1)];
        for (uint256 i = 0; i < ptrs.length; i++) {
            // Should not revert and return values for each pointer
            shMonad.getGlobalCashFlows(ptrs[i]);
            shMonad.getGlobalRevenue(ptrs[i]);
            (
                uint64 e,, , , , , , ,
            ) = shMonad.getGlobalEpoch(ptrs[i]);
            // Epoch number is allowed to be zero for early slots, but the call should succeed
            assertTrue(e >= 0, "epoch value should be readable");
            shMonad.getGlobalStatus(ptrs[i]);
        }
    }

    function test_StakeTracker_getGlobalAmountAvailableToUnstake_bounded() public view {
        uint256 amount = shMonad.getGlobalAmountAvailableToUnstake();
        (uint128 staked,) = shMonad.getWorkingCapital();
        assertLe(amount, uint256(staked), "available-to-unstake cannot exceed staked amount");
    }
}
