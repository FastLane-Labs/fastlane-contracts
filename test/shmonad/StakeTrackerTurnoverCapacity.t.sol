// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { DUST_THRESHOLD, MIN_VALIDATOR_DEPOSIT, POOLED_WITHDRAW_ID_MIN } from "../../src/shmonad/Constants.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { Epoch } from "../../src/shmonad/Types.sol";

contract StakeTrackerTurnoverCapacityTest is ShMonadBaseTest {
    TestShMonad internal testShMonad;

    function setUp() public override {
        super.setUp();
        if (!useLocalMode) vm.skip(true);
        testShMonad = TestShMonad(payable(address(shMonad)));
    }

    function test_StakeTracker_ordinaryTurnoverDecreaseDoesNotBorrowIsolatedStake() public {
        uint120 pendingPooledStake = 2 ether;
        uint128 requestedWithdrawal = 0.5 ether;
        uint120 isolatedActiveStake = uint120(uint256(requestedWithdrawal) + 1);
        uint128 rawNextTarget = uint128(uint256(pendingPooledStake) - requestedWithdrawal);

        (address validator, uint64 valId) =
            _seedPooledPosition("pendingPooledTurnover", 0, pendingPooledStake, isolatedActiveStake);
        assertGe(rawNextTarget, MIN_VALIDATOR_DEPOSIT, "fixture should stay on the ordinary decrease path");

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId, 0, rawNextTarget, requestedWithdrawal, true, 0, requestedWithdrawal
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 pendingUnstaking) = shMonad.getValidatorPendingEscrow(valId);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (uint256 nativeActiveStake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(valId, address(shMonad), POOLED_WITHDRAW_ID_MIN);
        (uint120 isolatedActiveAfter,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);

        assertEq(nextTargetAfterApply, pendingPooledStake, "unavailable pooled target should stay assigned");
        assertEq(netAmountAfterApply, 0, "zero pooled capacity should not initiate a native withdrawal");
        assertEq(queueForUnstake, requestedWithdrawal, "unavailable withdrawal should remain queued");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            requestedWithdrawal,
            "unavailable turnover should retain its routing label"
        );
        assertFalse(currentEpoch.hasWithdrawal, "zero pooled capacity should not consume a withdrawal slot");
        assertEq(pendingUnstaking, 0, "zero pooled capacity should not create pending unstake accounting");
        assertEq(nativeWithdrawal, 0, "Monad should not receive an undelegation against isolated principal");
        assertEq(nativeActiveStake, isolatedActiveStake, "native isolated principal should remain delegated");
        assertEq(isolatedActiveAfter, isolatedActiveStake, "isolated accounting should remain unchanged");

        bool halted = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertFalse(halted, "balanced validator accounting should not halt the crank");
        assertFalse(frozen, "capacity limiting should not freeze the protocol");
        assertFalse(closed, "capacity limiting should not close the protocol");
    }

    function test_StakeTracker_capacityLimitedDecreaseRequeuesOnlyUnavailableTurnover() public {
        uint120 activePooledStake = 0.5 ether;
        uint120 pendingPooledStake = 2.5 ether;
        uint120 isolatedActiveStake = 2 ether;
        uint128 requestedWithdrawal = 1.5 ether;
        uint128 requestedTurnover = 1.2 ether;
        uint128 targetBeforeWithdrawal = uint128(uint256(activePooledStake) + pendingPooledStake);
        uint128 rawNextTarget = targetBeforeWithdrawal - requestedWithdrawal;

        (address validator, uint64 valId) = _seedPooledPosition(
            "capacityLimitedTurnover", activePooledStake, pendingPooledStake, isolatedActiveStake
        );
        assertGe(rawNextTarget, MIN_VALIDATOR_DEPOSIT, "fixture should stay on the ordinary decrease path");

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activePooledStake,
                rawNextTarget,
                requestedWithdrawal,
                true,
                0,
                requestedTurnover
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(valId, address(shMonad), currentEpoch.withdrawalId);
        (uint120 isolatedActiveAfter,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);

        assertEq(
            nextTargetAfterApply,
            targetBeforeWithdrawal - activePooledStake,
            "target should decrease only by active pooled capacity"
        );
        assertEq(netAmountAfterApply, activePooledStake, "native withdrawal should be capped to pooled capacity");
        assertEq(queueForUnstake, 1 ether, "unavailable withdrawal tail should remain queued");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            1 ether,
            "fulfilled non-turnover and turnover prefixes should not be requeued"
        );
        assertEq(nativeWithdrawal, activePooledStake, "Monad should receive only active pooled capacity");
        assertEq(isolatedActiveAfter, isolatedActiveStake, "isolated accounting should remain unchanged");
    }

    function test_StakeTracker_subDustCapacityRecombinesSkippedWithdrawal() public {
        uint120 activePooledStake = uint120(DUST_THRESHOLD - 1);
        uint120 pendingPooledStake = 2 ether;
        uint120 isolatedActiveStake = 2 ether;
        uint128 requestedWithdrawal = 1 ether;
        uint128 requestedTurnover = 0.75 ether;
        uint128 targetBeforeWithdrawal = uint128(uint256(activePooledStake) + pendingPooledStake);
        uint128 rawNextTarget = targetBeforeWithdrawal - requestedWithdrawal;

        (address validator, uint64 valId) = _seedPooledPosition(
            "subDustTurnoverCapacity", activePooledStake, pendingPooledStake, isolatedActiveStake
        );
        assertGe(rawNextTarget, MIN_VALIDATOR_DEPOSIT, "fixture should stay on the ordinary decrease path");

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activePooledStake,
                rawNextTarget,
                requestedWithdrawal,
                true,
                0,
                requestedTurnover
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 pendingUnstaking) = shMonad.getValidatorPendingEscrow(valId);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (uint256 nativeActiveStake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(valId, address(shMonad), POOLED_WITHDRAW_ID_MIN);

        assertEq(nextTargetAfterApply, targetBeforeWithdrawal, "skipped prefix should restore the complete target");
        assertEq(netAmountAfterApply, 0, "sub-dust pooled capacity should not initiate a withdrawal");
        assertEq(queueForUnstake, requestedWithdrawal, "tail and skipped prefix should restore the complete queue");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            requestedTurnover,
            "tail and skipped prefix should restore the turnover label"
        );
        assertFalse(currentEpoch.hasWithdrawal, "sub-dust pooled capacity should not consume a withdrawal slot");
        assertEq(pendingUnstaking, 0, "skipped pooled capacity should not create pending unstake accounting");
        assertEq(nativeWithdrawal, 0, "skipped pooled capacity should not create a native withdrawal");
        assertEq(
            nativeActiveStake,
            uint256(activePooledStake) + isolatedActiveStake,
            "skipped pooled and isolated principal should remain delegated"
        );
    }

    function test_StakeTracker_failedCapacityLimitedDecreaseRecombinesWithdrawal() public {
        uint120 activePooledStake = 0.5 ether;
        uint120 pendingPooledStake = 2.5 ether;
        uint120 isolatedActiveStake = 2 ether;
        uint128 requestedWithdrawal = 1.5 ether;
        uint128 requestedTurnover = 1.2 ether;
        uint128 targetBeforeWithdrawal = uint128(uint256(activePooledStake) + pendingPooledStake);
        uint128 rawNextTarget = targetBeforeWithdrawal - requestedWithdrawal;

        (address validator, uint64 valId) = _seedPooledPosition(
            "failedCapacityLimitedTurnover", activePooledStake, pendingPooledStake, isolatedActiveStake
        );
        assertGe(rawNextTarget, MIN_VALIDATOR_DEPOSIT, "fixture should stay on the ordinary decrease path");

        (uint64 monadEpoch,) = staking.getEpoch();
        MockMonadStakingPrecompile.WithdrawalSeed[] memory withdrawalSeeds =
            new MockMonadStakingPrecompile.WithdrawalSeed[](1);
        withdrawalSeeds[0] = MockMonadStakingPrecompile.WithdrawalSeed({
            valId: valId,
            delegator: address(shMonad),
            withdrawalId: POOLED_WITHDRAW_ID_MIN,
            amount: 0,
            accumulator: 0,
            epoch: monadEpoch
        });
        // ShMonad sees the zero amount as available, while Monad rejects reuse of the occupied native request.
        staking.harnessUpsertWithdrawals(withdrawalSeeds);

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activePooledStake,
                rawNextTarget,
                requestedWithdrawal,
                true,
                0,
                requestedTurnover
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 pendingUnstaking) = shMonad.getValidatorPendingEscrow(valId);
        (, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (uint256 nativeActiveStake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        (uint120 isolatedActiveAfter,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);

        assertEq(nextTargetAfterApply, targetBeforeWithdrawal, "failed prefix should restore the complete target");
        assertEq(netAmountAfterApply, 0, "failed capacity-limited withdrawal should be fully consumed locally");
        assertEq(queueForUnstake, requestedWithdrawal, "tail and failed prefix should restore the complete queue");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            requestedTurnover,
            "tail and failed prefix should restore the turnover label"
        );
        assertFalse(currentEpoch.hasWithdrawal, "failed withdrawal should not mark a local withdrawal edge");
        assertEq(pendingUnstaking, 0, "failed withdrawal should not create local pending unstake accounting");
        assertEq(globalPendingUnstaking, 0, "failed withdrawal should not create global pending unstake accounting");
        assertEq(
            nativeActiveStake,
            uint256(activePooledStake) + isolatedActiveStake,
            "failed pooled and isolated principal should remain delegated"
        );
        assertEq(isolatedActiveAfter, isolatedActiveStake, "failed withdrawal should preserve isolated accounting");
    }

    function _seedPooledPosition(
        string memory label,
        uint120 activePooledStake,
        uint120 pendingPooledStake,
        uint120 isolatedActiveStake
    )
        internal
        returns (address validator, uint64 valId)
    {
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint128 nativeActiveStake = uint128(uint256(activePooledStake) + isolatedActiveStake);
        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: valId,
            authAddress: validator,
            consensusStake: nativeActiveStake,
            consensusCommission: 0,
            snapshotStake: nativeActiveStake,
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
            valId: valId,
            delegator: address(shMonad),
            stake: nativeActiveStake,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: pendingPooledStake,
            nextDeltaStake: 0,
            deltaEpoch: currentEpoch + 1,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        uint128 pooledTarget = uint128(uint256(activePooledStake) + pendingPooledStake);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, pooledTarget);
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, pooledTarget);
        testShMonad.harnessSetValidatorPending(valId, -1, pendingPooledStake, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, pendingPooledStake != 0);
        testShMonad.harnessSetGlobalStakedAmount(uint128(uint256(pooledTarget) + isolatedActiveStake));
        testShMonad.harnessSetIsolatedStake(valId, isolatedActiveStake, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedActiveStake);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActiveStake);
        testShMonad.harnessSetIsolatedSnapshots(valId, activePooledStake, isolatedActiveStake);
    }
}
