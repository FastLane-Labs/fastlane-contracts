// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { POOLED_WITHDRAW_ID_MIN, RAY } from "../../src/shmonad/Constants.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";

contract InactiveValidatorAllocationTest is ShMonadBaseTest {
    uint128 internal constant VALIDATOR_STAKE = 100 ether;
    uint120 internal constant ISOLATED_STAKE = 40 ether;
    uint120 internal constant ISOLATED_REWARD = 5 ether;
    uint120 internal constant POOLED_ALLOCATION = 600 ether;
    uint120 internal constant ACTIVE_WEIGHT = 100 ether;
    uint120 internal constant INACTIVE_WEIGHT = 50 ether;
    uint120 internal constant DOMINANT_WEIGHT = 99 ether;
    uint120 internal constant ELIGIBLE_WEIGHT = 1 ether;

    function setUp() public override {
        super.setUp();
        if (!useLocalMode) vm.skip(true);
    }

    function test_inactiveValidatorDoesNotShareActiveStakeAllocation() public {
        uint64 activeValidatorId = _addAllocationValidator("activeAllocationValidator", true, ACTIVE_WEIGHT);
        uint64 inactiveValidatorId = _addAllocationValidator("inactiveAllocationValidator", false, INACTIVE_WEIGHT);
        _setAllocationRound(60 ether, 0, 0);

        (uint128 activeTarget, uint128 activeNet, bool activeIsWithdrawal, uint256 activeIncrease,,) =
            shMonad.harnessComputeStakeDelta(activeValidatorId, VALIDATOR_STAKE);
        (uint128 inactiveTarget, uint128 inactiveNet,, uint256 inactiveIncrease,, uint256 inactiveTurnover) =
            shMonad.harnessComputeStakeDelta(inactiveValidatorId, VALIDATOR_STAKE);

        assertEq(activeIncrease, 60 ether, "active validator should retain its full allocation share");
        assertEq(activeNet, 60 ether, "active validator net increase should remain unchanged");
        assertEq(activeTarget, 160 ether, "active validator target should include its allocation");
        assertFalse(activeIsWithdrawal, "active validator should remain on the staking path");

        assertEq(inactiveIncrease, 0, "inactive validator must not share the active allocation denominator");
        assertEq(inactiveTurnover, 0, "inactive validator must not receive turnover allocation");
        assertEq(inactiveNet, 0, "inactive validator should have no queue-driven stake delta");
        assertEq(inactiveTarget, VALIDATOR_STAKE, "inactive validator target should await its forced exit");
    }

    function test_inactiveValidatorRetainsOnlyPoolWideWithdrawalDemand() public {
        uint64 inactiveValidatorId = _addAllocationValidator("inactiveWithdrawalValidator", false, INACTIVE_WEIGHT);
        _setAllocationRound(60 ether, 80 ether, 30 ether);
        shMonad.harnessSetGlobalCashFlows(0, 0);
        shMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 nextTarget,
            uint128 netAmount,
            bool isWithdrawal,
            uint256 stakeIncrease,
            uint256 stakeDecrease,
            uint256 turnoverDecrease
        ) = shMonad.harnessComputeStakeDelta(inactiveValidatorId, VALIDATOR_STAKE);

        // The 50 MON non-turnover queue is apportioned over 200 MON of global capacity.
        assertEq(stakeDecrease, 25 ether, "inactive validator should retain its pool-wide withdrawal share");
        assertEq(netAmount, 25 ether, "only pool-wide withdrawal demand should affect the net delta");
        assertEq(nextTarget, 75 ether, "target should reflect only pool-wide withdrawal demand");
        assertTrue(isWithdrawal, "pool-wide demand should remain on the withdrawal path");
        assertEq(stakeIncrease, 0, "inactive validator must not receive stake allocation");
        assertEq(turnoverDecrease, 0, "inactive validator must not receive turnover allocation");

        (,,,, uint128 appliedTarget, uint128 appliedNet) = shMonad.harnessApplyForcedExitStakeDelta(
            inactiveValidatorId,
            VALIDATOR_STAKE,
            nextTarget,
            netAmount,
            isWithdrawal,
            stakeIncrease,
            turnoverDecrease
        );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, 0, "failed inactive exit must not restore stake allocation");
        assertEq(queueForUnstake, 25 ether, "failed inactive exit should restore pool-wide withdrawal demand");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "failed inactive exit must not restore turnover");
        assertEq(appliedTarget, VALIDATOR_STAKE, "failed inactive exit should restore the prior target");
        assertEq(appliedNet, 0, "failed inactive exit should consume the attempted physical withdrawal");
    }

    function test_inactiveValidatorDoesNotShareLegacyStakeAllocation() public {
        uint64 inactiveValidatorId = _addAllocationValidator("inactiveLegacyValidator", false, INACTIVE_WEIGHT);
        _setAllocationRound(60 ether, 0, 0);
        shMonad.harnessSetAllocationSplitStartEpoch(type(uint64).max);

        (uint128 nextTarget, uint128 netAmount,, uint256 stakeIncrease,, uint256 turnoverDecrease) =
            shMonad.harnessComputeStakeDelta(inactiveValidatorId, VALIDATOR_STAKE);

        assertEq(stakeIncrease, 0, "inactive validator must not receive legacy stake allocation");
        assertEq(turnoverDecrease, 0, "inactive validator must not receive legacy turnover allocation");
        assertEq(netAmount, 0, "inactive validator should have no legacy queue-driven delta");
        assertEq(nextTarget, VALIDATOR_STAKE, "inactive validator target should await its forced exit");
    }

    function test_successfulInactiveExitDoesNotCreateStakeCarryover() public {
        uint64 inactiveValidatorId = _addAllocationValidator("inactiveExitValidator", false, INACTIVE_WEIGHT);
        _seedNativeStake(inactiveValidatorId, VALIDATOR_STAKE);
        _setAllocationRound(60 ether, 0, 0);
        shMonad.harnessSetGlobalCashFlows(0, 0);
        shMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (
            uint128 computedTarget,
            uint128 computedNet,
            bool computedIsWithdrawal,
            uint256 stakeIncrease,,
            uint256 turnoverDecrease
        ) = shMonad.harnessComputeStakeDelta(inactiveValidatorId, VALIDATOR_STAKE);

        (,,,, uint128 appliedTarget, uint128 appliedNet) = shMonad.harnessApplyForcedExitStakeDelta(
            inactiveValidatorId,
            VALIDATOR_STAKE,
            computedTarget,
            computedNet,
            computedIsWithdrawal,
            stakeIncrease,
            turnoverDecrease
        );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(stakeIncrease, 0, "inactive validator must not calculate a stake allocation");
        assertEq(queueToStake, 0, "forced exit must not create stake carryover");
        assertEq(queueForUnstake, 0, "protocol-only forced exit must not create withdrawal demand");
        assertEq(appliedTarget, 0, "successful forced exit should remove the active stake");
        assertEq(appliedNet, VALIDATOR_STAKE, "successful forced exit should withdraw the active stake");
    }

    function test_validatorCranksConserveStakeQueueAcrossInactiveCleanup() public {
        _excludeExistingValidatorsFromAllocation();
        uint64 activeValidatorId = _addAllocationValidator("crankedActiveValidator", true, ACTIVE_WEIGHT);
        uint64 inactiveValidatorId = _addAllocationValidator("crankedInactiveValidator", false, INACTIVE_WEIGHT);
        _seedNativeStake(activeValidatorId, VALIDATOR_STAKE);
        _seedNativeStake(inactiveValidatorId, VALIDATOR_STAKE);

        shMonad.harnessSetValidatorAllocationRevenue(activeValidatorId, 0, ACTIVE_WEIGHT, 0);
        shMonad.harnessSetValidatorAllocationRevenue(inactiveValidatorId, 0, INACTIVE_WEIGHT, 0);
        shMonad.harnessSetGlobalAllocationRevenue(-2, ACTIVE_WEIGHT, 0);
        shMonad.harnessSetGlobalAllocationRevenue(-1, ACTIVE_WEIGHT + INACTIVE_WEIGHT, 0);
        shMonad.harnessSetGlobalAllocationRevenue(0, ACTIVE_WEIGHT + INACTIVE_WEIGHT, 0);
        shMonad.harnessSetAllocationSplitStartEpoch(0);

        vm.prank(deployer);
        shMonad.updateStakingYieldDeadbandBps(0);
        shMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            uint128 totalAllocationSignalStake,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalPooledTargetStake, VALIDATOR_STAKE, "prepass should include only active pooled stake");
        assertEq(totalAllocationSignalStake, VALIDATOR_STAKE, "prepass should include only active signal stake");
        assertEq(totalAdjustedWeightedRevenue, ACTIVE_WEIGHT, "prepass should cache only active weighted revenue");

        // Mirror the global-crank ring-buffer handoff while keeping the production prepass result authoritative.
        shMonad.harnessSetAllocationTotals(
            -1,
            totalPooledTargetStake,
            totalOverallocatedStake,
            totalAllocationSignalStake,
            totalAdjustedWeightedRevenue
        );
        shMonad.harnessSetAllocationMultiplierSnapshot(
            -1, uint128(shMonad.getAllocationMultiplierSnapshotRay(0))
        );
        shMonad.harnessSetStakingYieldDeadbandSnapshot(
            -1, shMonad.getStakingYieldDeadbandSnapshotBps(0)
        );
        shMonad.harnessSetGlobalCashFlowsAt(-1, 60 ether, 0);
        shMonad.harnessSetTurnoverQueueForUnstake(-1, 0);
        shMonad.harnessSetGlobalCashFlows(0, 0);
        shMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        shMonad.harnessSetWorkingCapital(200 ether, 0);
        shMonad.harnessSetWorkingCapitalLast(200 ether, 0);
        shMonad.harnessSetGlobalPending(0, 0);
        shMonad.harnessSetGlobalPendingLast(0, 0);
        shMonad.harnessSetAtomicCapital(0, 0);
        shMonad.harnessSetGlobalLiabilities(0, 0);
        shMonad.harnessSetIsolatedTotalAssets(0);
        shMonad.harnessSetIsolatedLiquidAssets(0);
        shMonad.harnessSetValidatorEpochWasCranked(activeValidatorId, -1, false);
        shMonad.harnessSetValidatorEpochWasCranked(inactiveValidatorId, -1, false);
        vm.deal(address(shMonad), 60 ether);

        shMonad.harnessCrankValidator(activeValidatorId);
        (uint120 queueAfterActive,) = shMonad.getGlobalCashFlows(0);
        (uint120 activePendingStaking,) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(activeValidatorId), 0);
        assertEq(queueAfterActive, 0, "active validator should consume the backed stake queue");
        assertEq(activePendingStaking, 60 ether, "active validator should receive the full allocation");

        shMonad.harnessCrankValidator(inactiveValidatorId);
        (uint120 queueAfterInactive, uint120 withdrawalQueueAfterInactive) = shMonad.getGlobalCashFlows(0);
        (, uint120 inactivePendingUnstaking) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(inactiveValidatorId), 0);
        assertEq(queueAfterInactive, 0, "inactive cleanup must not recreate the consumed stake queue");
        assertEq(withdrawalQueueAfterInactive, 0, "protocol-only cleanup must not create withdrawal demand");
        assertEq(inactivePendingUnstaking, VALIDATOR_STAKE, "inactive validator should still force-withdraw");
    }

    function test_confirmedNativeInactivityRequeuesPooledAllocationBeforeDeactivation() public {
        (uint64 validatorId, uint64 firstObservationEpoch) =
            _prepareValidatorAfterFirstInactiveObservation("confirmedInactivity");
        _prepareAllocationCrank(validatorId);

        // The second inactive observation is recorded during this crank, before protocol deactivation rolls.
        staking.harnessSetEpoch(firstObservationEpoch + 1, false);
        shMonad.harnessCrankValidator(validatorId);

        (,,, bool isActive, bool inActiveSetCurrent, bool inActiveSetLast,) =
            shMonad.getValidatorData(validatorId);
        assertFalse(isActive, "confirmed native inactivity should begin protocol deactivation");
        assertFalse(inActiveSetCurrent, "current native observation should remain inactive");
        assertFalse(inActiveSetLast, "previous native observation should remain inactive");

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 pendingStaking, uint120 pendingUnstaking) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(validatorId), 0);
        (uint256 nativeActiveStake,,, uint256 nativePendingStake,,,) =
            staking.getDelegator(validatorId, address(shMonad));

        assertEq(queueToStake, POOLED_ALLOCATION, "rejected allocation should return to the pooled queue");
        assertEq(queueForUnstake, 0, "protocol removal should not create pooled withdrawal demand");
        assertEq(pendingStaking, 0, "confirmed inactive validator must not receive pending stake");
        assertEq(pendingUnstaking, VALIDATOR_STAKE, "existing validator stake should begin exiting");
        assertEq(nativeActiveStake, 0, "existing active stake should be undelegated");
        assertEq(nativePendingStake, 0, "no fresh native delegation should be scheduled");
        assertEq(
            shMonad.exposePooledDepositActivationEpoch(validatorId, 0),
            0,
            "rejected allocation must not create activation metadata"
        );
    }

    function test_confirmedNativeInactivityUnwindsIsolatedStakeWithoutRestakingRewards() public {
        (uint64 validatorId, uint64 firstObservationEpoch) =
            _prepareValidatorAfterFirstInactiveObservation("isolatedInactivity");
        _prepareAllocationCrank(validatorId);

        _seedNativeStake(validatorId, VALIDATOR_STAKE + ISOLATED_STAKE);
        staking.harnessSetConsensusMembership(validatorId, false);
        shMonad.harnessSetIsolatedStake(validatorId, ISOLATED_STAKE, 0);
        shMonad.harnessSetIsolatedTotalAssets(ISOLATED_STAKE);
        shMonad.harnessSetIsolatedLiquidAssets(0);
        shMonad.harnessSetIsolatedTotalShares(validatorId, ISOLATED_STAKE);
        shMonad.harnessSetIsolatedSnapshots(validatorId, uint120(VALIDATOR_STAKE), ISOLATED_STAKE);
        shMonad.harnessCreditIsolatedRewards(validatorId, ISOLATED_REWARD);
        vm.deal(address(shMonad), POOLED_ALLOCATION + ISOLATED_REWARD);

        staking.harnessSetEpoch(firstObservationEpoch + 1, false);
        shMonad.harnessCrankValidator(validatorId);

        (
            uint120 activeStake,
            uint120 pendingStake,
            uint120 pendingUnstake,
            uint120 queuedRestake,
            uint120 queuedUnstake,
            uint120 idleAssets,,,,,,,
            bool isolatedWithdrawalPending
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActiveStake,,, uint256 nativePendingStake,,,) =
            staking.getDelegator(validatorId, address(shMonad));

        assertEq(activeStake, 0, "confirmed inactive isolated stake should leave the active position");
        assertEq(pendingStake, 0, "confirmed inactivity must not create isolated pending stake");
        assertEq(pendingUnstake, ISOLATED_STAKE, "active isolated stake should begin exiting immediately");
        assertEq(queuedRestake, 0, "queued isolated rewards must not be restaked");
        assertEq(queuedUnstake, 0, "initiated isolated withdrawal should consume the exit queue");
        assertEq(idleAssets, ISOLATED_REWARD, "queued isolated rewards should remain liquid for holders");
        assertTrue(isolatedWithdrawalPending, "isolated withdrawal should be pending in the precompile");
        assertEq(nativeActiveStake, 0, "pooled and isolated active stake should both begin exiting");
        assertEq(nativePendingStake, 0, "confirmed inactivity must not schedule any native delegation");
    }

    function test_confirmedNativeInactivityDefersRejectedShareToNextAllocationRound() public {
        (uint64 inactiveValidatorId, uint64 firstObservationEpoch) =
            _prepareValidatorAfterFirstInactiveObservation("dominantInactiveSignal", DOMINANT_WEIGHT);
        uint64 eligibleValidatorId = _addAllocationValidator("eligibleMinoritySignal", true, ELIGIBLE_WEIGHT);
        _seedNativeStake(eligibleValidatorId, VALIDATOR_STAKE);
        _prepareAllocationCrank(inactiveValidatorId);

        shMonad.harnessSetAllocationTotals(
            -1,
            VALIDATOR_STAKE * 2,
            VALIDATOR_STAKE,
            VALIDATOR_STAKE * 2,
            ACTIVE_WEIGHT
        );
        shMonad.harnessSetWorkingCapital(VALIDATOR_STAKE * 2, 0);
        shMonad.harnessSetWorkingCapitalLast(VALIDATOR_STAKE * 2, 0);
        shMonad.harnessSetGlobalStakedAmount(VALIDATOR_STAKE * 2);
        shMonad.harnessSetValidatorEpochWasCranked(eligibleValidatorId, -1, false);

        staking.harnessSetEpoch(firstObservationEpoch + 1, false);
        shMonad.harnessCrankValidator(eligibleValidatorId);
        shMonad.harnessCrankValidator(inactiveValidatorId);

        (uint120 queueToStake,) = shMonad.getGlobalCashFlows(0);
        (uint120 eligiblePendingStaking,) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(eligibleValidatorId), 0);
        (uint120 inactivePendingStaking, uint120 inactivePendingUnstaking) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(inactiveValidatorId), 0);

        assertEq(eligiblePendingStaking, 6 ether, "eligible validator should receive its fixed-round share");
        assertEq(inactivePendingStaking, 0, "confirmed inactive validator must reject its dominant share");
        assertEq(inactivePendingUnstaking, VALIDATOR_STAKE, "confirmed inactive validator should begin exiting");
        assertEq(queueToStake, 594 ether, "rejected share should remain queued for the next allocation round");
        assertEq(address(shMonad).balance, 594 ether, "deferred allocation should remain liquid in ShMonad");
    }

    function test_confirmedNativeInactivityFailedMixedExitRestoresGrossQueues() public {
        (uint64 validatorId, uint64 firstObservationEpoch) =
            _prepareValidatorAfterFirstInactiveObservation("failedMixedInactivity", INACTIVE_WEIGHT);
        _prepareAllocationCrank(validatorId, 180 ether, 80 ether, 30 ether);
        shMonad.harnessSetAllocationTotals(
            -1,
            VALIDATOR_STAKE,
            50 ether,
            VALIDATOR_STAKE,
            ACTIVE_WEIGHT
        );

        (uint64 monadEpoch,) = staking.getEpoch();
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
        staking.harnessUpsertWithdrawals(withdrawalSeeds);

        staking.harnessSetEpoch(firstObservationEpoch + 1, false);
        shMonad.harnessCrankValidator(validatorId);

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(validatorId), 0);
        (,,, uint128 currentTargetStake) = shMonad.getValidatorEpochs(validatorId);
        (,,, bool isActive,,,) = shMonad.getValidatorData(validatorId);

        assertEq(queueToStake, 90 ether, "failed exit should restore the gross stake allocation");
        assertEq(queueForUnstake, 80 ether, "failed exit should restore the gross withdrawal allocation");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 30 ether, "failed exit should restore gross turnover");
        assertEq(pendingUnstaking, 0, "failed native withdrawal must not create pending unstake");
        assertEq(currentTargetStake, VALIDATOR_STAKE, "failed exit should restore the pooled target");
        assertFalse(isActive, "confirmed native inactivity should still begin protocol deactivation");
    }

    function test_nativeRecoveryAfterOneInactiveObservationStillReceivesPooledAllocation() public {
        (uint64 validatorId, uint64 firstObservationEpoch) =
            _prepareValidatorAfterFirstInactiveObservation("recoveredMembership");
        _prepareAllocationCrank(validatorId);

        staking.harnessSetConsensusMembership(validatorId, true);
        staking.harnessSetEpoch(firstObservationEpoch + 1, false);
        shMonad.harnessCrankValidator(validatorId);

        (,,, bool isActive, bool inActiveSetCurrent, bool inActiveSetLast,) =
            shMonad.getValidatorData(validatorId);
        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 pendingStaking, uint120 pendingUnstaking) =
            shMonad.exposeValidatorPending(shMonad.getValidatorCoinbase(validatorId), 0);
        (uint256 nativeActiveStake,,, uint256 nativePendingStake,,,) =
            staking.getDelegator(validatorId, address(shMonad));

        assertTrue(isActive, "native recovery after one observation should retain protocol eligibility");
        assertTrue(inActiveSetCurrent, "current native observation should record recovery");
        assertFalse(inActiveSetLast, "previous native observation should retain the inactive result");
        assertEq(queueToStake, 0, "recovered validator should consume its pooled allocation");
        assertEq(queueForUnstake, 0, "recovery should not create withdrawal demand");
        assertEq(pendingStaking, POOLED_ALLOCATION, "recovered validator should receive pending stake");
        assertEq(pendingUnstaking, 0, "recovered validator should not begin exiting");
        assertEq(nativeActiveStake, VALIDATOR_STAKE, "existing active stake should remain delegated");
        assertEq(nativePendingStake, POOLED_ALLOCATION, "fresh native delegation should be scheduled");
        assertGt(
            shMonad.exposePooledDepositActivationEpoch(validatorId, 0),
            firstObservationEpoch + 1,
            "accepted allocation should record its native activation epoch"
        );
    }

    function _prepareValidatorAfterFirstInactiveObservation(
        string memory label
    )
        internal
        returns (uint64 validatorId, uint64 firstObservationEpoch)
    {
        return _prepareValidatorAfterFirstInactiveObservation(label, ACTIVE_WEIGHT);
    }

    function _prepareValidatorAfterFirstInactiveObservation(
        string memory label,
        uint120 validatorWeight
    )
        internal
        returns (uint64 validatorId, uint64 firstObservationEpoch)
    {
        _excludeExistingValidatorsFromAllocation();
        validatorId = _addAllocationValidator(label, true, validatorWeight);
        _seedNativeStake(validatorId, VALIDATOR_STAKE);

        staking.harnessSetConsensusMembership(validatorId, false);
        (uint64 currentEpoch,) = staking.getEpoch();
        firstObservationEpoch = currentEpoch + 1;
        staking.harnessSetEpoch(firstObservationEpoch, false);
        shMonad.harnessAdvanceActiveSetFlags(validatorId);

        (,,, bool isActive, bool inActiveSetCurrent, bool inActiveSetLast,) =
            shMonad.getValidatorData(validatorId);
        assertTrue(isActive, "one inactive observation should retain protocol eligibility");
        assertFalse(inActiveSetCurrent, "first inactive observation should be recorded");
        assertTrue(inActiveSetLast, "first inactive observation should retain the prior active result");
    }

    function _prepareAllocationCrank(uint64 validatorId) internal {
        _prepareAllocationCrank(validatorId, POOLED_ALLOCATION, 0, 0);
    }

    function _prepareAllocationCrank(
        uint64 validatorId,
        uint120 queueToStake,
        uint120 queueForUnstake,
        uint120 turnoverQueueForUnstake
    )
        internal
    {
        _setAllocationRound(queueToStake, queueForUnstake, turnoverQueueForUnstake);
        shMonad.harnessSetGlobalCashFlows(0, 0);
        shMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        shMonad.harnessSetWorkingCapital(VALIDATOR_STAKE, 0);
        shMonad.harnessSetWorkingCapitalLast(VALIDATOR_STAKE, 0);
        shMonad.harnessSetGlobalPending(0, 0);
        shMonad.harnessSetGlobalPendingLast(0, 0);
        shMonad.harnessSetAtomicCapital(0, 0);
        shMonad.harnessSetGlobalLiabilities(0, 0);
        shMonad.harnessSetIsolatedTotalAssets(0);
        shMonad.harnessSetIsolatedLiquidAssets(0);
        shMonad.harnessSetValidatorEpochWasCranked(validatorId, -1, false);
        vm.deal(address(shMonad), queueToStake);
    }

    function _excludeExistingValidatorsFromAllocation() internal {
        (uint64[] memory validatorIds,) = shMonad.listActiveValidators();
        for (uint256 i = 0; i < validatorIds.length; ++i) {
            shMonad.harnessSetValidatorFlags(validatorIds[i], false, false, false);
        }
    }

    function _addAllocationValidator(
        string memory label,
        bool isActive,
        uint120 validatorWeight
    )
        internal
        returns (uint64 validatorId)
    {
        address validator = makeAddr(label);
        validatorId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);

        shMonad.harnessSetValidatorFlags(validatorId, isActive, isActive, isActive);
        shMonad.harnessSetValidatorEpochTarget(validatorId, -1, VALIDATOR_STAKE);
        shMonad.harnessSetValidatorEpochTarget(validatorId, 0, VALIDATOR_STAKE);
        shMonad.harnessSetValidatorAllocationRevenue(validatorId, -2, validatorWeight, 0);
        shMonad.harnessSetValidatorAllocationRevenue(validatorId, -1, validatorWeight, 0);
        shMonad.harnessSetValidatorRewardsAt(validatorId, -2, 0, validatorWeight);
        shMonad.harnessSetValidatorRewardsAt(validatorId, -1, 0, validatorWeight);
    }

    function _setAllocationRound(
        uint120 queueToStake,
        uint120 queueForUnstake,
        uint120 turnoverQueueForUnstake
    )
        internal
    {
        shMonad.harnessSetAllocationSplitStartEpoch(0);
        shMonad.harnessSetGlobalAllocationRevenue(-2, ACTIVE_WEIGHT, 0);
        shMonad.harnessSetGlobalAllocationRevenue(-1, ACTIVE_WEIGHT, 0);
        shMonad.harnessSetGlobalRevenueAt(-2, 0, ACTIVE_WEIGHT);
        shMonad.harnessSetGlobalRevenueAt(-1, 0, ACTIVE_WEIGHT);
        shMonad.harnessSetAllocationTotals(
            -1,
            VALIDATOR_STAKE,
            VALIDATOR_STAKE,
            VALIDATOR_STAKE,
            ACTIVE_WEIGHT
        );
        shMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));
        shMonad.harnessSetStakingYieldDeadbandSnapshot(-1, 0);
        shMonad.harnessSetGlobalCashFlowsAt(-1, queueToStake, queueForUnstake);
        shMonad.harnessSetTurnoverQueueForUnstake(-1, turnoverQueueForUnstake);
        shMonad.harnessSetWorkingCapitalLast(200 ether, 0);
        shMonad.harnessSetGlobalPendingLast(0, 0);
    }

    function _seedNativeStake(uint64 validatorId, uint128 stake) internal {
        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: validatorId,
            authAddress: shMonad.getValidatorCoinbase(validatorId),
            consensusStake: stake,
            consensusCommission: 0,
            snapshotStake: stake,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        (uint64 currentEpoch,) = staking.getEpoch();
        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: validatorId,
            delegator: address(shMonad),
            stake: stake,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: 0,
            nextDeltaStake: 0,
            deltaEpoch: currentEpoch,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);
        shMonad.harnessSetGlobalStakedAmount(stake);
    }
}
