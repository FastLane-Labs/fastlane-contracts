// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadEpochTest } from "../base/ShMonadTestHelpers.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { ShMonadEvents } from "../../src/shmonad/Events.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import {
    DUST_THRESHOLD,
    ISOLATED_WITHDRAW_ID_MIN,
    MIN_VALIDATOR_DEPOSIT,
    RAY
} from "../../src/shmonad/Constants.sol";
import { Epoch } from "../../src/shmonad/Types.sol";

abstract contract IsolatedTerminalDustTestBase is ShMonadEpochTest, ShMonadEvents {
    uint256 internal constant INITIAL_BALANCE = 1_000 ether;

    TestShMonad internal testShMonad;

    address internal alice;
    address internal bob;

    function setUp() public override {
        alice = makeAddr("isolated-terminal-alice");
        bob = makeAddr("isolated-terminal-bob");
        vm.deal(alice, INITIAL_BALANCE);
        vm.deal(bob, INITIAL_BALANCE);

        super.setUp();
        if (!useLocalMode) vm.skip(true);

        testShMonad = TestShMonad(payable(address(shMonad)));

        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);
        shMonad.setUnstakeFeeCurve(0, 0);
        shMonad.updateStakingCommission(0);
        shMonad.updateBoostCommission(0);
        vm.stopPrank();

        _advanceEpochAndCrank();
    }

    function _seedIsolatedPendingSyncScenario(
        string memory tag,
        uint120 pooledExpectedPending,
        uint120 isolatedAmount,
        uint120 nativeActive,
        uint120 nativePending
    )
        internal
        returns (uint64 validatorId)
    {
        (address validator, uint64 newValidatorId) = _addAndActivateValidator(tag);
        validatorId = newValidatorId;

        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: isolatedAmount }(validatorId, isolatedAmount, bob);
        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        testShMonad.harnessMarkPendingDeposit(validator, pooledExpectedPending, true);
        testShMonad.setInternalEpoch(testShMonad.exposeInternalEpoch() + 1);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validatorSeeds =
            new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validatorSeeds[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: validatorId,
            authAddress: validator,
            consensusStake: nativeActive,
            consensusCommission: 0,
            snapshotStake: nativeActive,
            snapshotCommission: 0,
            executionAccumulator: 0,
            executionUnclaimedRewards: 0,
            secpPubkey: "",
            blsPubkey: ""
        });
        staking.harnessUpsertValidators(validatorSeeds);

        (uint64 currentExternalEpoch,) = staking.getEpoch();
        MockMonadStakingPrecompile.DelegatorSeed[] memory delegatorSeeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        delegatorSeeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: validatorId,
            delegator: address(shMonad),
            stake: nativeActive,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: nativePending,
            nextDeltaStake: 0,
            deltaEpoch: nativePending == 0 ? 0 : currentExternalEpoch + 1,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        testShMonad.harnessSetValidatorFlags(validatorId, true, true, true);
        testShMonad.harnessSetGlobalStakedAmount(pooledExpectedPending + isolatedAmount);
    }

    function _addAndActivateValidator(string memory tag) internal returns (address validator, uint64 validatorId) {
        validator = makeAddr(tag);
        validatorId = staking.registerValidator(validator);

        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(validatorId);

        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        _advanceUntilValidatorSnapshotReady(validatorId);
    }

    function _advanceUntilValidatorSnapshotReady(uint64 validatorId) internal {
        for (uint256 i; i < 8; ++i) {
            (uint64 validatorDataEpoch,,,,,,) = shMonad.getValidatorData(validatorId);
            if (validatorDataEpoch != 0) return;
            _advanceEpochAndCrank();
        }
        revert("validator snapshot should be ready");
    }

    function _seedTerminalIsolatedRedemption(
        string memory tag,
        uint120 requestAmount,
        uint120 idleAssets,
        uint120 queuedUnstake
    )
        internal
        returns (uint64 validatorId)
    {
        (, validatorId) = _addAndActivateValidator(tag);
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        uint64 completionEpoch = shMonad.getInternalEpoch();
        testShMonad.harnessSetIsolatedUnstakeRequest(bob, validatorId, requestAmount, completionEpoch);
        testShMonad.harnessSetTerminalIsolatedRedemptionState(
            validatorId, idleAssets, queuedUnstake, requestAmount
        );
        vm.deal(address(shMonad), address(shMonad).balance + idleAssets);
    }
}

