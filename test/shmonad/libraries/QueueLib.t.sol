// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Test } from "forge-std/Test.sol";

import { QueueLib } from "../../../src/shmonad/libraries/QueueLib.sol";
import { BPS_SCALE } from "../../../src/shmonad/Constants.sol";

contract QueueLibTest is Test {
    function test_QueueLib_reducePreferNonTurnover_consumesNonTurnoverFirst() public pure {
        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferNonTurnover(100 ether, 30 ether, 50 ether);

        assertEq(reducedQueue, 50 ether, "aggregate queue should be reduced");
        assertEq(reducedTurnover, 30 ether, "turnover should be preserved");
        assertEq(turnoverConsumed, 0, "turnover should not be consumed");
    }

    function test_QueueLib_reducePreferNonTurnover_consumesTurnoverAfterNonTurnover() public pure {
        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferNonTurnover(100 ether, 30 ether, 90 ether);

        assertEq(reducedQueue, 10 ether, "aggregate queue should be reduced");
        assertEq(reducedTurnover, 10 ether, "remaining queue should be turnover");
        assertEq(turnoverConsumed, 20 ether, "turnover should cover the tail");
    }

    function test_QueueLib_reducePreferTurnover_consumesTurnoverFirst() public pure {
        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferTurnover(100 ether, 30 ether, 20 ether);

        assertEq(reducedQueue, 80 ether, "aggregate queue should be reduced");
        assertEq(reducedTurnover, 10 ether, "turnover should be consumed first");
        assertEq(turnoverConsumed, 20 ether, "turnover consumed should equal amount");
    }

    function test_QueueLib_reducePreferTurnover_spillsIntoNonTurnover() public pure {
        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferTurnover(100 ether, 30 ether, 50 ether);

        assertEq(reducedQueue, 50 ether, "aggregate queue should be reduced");
        assertEq(reducedTurnover, 0, "turnover should be fully consumed");
        assertEq(turnoverConsumed, 30 ether, "turnover consumed should cap at turnover queue");
    }

    function testFuzz_QueueLib_reducePreferNonTurnover_invariants(
        uint120 queueForUnstake,
        uint120 turnoverQueue,
        uint120 amount
    )
        public
        pure
    {
        turnoverQueue = uint120(bound(turnoverQueue, 0, queueForUnstake));
        amount = uint120(bound(amount, 0, queueForUnstake));

        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferNonTurnover(queueForUnstake, turnoverQueue, amount);

        assertEq(reducedQueue, queueForUnstake - amount, "aggregate queue reduction mismatch");
        assertLe(reducedTurnover, reducedQueue, "turnover must remain subset of queue");
        assertEq(reducedTurnover + turnoverConsumed, turnoverQueue, "turnover accounting mismatch");
        assertLe(turnoverConsumed, amount, "cannot consume more turnover than amount");
    }

    function testFuzz_QueueLib_reducePreferTurnover_invariants(
        uint120 queueForUnstake,
        uint120 turnoverQueue,
        uint120 amount
    )
        public
        pure
    {
        turnoverQueue = uint120(bound(turnoverQueue, 0, queueForUnstake));
        amount = uint120(bound(amount, 0, queueForUnstake));

        (uint120 reducedQueue, uint120 reducedTurnover, uint120 turnoverConsumed) =
            QueueLib.reducePreferTurnover(queueForUnstake, turnoverQueue, amount);

        assertEq(reducedQueue, queueForUnstake - amount, "aggregate queue reduction mismatch");
        assertLe(reducedTurnover, reducedQueue, "turnover must remain subset of queue");
        assertEq(turnoverConsumed, amount < turnoverQueue ? amount : turnoverQueue, "turnover-first mismatch");
        assertEq(reducedTurnover + turnoverConsumed, turnoverQueue, "turnover accounting mismatch");
    }

    function test_QueueLib_getTurnoverAmountToRequeue_tracksUnsatisfiedTurnoverTail() public pure {
        assertEq(
            QueueLib.getTurnoverAmountToRequeue(100 ether, 40 ether, 50 ether),
            40 ether,
            "non-turnover satisfaction should leave turnover unsatisfied"
        );
        assertEq(
            QueueLib.getTurnoverAmountToRequeue(100 ether, 40 ether, 80 ether),
            20 ether,
            "partial turnover satisfaction should leave the remainder"
        );
        assertEq(
            QueueLib.getTurnoverAmountToRequeue(100 ether, 40 ether, 100 ether),
            0,
            "full fulfillment should not requeue turnover"
        );
    }

    function test_QueueLib_getTurnoverAmountToRequeue_capsInvalidTurnoverSlice() public pure {
        assertEq(
            QueueLib.getTurnoverAmountToRequeue(100 ether, 150 ether, 25 ether),
            75 ether,
            "turnover slice should cap to requested withdrawal"
        );
    }

    function test_QueueLib_getTurnoverAmountToRequeue_accountsForFulfilledTurnoverPastPrefix() public pure {
        assertEq(
            QueueLib.getTurnoverAmountToRequeue(100 ether, 70 ether, 80 ether),
            20 ether,
            "turnover satisfaction should subtract the non-turnover prefix"
        );
    }

    function test_QueueLib_planExcessQueueOffset_offsetsLargestCapacityShortfallAndReservesFirst() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 30 ether,
            globalUnstakableAmount: 70 ether,
            queuedToStakeAmount: 80 ether,
            globalStakableAmount: 40 ether,
            targetReservedAmount: 55 ether,
            currentReservedAmount: 35 ether,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 55 ether
        });

        assertEq(plan.targetOffsetAmount, 40 ether, "stake-side shortfall should drive offset");
        assertEq(plan.reserveIncrease, 20 ether, "reserves should receive the deficit first");
        assertEq(plan.reducedQueueToStake, 40 ether, "stake queue should be reduced by offset");
        assertEq(plan.reducedQueueForUnstake, 60 ether, "unstake queue should be reduced by offset");
        assertEq(plan.reducedTurnoverQueueForUnstake, 30 ether, "netting should preserve turnover first");
        assertTrue(plan.hasReserveDeficit, "reserve deficit should be reported");
    }

    function test_QueueLib_planExcessQueueOffset_preservesTurnoverWhenNettingNonTurnover() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 20 ether,
            globalUnstakableAmount: 50 ether,
            queuedToStakeAmount: 80 ether,
            globalStakableAmount: 70 ether,
            targetReservedAmount: 0,
            currentReservedAmount: 0,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 0
        });

        assertEq(plan.targetOffsetAmount, 50 ether, "unstake-side capacity shortfall should drive offset");
        assertEq(plan.reducedQueueToStake, 30 ether, "stake queue should reduce by unstake shortfall");
        assertEq(plan.reducedQueueForUnstake, 50 ether, "unstake queue should reduce by unstake shortfall");
        assertEq(plan.reducedTurnoverQueueForUnstake, 20 ether, "non-turnover should absorb netting before turnover");
    }

    function test_QueueLib_planExcessQueueOffset_consumesTurnoverOnlyAfterNonTurnover() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 60 ether,
            globalUnstakableAmount: 30 ether,
            queuedToStakeAmount: 80 ether,
            globalStakableAmount: 80 ether,
            targetReservedAmount: 0,
            currentReservedAmount: 0,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 0
        });

        assertEq(plan.targetOffsetAmount, 70 ether, "offset should match unstake capacity shortfall");
        assertEq(plan.reducedQueueToStake, 10 ether, "stake queue should reduce by the offset");
        assertEq(plan.reducedQueueForUnstake, 30 ether, "unstake queue should reduce by the offset");
        assertEq(plan.reducedTurnoverQueueForUnstake, 30 ether, "turnover should cover only the offset tail");
    }

    function test_QueueLib_planExcessQueueOffset_capsReserveIncreaseByLiquidStakeCapacity() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 0,
            globalUnstakableAmount: 0,
            queuedToStakeAmount: 100 ether,
            globalStakableAmount: 20 ether,
            targetReservedAmount: 100 ether,
            currentReservedAmount: 0,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether
        });

        assertEq(plan.targetOffsetAmount, 20 ether, "under-reserved offset should be reserve-backed");
        assertEq(plan.reserveIncrease, 20 ether, "reserve fill should cap at liquid stake capacity");
        assertEq(plan.reducedQueueToStake, 80 ether, "unbacked stake queue should stay live");
        assertEq(plan.reducedQueueForUnstake, 80 ether, "unbacked unstake queue should stay live");
        assertTrue(plan.hasReserveDeficit, "reserve deficit should be reported");
    }

    function test_QueueLib_planExcessQueueOffset_netsPoolDemandAboveUncoveredRedemptionFloor() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 1000 ether + 1,
            turnoverQueueForUnstake: 0,
            globalUnstakableAmount: 1000 ether + 1,
            queuedToStakeAmount: 1000 ether,
            globalStakableAmount: 0,
            targetReservedAmount: 1,
            currentReservedAmount: 0,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 1
        });

        assertEq(plan.reserveIncrease, 0, "no liquid MON should be available for reserves");
        assertEq(plan.targetOffsetAmount, 1000 ether, "opposing pool demand should net in full");
        assertEq(plan.reducedQueueToStake, 0, "unfunded stake demand should be fully netted");
        assertEq(plan.reducedQueueForUnstake, 1, "only uncovered redemption demand should remain");
        assertEq(plan.reducedTurnoverQueueForUnstake, 0, "no turnover should be introduced");
        assertTrue(plan.hasReserveDeficit, "the redemption reserve should remain short");
    }

    function test_QueueLib_planExcessQueueOffset_preservesUncoveredRedemptionFloor() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 0,
            globalUnstakableAmount: 60 ether,
            queuedToStakeAmount: 50 ether,
            globalStakableAmount: 10 ether,
            targetReservedAmount: 100 ether,
            currentReservedAmount: 20 ether,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether
        });

        assertEq(plan.reserveIncrease, 10 ether, "only liquid MON can move into reserves");
        assertEq(plan.targetOffsetAmount, 30 ether, "pool demand above uncovered redemptions should be netted");
        assertEq(plan.reducedQueueToStake, 20 ether, "only the safe capacity offset should consume stake demand");
        assertEq(plan.reducedQueueForUnstake, 70 ether, "uncovered redemption demand should remain queued");
        assertEq(plan.reducedTurnoverQueueForUnstake, 0, "no turnover exists to consume");
    }

    function test_QueueLib_planExcessQueueOffset_consumesTurnoverWithoutBreachingRedemptionFloor() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 100 ether,
            turnoverQueueForUnstake: 30 ether,
            globalUnstakableAmount: 60 ether,
            queuedToStakeAmount: 50 ether,
            globalStakableAmount: 10 ether,
            targetReservedAmount: 100 ether,
            currentReservedAmount: 20 ether,
            pendingUnstaking: 0,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether
        });

        assertEq(plan.reserveIncrease, 10 ether, "reserve fill should still use liquid MON");
        assertEq(plan.targetOffsetAmount, 30 ether, "turnover should absorb capacity netting above the floor");
        assertEq(plan.reducedQueueToStake, 20 ether, "protected redemption demand should limit the offset");
        assertEq(plan.reducedQueueForUnstake, 70 ether, "uncovered redemption demand should remain queued");
        assertEq(plan.reducedTurnoverQueueForUnstake, 0, "available turnover should be consumed");
    }

    function test_QueueLib_planExcessQueueOffset_rewardReserveFillDoesNotCancelRedemptionQueue() public pure {
        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset({
            queuedForUnstakeAmount: 70 ether,
            turnoverQueueForUnstake: 0,
            globalUnstakableAmount: 60 ether,
            queuedToStakeAmount: 50 ether,
            globalStakableAmount: 10 ether,
            targetReservedAmount: 100 ether,
            currentReservedAmount: 20 ether,
            pendingUnstaking: 0,
            rewardsPayable: 30 ether,
            redemptionsPayable: 70 ether
        });

        assertEq(plan.reserveIncrease, 10 ether, "reserve fill should cover senior rewards first");
        assertEq(plan.targetOffsetAmount, 0, "reward-only backing should not cancel redemption demand");
        assertEq(plan.reducedQueueToStake, 50 ether, "stake queue should be unchanged without applied offset");
        assertEq(plan.reducedQueueForUnstake, 70 ether, "redemption queue should remain live");
    }

    function testFuzz_QueueLib_planExcessQueueOffset_invariants(
        uint120 queuedForUnstake,
        uint120 turnoverQueue,
        uint120 globalUnstakable,
        uint120 queuedToStake,
        uint120 globalStakable,
        uint120 targetReserved,
        uint120 currentReserved
    )
        public
        pure
    {
        turnoverQueue = uint120(bound(turnoverQueue, 0, queuedForUnstake));

        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset(
            queuedForUnstake,
            turnoverQueue,
            globalUnstakable,
            queuedToStake,
            globalStakable,
            targetReserved,
            currentReserved,
            0,
            0,
            targetReserved
        );

        uint256 desiredOffset =
            queuedForUnstake > globalUnstakable ? uint256(queuedForUnstake) - uint256(globalUnstakable) : 0;
        if (queuedToStake > globalStakable) {
            uint256 stakableMinOffset = uint256(queuedToStake) - uint256(globalStakable);
            if (stakableMinOffset > desiredOffset) desiredOffset = stakableMinOffset;
        }
        uint256 maxOffset = queuedForUnstake > queuedToStake ? queuedToStake : queuedForUnstake;
        if (desiredOffset > maxOffset) desiredOffset = maxOffset;

        assertLe(plan.targetOffsetAmount, queuedForUnstake, "offset cannot exceed unstake queue");
        assertLe(plan.targetOffsetAmount, queuedToStake, "offset cannot exceed stake queue");
        assertEq(plan.reducedQueueToStake, queuedToStake - plan.targetOffsetAmount, "stake queue mismatch");
        assertEq(plan.reducedQueueForUnstake, queuedForUnstake - plan.targetOffsetAmount, "unstake queue mismatch");
        assertLe(plan.reducedTurnoverQueueForUnstake, plan.reducedQueueForUnstake, "turnover must remain subset");
        assertLe(plan.targetOffsetAmount, desiredOffset, "actual offset cannot exceed desired capacity offset");
        assertLe(plan.reserveIncrease, desiredOffset, "reserves cannot exceed desired capacity offset");
        assertEq(plan.hasReserveDeficit, targetReserved > currentReserved, "reserve deficit flag mismatch");
    }

    function testFuzz_QueueLib_planExcessQueueOffset_preservesRedemptionFloorAndNettingOrder(
        uint120 queuedForUnstake,
        uint120 turnoverQueue,
        uint120 globalUnstakable,
        uint120 queuedToStake,
        uint120 globalStakable,
        uint120 currentReserved,
        uint120 pendingUnstaking,
        uint120 rewardsPayable,
        uint120 redemptionsPayable
    )
        public
        pure
    {
        turnoverQueue = uint120(bound(turnoverQueue, 0, queuedForUnstake));
        uint256 targetReserved = uint256(rewardsPayable) + uint256(redemptionsPayable);

        QueueLib.ExcessQueueOffsetPlan memory plan = QueueLib.planExcessQueueOffset(
            queuedForUnstake,
            turnoverQueue,
            globalUnstakable,
            queuedToStake,
            globalStakable,
            targetReserved,
            currentReserved,
            pendingUnstaking,
            rewardsPayable,
            redemptionsPayable
        );

        uint256 unstakeCapacityShortfall =
            queuedForUnstake > globalUnstakable ? uint256(queuedForUnstake) - uint256(globalUnstakable) : 0;
        uint256 stakeCapacityShortfall =
            queuedToStake > globalStakable ? uint256(queuedToStake) - uint256(globalStakable) : 0;
        uint256 desiredOffset =
            unstakeCapacityShortfall > stakeCapacityShortfall ? unstakeCapacityShortfall : stakeCapacityShortfall;
        uint256 maxOffset = queuedForUnstake > queuedToStake ? queuedToStake : queuedForUnstake;
        if (desiredOffset > maxOffset) desiredOffset = maxOffset;

        uint256 backedRedemptionsAfter = _expectedBackedRedemptions(
            uint256(currentReserved) + uint256(plan.reserveIncrease),
            pendingUnstaking,
            rewardsPayable,
            redemptionsPayable
        );
        uint256 uncoveredRedemptions = uint256(redemptionsPayable) - backedRedemptionsAfter;
        uint256 nonTurnoverBefore = uint256(queuedForUnstake) - uint256(turnoverQueue);
        uint256 protectedNonTurnover =
            nonTurnoverBefore < uncoveredRedemptions ? nonTurnoverBefore : uncoveredRedemptions;
        uint256 nettableNonTurnover = nonTurnoverBefore - protectedNonTurnover;
        uint256 nettableTotal = nettableNonTurnover + uint256(turnoverQueue);
        uint256 maximumPermittedOffset = desiredOffset < nettableTotal ? desiredOffset : nettableTotal;

        assertEq(
            plan.targetOffsetAmount,
            maximumPermittedOffset,
            "planner should net the maximum amount the redemption floor allows"
        );

        uint256 expectedNonTurnoverConsumed =
            uint256(plan.targetOffsetAmount) < nettableNonTurnover ? plan.targetOffsetAmount : nettableNonTurnover;
        uint256 nonTurnoverAfter =
            uint256(plan.reducedQueueForUnstake) - uint256(plan.reducedTurnoverQueueForUnstake);

        assertEq(
            nonTurnoverAfter,
            nonTurnoverBefore - expectedNonTurnoverConsumed,
            "non-turnover above the redemption floor should be consumed first"
        );
        assertGe(nonTurnoverAfter, protectedNonTurnover, "uncovered redemption demand must remain queued");

        uint256 expectedTurnoverConsumed = uint256(plan.targetOffsetAmount) - expectedNonTurnoverConsumed;
        assertEq(
            plan.reducedTurnoverQueueForUnstake,
            uint256(turnoverQueue) - expectedTurnoverConsumed,
            "turnover should be consumed only after safe non-turnover demand"
        );
    }

    function _expectedBackedRedemptions(
        uint256 reservedAmount,
        uint256 pendingUnstaking,
        uint256 rewardsPayable,
        uint256 redemptionsPayable
    )
        private
        pure
        returns (uint256)
    {
        uint256 reservedForRedemptions = reservedAmount > rewardsPayable ? reservedAmount - rewardsPayable : 0;
        uint256 backedAmount = reservedForRedemptions + pendingUnstaking;
        return backedAmount < redemptionsPayable ? backedAmount : redemptionsPayable;
    }

    function test_QueueLib_clampTurnoverToOverallocation_stripsAllTurnoverWhenDenominatorIsZero() public pure {
        (uint120 queue, uint120 turnover, uint120 stripped) =
            QueueLib.clampTurnoverToOverallocation(100 ether, 30 ether, 0);

        assertEq(queue, 70 ether, "turnover should be removed from aggregate queue");
        assertEq(turnover, 0, "turnover should be cleared");
        assertEq(stripped, 30 ether, "stripped amount should match original turnover");
    }

    function test_QueueLib_clampTurnoverToOverallocation_stripsExcessTurnover() public pure {
        (uint120 queue, uint120 turnover, uint120 stripped) =
            QueueLib.clampTurnoverToOverallocation(100 ether, 80 ether, 50 ether);

        assertEq(queue, 70 ether, "aggregate queue should strip excess turnover");
        assertEq(turnover, 50 ether, "turnover should cap at overallocation");
        assertEq(stripped, 30 ether, "stripped amount should match excess turnover");
    }

    function test_QueueLib_clampTurnoverToOverallocation_preservesQueueWhenWithinOverallocation() public pure {
        (uint120 queue, uint120 turnover, uint120 stripped) =
            QueueLib.clampTurnoverToOverallocation(100 ether, 30 ether, 50 ether);

        assertEq(queue, 100 ether, "aggregate queue should be unchanged");
        assertEq(turnover, 30 ether, "turnover should be unchanged");
        assertEq(stripped, 0, "nothing should be stripped");
    }

    function test_QueueLib_clampTurnoverToOverallocation_stripsExactDifference() public pure {
        (uint120 queue, uint120 turnover, uint120 stripped) =
            QueueLib.clampTurnoverToOverallocation(150 ether, 120 ether, 50 ether);

        assertEq(queue, 80 ether, "aggregate queue should remove only excess turnover");
        assertEq(turnover, 50 ether, "turnover should equal measured overallocation");
        assertEq(stripped, 70 ether, "stripped turnover should be subtraction, not modulo");
    }

    function test_QueueLib_calculateTurnoverTopUp_capsByRemainingCapacity() public pure {
        uint120 topUp = QueueLib.calculateTurnoverTopUp({
            activeValidatorCount: 3,
            globalUnstakableAmount: 100 ether,
            totalOverallocatedStake: 50 ether,
            incentiveAlignmentPercentage: uint256(BPS_SCALE) * 8,
            queueForUnstake: 90 ether,
            turnoverQueueForUnstake: 0
        });

        assertEq(topUp, 10 ether, "remaining unstakable capacity should cap the top-up");
    }

    function test_QueueLib_calculateTurnoverTopUp_usesExactAlignmentMath() public pure {
        uint120 topUp = QueueLib.calculateTurnoverTopUp({
            activeValidatorCount: 3,
            globalUnstakableAmount: 1000 ether,
            totalOverallocatedStake: 2000 ether,
            incentiveAlignmentPercentage: uint256(BPS_SCALE) * 2,
            queueForUnstake: 30 ether,
            turnoverQueueForUnstake: 10 ether
        });

        assertEq(topUp, 470 ether, "top-up should subtract existing non-turnover and turnover from alignment target");
    }

    function test_QueueLib_calculateTurnoverTopUp_capsRequiredTurnoverByOverallocation() public pure {
        uint120 topUp = QueueLib.calculateTurnoverTopUp({
            activeValidatorCount: 3,
            globalUnstakableAmount: 1000 ether,
            totalOverallocatedStake: 40 ether,
            incentiveAlignmentPercentage: uint256(BPS_SCALE) * 2,
            queueForUnstake: 30 ether,
            turnoverQueueForUnstake: 10 ether
        });

        assertEq(topUp, 30 ether, "required turnover should cap at measured overallocation");
    }

    function test_QueueLib_calculateTurnoverTopUp_returnsZeroWhenTurnoverAlreadyExceedsRequirement() public pure {
        uint120 topUp = QueueLib.calculateTurnoverTopUp({
            activeValidatorCount: 3,
            globalUnstakableAmount: 100 ether,
            totalOverallocatedStake: 50 ether,
            incentiveAlignmentPercentage: uint256(BPS_SCALE) * 4,
            queueForUnstake: 60 ether,
            turnoverQueueForUnstake: 60 ether
        });

        assertEq(topUp, 0, "existing turnover above required amount should not revert or add more");
    }

    function test_QueueLib_calculateTurnoverTopUp_returnsZeroWhenNoActiveRebalance() public pure {
        assertEq(QueueLib.calculateTurnoverTopUp(1, 100 ether, 50 ether, BPS_SCALE, 0, 0), 0);
        assertEq(QueueLib.calculateTurnoverTopUp(2, 0, 50 ether, BPS_SCALE, 0, 0), 0);
        assertEq(QueueLib.calculateTurnoverTopUp(2, 100 ether, 0, BPS_SCALE, 0, 0), 0);
        assertEq(QueueLib.calculateTurnoverTopUp(2, 100 ether, 50 ether, 0, 0, 0), 0);
    }
}