contract IsolatedTerminalDustRegressionTest is IsolatedTerminalDustTestBase {
    uint120 internal constant POOLED_STAKE = 10 ether;
    uint120 internal constant SWEPT_DUST = uint120(DUST_THRESHOLD - 1);
    uint120 internal constant ISOLATED_PRINCIPAL = POOLED_STAKE + SWEPT_DUST;
    uint120 internal constant OLDER_ISOLATED_WITHDRAWAL = 1 ether;
    uint128 internal constant PREVIOUS_TARGET = uint128(uint256(POOLED_STAKE) * 2);

    function test_ShMonad_activeSubMinimumForcedExitSettlesTerminalIsolatedDust() public {
        uint64 validatorId = _seedActiveSubMinimumForcedExitScenario();
        _stageSubMinimumAllocation(validatorId);
        _assertForcedExitAccounting(validatorId);
        _assertNativeForcedExit(validatorId);
        _prepareTerminalState(validatorId);
        _completeTerminalRedemption(validatorId);
    }

    function _seedActiveSubMinimumForcedExitScenario() internal returns (uint64 validatorId) {
        validatorId = _seedIsolatedPendingSyncScenario(
            "isolated-terminal-dust",
            POOLED_STAKE,
            ISOLATED_PRINCIPAL,
            uint120(uint256(PREVIOUS_TARGET) + SWEPT_DUST),
            POOLED_STAKE
        );
        (uint64 monadEpoch,) = staking.getEpoch();
        MockMonadStakingPrecompile.WithdrawalSeed[] memory withdrawalSeeds =
            new MockMonadStakingPrecompile.WithdrawalSeed[](1);
        withdrawalSeeds[0] = MockMonadStakingPrecompile.WithdrawalSeed({
            valId: validatorId,
            delegator: address(shMonad),
            withdrawalId: ISOLATED_WITHDRAW_ID_MIN,
            amount: OLDER_ISOLATED_WITHDRAWAL,
            accumulator: 0,
            epoch: monadEpoch
        });
        staking.harnessUpsertWithdrawals(withdrawalSeeds);

        testShMonad.harnessSetPendingIsolatedWithdrawal(
            validatorId, ISOLATED_WITHDRAW_ID_MIN, OLDER_ISOLATED_WITHDRAWAL
        );
        testShMonad.harnessSetValidatorEpochTarget(validatorId, -1, PREVIOUS_TARGET);
        testShMonad.harnessSetValidatorEpochWasCranked(validatorId, -1, false);
        testShMonad.harnessSetGlobalEpochMarker(-1, monadEpoch);
        testShMonad.harnessSetIsolatedTotalAssets(ISOLATED_PRINCIPAL + OLDER_ISOLATED_WITHDRAWAL);
        testShMonad.harnessSetGlobalStakedAmount(
            PREVIOUS_TARGET + ISOLATED_PRINCIPAL + OLDER_ISOLATED_WITHDRAWAL
        );

        bool haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);
        (uint120 activeStake, uint120 pendingStake,,, uint120 queuedUnstake,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertFalse(haltedByPrincipalDeficit, "source-swapped pending stake should reconcile without halting");
        assertEq(activeStake, SWEPT_DUST, "only the amount beyond aggregate native pending should become active");
        assertEq(pendingStake, POOLED_STAKE, "source-ambiguous principal should remain isolated pending");
        assertEq(queuedUnstake, ISOLATED_PRINCIPAL, "the full fixed redemption should remain queued");
    }

    function _stageSubMinimumAllocation(uint64 validatorId) internal {
        uint128 subMinimumTarget = uint128(MIN_VALIDATOR_DEPOSIT - 1);
        uint120 turnoverWithdrawal = uint120(PREVIOUS_TARGET - subMinimumTarget);
        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetWorkingCapitalLast(
            PREVIOUS_TARGET + ISOLATED_PRINCIPAL + OLDER_ISOLATED_WITHDRAWAL, 0
        );
        testShMonad.harnessSetGlobalPendingLast(POOLED_STAKE, 0);
        testShMonad.harnessSetIsolatedTotalsLast(ISOLATED_PRINCIPAL + OLDER_ISOLATED_WITHDRAWAL, 0);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, turnoverWithdrawal);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, turnoverWithdrawal);
        testShMonad.harnessSetAllocationTotals(
            -1, PREVIOUS_TARGET, PREVIOUS_TARGET, PREVIOUS_TARGET, uint128(1 ether)
        );
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 0, 1 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 0, 1 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -2, 0, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(validatorId, -1, 0, 0);
        testShMonad.harnessSetAllocationMultiplierSnapshot(-1, uint128(RAY));

        (
            uint128 computedTarget,
            uint128 computedWithdrawal,
            bool computedIsWithdrawal,,,
            uint256 computedTurnoverWithdrawal
        ) = testShMonad.harnessComputeStakeDelta(validatorId, POOLED_STAKE);
        assertEq(computedTarget, subMinimumTarget, "allocation should produce a sub-minimum target");
        assertEq(computedWithdrawal, turnoverWithdrawal, "allocation should request the staged turnover exit");
        assertTrue(computedIsWithdrawal, "the staged allocation should withdraw");
        assertEq(
            computedTurnoverWithdrawal,
            turnoverWithdrawal,
            "the staged withdrawal should retain its turnover classification"
        );

        testShMonad.harnessCrankValidator(validatorId);
    }

    function _assertForcedExitAccounting(uint64 validatorId) internal view {
        (
            uint120 activeStakeAfter,
            uint120 pendingStakeAfter,
            uint120 pendingUnstakeAfter,,
            uint120 queuedUnstakeAfter,,,,,,,
            uint8 isolatedWithdrawalIdAfter,
            bool isolatedWithdrawalPendingAfter
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(activeStakeAfter, 0, "the native full withdrawal should sweep the isolated active dust");
        assertEq(pendingStakeAfter, POOLED_STAKE, "the source-swapped principal should remain isolated pending");
        assertEq(
            pendingUnstakeAfter, OLDER_ISOLATED_WITHDRAWAL, "the older isolated withdrawal should remain pending"
        );
        assertEq(
            queuedUnstakeAfter,
            ISOLATED_PRINCIPAL,
            "the fixed redemption should not be reduced by the native sweep"
        );
        assertEq(
            isolatedWithdrawalIdAfter,
            ISOLATED_WITHDRAW_ID_MIN,
            "the older isolated withdrawal should retain its lane"
        );
        assertTrue(isolatedWithdrawalPendingAfter, "the older isolated withdrawal should keep the lane occupied");
        assertEq(
            isolatedTotalAssets,
            uint256(POOLED_STAKE) + OLDER_ISOLATED_WITHDRAWAL,
            "the native sweep should debit only the isolated dust"
        );
    }

    function _assertNativeForcedExit(uint64 validatorId) internal {
        (,,, bool validatorIsActive,,,) = shMonad.getValidatorData(validatorId);
        Epoch memory currentEpoch =
            testShMonad.exposeValidatorEpochCurrent(shMonad.getValidatorCoinbase(validatorId));
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(validatorId, address(shMonad), currentEpoch.withdrawalId);

        assertTrue(validatorIsActive, "the sub-minimum allocation exit should not deactivate the validator");
        assertEq(currentEpoch.targetStakeAmount, POOLED_STAKE, "source-ambiguous pending stake should remain targeted");
        assertEq(
            nativeWithdrawal,
            uint256(POOLED_STAKE) + SWEPT_DUST,
            "the production crank should sweep isolated dust with the full pooled exit"
        );
    }

    function _prepareTerminalState(uint64 validatorId) internal {
        (uint120 productivePending, uint120[3] memory cohortAmounts,) =
            testShMonad.exposeIsolatedPendingStakeState(validatorId);
        uint256 pendingMetadata = productivePending;
        for (uint256 i; i < cohortAmounts.length; ++i) pendingMetadata += cohortAmounts[i];
        assertEq(
            pendingMetadata, POOLED_STAKE, "metadata should still track the source-ambiguous pending principal"
        );

        // Model the source-swapped principal completing its isolated withdrawal after the native delay.
        testShMonad.harnessSetTerminalIsolatedRedemptionState(
            validatorId, POOLED_STAKE, SWEPT_DUST, ISOLATED_PRINCIPAL
        );
        (productivePending, cohortAmounts,) = testShMonad.exposeIsolatedPendingStakeState(validatorId);
        assertEq(productivePending, 0, "terminal state should clear productive pending metadata");
        for (uint256 i; i < cohortAmounts.length; ++i) {
            assertEq(cohortAmounts[i], 0, "terminal state should clear pending cohort metadata");
        }
        vm.deal(address(shMonad), address(shMonad).balance + POOLED_STAKE);
    }

    function _completeTerminalRedemption(uint64 validatorId) internal {
        (uint128 requestedAmount, uint64 completionEpoch) =
            shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        testShMonad.setInternalEpoch(completionEpoch);

        assertTrue(
            testShMonad.exposeHasPendingIsolatedCrankWork(validatorId),
            "the undelegable dust residue should initially keep isolated crank work pending"
        );
        uint256 bobBalanceBefore = bob.balance;
        vm.expectEmit(true, true, false, true, address(shMonad));
        emit IsolatedRedemptionDustWrittenOff(
            validatorId, bob, ISOLATED_PRINCIPAL, POOLED_STAKE, SWEPT_DUST
        );
        vm.prank(alice);
        uint256 paidAmount = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(
            requestedAmount,
            ISOLATED_PRINCIPAL,
            "the isolated request should retain its original fixed principal"
        );
        assertEq(paidAmount, POOLED_STAKE, "completion should pay every remaining isolated asset");
        assertEq(
            bob.balance - bobBalanceBefore, POOLED_STAKE, "the permissionless completion should pay the owner"
        );
        assertEq(shMonad.getIsolatedUnstakeRequestCount(validatorId), 0, "the terminal request should be deleted");

        (,,,, uint120 queuedUnstake,, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(queuedUnstake, 0, "the undelegable dust residue should be cleared");
        assertEq(redemptionsPayable, 0, "the completed fixed redemption should be cleared");
        assertEq(isolatedTotalAssets, 0, "all remaining isolated assets should leave accounting");
        assertFalse(
            testShMonad.exposeHasPendingIsolatedCrankWork(validatorId),
            "terminal dust should no longer pin validator crank completion"
        );
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "terminal dust should no longer block validator reuse"
        );
    }
}

contract IsolatedTerminalDustGuardTest is IsolatedTerminalDustTestBase {
    function test_ShMonad_laterIsolatedCreditReducesTerminalDustWriteoff() public {
        uint120 requestAmount = 10 ether;
        uint120 queuedDust = uint120(DUST_THRESHOLD - 1);
        uint120 laterCredit = queuedDust / 2;
        uint120 initialIdleAssets = requestAmount - queuedDust;
        uint64 validatorId = _seedTerminalIsolatedRedemption(
            "isolated-partial-dust-credit", requestAmount, initialIdleAssets, queuedDust
        );

        testShMonad.harnessCreditIsolatedRewards(validatorId, laterCredit);
        vm.deal(address(shMonad), address(shMonad).balance + laterCredit);

        uint120 expectedWriteoff = queuedDust - laterCredit;
        uint120 expectedPayment = requestAmount - expectedWriteoff;
        uint256 bobBalanceBefore = bob.balance;
        vm.expectEmit(true, true, false, true, address(shMonad));
        emit IsolatedRedemptionDustWrittenOff(
            validatorId, bob, requestAmount, expectedPayment, expectedWriteoff
        );
        vm.prank(alice);
        uint256 paidAmount = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(paidAmount, expectedPayment, "later credit should reduce the terminal writeoff");
        assertEq(bob.balance - bobBalanceBefore, expectedPayment, "the owner should receive all isolated idle assets");
        (,,,, uint120 queuedUnstake,, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(queuedUnstake, 0, "the full terminal scheduling residue should clear");
        assertEq(redemptionsPayable, 0, "the final fixed redemption should clear");
        assertEq(isolatedTotalAssets, 0, "the reduced writeoff should leave no isolated assets");
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "the reduced writeoff should not leave a validator lifecycle blocker"
        );
    }

    function test_ShMonad_laterIsolatedCreditFullyFundsTerminalDust() public {
        uint120 requestAmount = 10 ether;
        uint120 queuedDust = uint120(DUST_THRESHOLD - 1);
        uint120 initialIdleAssets = requestAmount - queuedDust;
        uint64 validatorId = _seedTerminalIsolatedRedemption(
            "isolated-exact-dust-credit", requestAmount, initialIdleAssets, queuedDust
        );

        testShMonad.harnessCreditIsolatedRewards(validatorId, queuedDust);
        vm.deal(address(shMonad), address(shMonad).balance + queuedDust);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(alice);
        uint256 paidAmount = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(paidAmount, requestAmount, "the matching credit should fully fund the fixed redemption");
        assertEq(bob.balance - bobBalanceBefore, requestAmount, "the owner should receive the full fixed redemption");
        (,,,, uint120 queuedUnstake,, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(queuedUnstake, 0, "fully funded completion should still clear terminal scheduling dust");
        assertEq(redemptionsPayable, 0, "the fully funded fixed redemption should clear");
        assertEq(isolatedTotalAssets, 0, "the matching credit should leave no isolated assets");
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "fully funded completion should not leave a validator lifecycle blocker"
        );
    }

    function test_ShMonad_laterIsolatedCreditSweepsTerminalSurplus() public {
        uint120 requestAmount = 10 ether;
        uint120 queuedDust = uint120(DUST_THRESHOLD - 1);
        uint120 orphanedSurplus = 7;
        uint120 laterCredit = queuedDust + orphanedSurplus;
        uint120 initialIdleAssets = requestAmount - queuedDust;
        uint64 validatorId = _seedTerminalIsolatedRedemption(
            "isolated-surplus-dust-credit", requestAmount, initialIdleAssets, queuedDust
        );

        testShMonad.harnessCreditIsolatedRewards(validatorId, laterCredit);
        vm.deal(address(shMonad), address(shMonad).balance + laterCredit);
        (, uint120 earnedRevenueBefore) = shMonad.getGlobalRevenue(0);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(alice);
        uint256 paidAmount = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(paidAmount, requestAmount, "surplus credit should fully fund the fixed redemption");
        assertEq(bob.balance - bobBalanceBefore, requestAmount, "the owner should receive the full fixed redemption");
        (,,,, uint120 queuedUnstake, uint120 idleAssets, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        (, uint120 earnedRevenueAfter) = shMonad.getGlobalRevenue(0);
        assertEq(queuedUnstake, 0, "surplus-funded completion should clear terminal scheduling dust");
        assertEq(idleAssets, 0, "ownerless surplus should leave isolated idle accounting");
        assertEq(redemptionsPayable, 0, "the surplus-funded fixed redemption should clear");
        assertEq(isolatedTotalAssets, 0, "ownerless surplus should leave isolated total assets");
        assertEq(
            earnedRevenueAfter - earnedRevenueBefore,
            orphanedSurplus,
            "ownerless surplus should enter pooled revenue smoothing"
        );
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "surplus-funded completion should not leave a validator lifecycle blocker"
        );
    }

    function test_ShMonad_permissionlessCompletionCanSettleFinalIsolatedDustShortfall() public {
        (, uint64 validatorId) = _addAndActivateValidator("isolated-final-request-dust");
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        uint120 smallerRequest = 1 ether;
        uint120 largerRequest = 9 ether;
        uint120 writtenOffDust = uint120(DUST_THRESHOLD - 1);
        uint120 totalRedemptions = smallerRequest + largerRequest;
        uint120 availableAssets = totalRedemptions - writtenOffDust;
        uint64 completionEpoch = shMonad.getInternalEpoch();

        testShMonad.harnessSetIsolatedUnstakeRequest(alice, validatorId, smallerRequest, completionEpoch);
        testShMonad.harnessSetIsolatedUnstakeRequest(bob, validatorId, largerRequest, completionEpoch);
        testShMonad.harnessSetTerminalIsolatedRedemptionState(
            validatorId, availableAssets, writtenOffDust, totalRedemptions
        );
        vm.deal(address(shMonad), address(shMonad).balance + availableAssets);

        uint256 aliceBalanceBefore = alice.balance;
        uint256 bobBalanceBefore = bob.balance;
        vm.prank(deployer);
        uint256 firstPaid = shMonad.completeUnstakeIsolatedFor(validatorId, alice);
        vm.prank(deployer);
        uint256 finalPaid = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(firstPaid, smallerRequest, "an earlier completion should remain exact");
        assertEq(alice.balance - aliceBalanceBefore, smallerRequest, "the first owner should receive the fixed request");
        assertEq(finalPaid, largerRequest - writtenOffDust, "the final request should absorb only the terminal dust");
        assertEq(
            bob.balance - bobBalanceBefore,
            largerRequest - writtenOffDust,
            "the final owner should receive every remaining isolated asset"
        );
        assertEq(shMonad.getIsolatedUnstakeRequestCount(validatorId), 0, "both requests should be cleared");
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "permissionless ordering should not leave an isolated lifecycle blocker"
        );
    }

    function test_ShMonad_settlementLockPreservesTerminalDustWriteoff() public {
        (, uint64 validatorId) = _addAndActivateValidator("isolated-new-owner-dust-guard");
        uint120 requestAmount = 10 ether;
        uint120 shortfall = uint120(DUST_THRESHOLD - 1);
        uint120 availableAssets = requestAmount - shortfall;
        uint64 completionEpoch = shMonad.getInternalEpoch();

        testShMonad.harnessSetIsolatedUnstakeRequest(bob, validatorId, requestAmount, completionEpoch);
        testShMonad.harnessSetTerminalIsolatedRedemptionState(
            validatorId, availableAssets, shortfall, requestAmount
        );
        vm.deal(address(shMonad), address(shMonad).balance + availableAssets);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.IsolatedSettlementInProgress.selector, validatorId)
        );
        shMonad.depositIsolated{ value: MIN_VALIDATOR_DEPOSIT }(validatorId, MIN_VALIDATOR_DEPOSIT, alice);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(alice);
        uint256 paidAmount = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        (uint128 storedRequest,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        (,,,, uint120 queuedUnstake,, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(paidAmount, availableAssets, "the final owner should receive every available isolated asset");
        assertEq(bob.balance - bobBalanceBefore, availableAssets, "the terminal settlement should pay its owner");
        assertEq(storedRequest, 0, "the terminal request should clear");
        assertEq(queuedUnstake, 0, "the terminal scheduling residue should clear");
        assertEq(redemptionsPayable, 0, "the terminal liability should clear");
    }

    function test_ShMonad_isolatedRedemptionDoesNotForgiveDustThresholdShortfall() public {
        (, uint64 validatorId) = _addAndActivateValidator("isolated-threshold-shortfall");
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        uint120 requestAmount = 10 ether;
        uint120 queuedDust = uint120(DUST_THRESHOLD - 1);
        uint120 shortfall = uint120(DUST_THRESHOLD);
        uint120 availableAssets = requestAmount - shortfall;
        uint64 completionEpoch = shMonad.getInternalEpoch();

        testShMonad.harnessSetIsolatedUnstakeRequest(bob, validatorId, requestAmount, completionEpoch);
        testShMonad.harnessSetTerminalIsolatedRedemptionState(
            validatorId, availableAssets, queuedDust, requestAmount
        );
        vm.deal(address(shMonad), address(shMonad).balance + availableAssets);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.InsufficientIsolatedIdleAssets.selector, validatorId, requestAmount, availableAssets
            )
        );
        shMonad.completeUnstakeIsolated(validatorId);
    }

    function test_ShMonad_isolatedRedemptionDoesNotForgiveQueuedUnstakeAtDustThreshold() public {
        uint120 requestAmount = 10 ether;
        uint120 queuedUnstake = uint120(DUST_THRESHOLD);
        uint120 shortfall = uint120(DUST_THRESHOLD - 1);
        uint120 availableAssets = requestAmount - shortfall;
        uint64 validatorId = _seedTerminalIsolatedRedemption(
            "isolated-queued-dust-threshold", requestAmount, availableAssets, queuedUnstake
        );

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.InsufficientIsolatedIdleAssets.selector, validatorId, requestAmount, availableAssets
            )
        );
        shMonad.completeUnstakeIsolated(validatorId);

        (uint128 storedRequest,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        (,,,, uint120 storedQueuedUnstake,, uint120 redemptionsPayable,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(storedRequest, requestAmount, "the fixed request should remain intact at the dust threshold");
        assertEq(storedQueuedUnstake, queuedUnstake, "the threshold-sized queue should remain blocked");
        assertEq(redemptionsPayable, requestAmount, "the fixed redemption liability should remain intact");
    }
}
