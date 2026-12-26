// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadEpochTest } from "../base/ShMonadTestHelpers.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import {
    DUST_THRESHOLD,
    ISOLATED_WITHDRAW_ID_MIN,
    MIN_VALIDATOR_DEPOSIT,
    MONAD_EPOCH_LENGTH,
    SHMONAD_VALIDATOR_DEACTIVATION_PERIOD
} from "../../src/shmonad/Constants.sol";

contract IsolatedSettlementTest is ShMonadEpochTest {
    uint256 internal constant INITIAL_BALANCE = 1_000 ether;

    TestShMonad internal testShMonad;
    address internal alice;
    address internal bob;

    function setUp() public override {
        alice = makeAddr("settlement-alice");
        bob = makeAddr("settlement-bob");
        vm.deal(alice, INITIAL_BALANCE);
        vm.deal(bob, INITIAL_BALANCE);

        super.setUp();
        if (!useLocalMode) return;

        testShMonad = TestShMonad(payable(address(shMonad)));

        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);
        shMonad.setUnstakeFeeCurve(0, 0);
        shMonad.updateStakingCommission(0);
        shMonad.updateBoostCommission(0);
        vm.stopPrank();

        _advanceEpochAndCrank();
    }

    function test_ShMonad_finalizeCompletedIsolatedWithdrawal_sweepsOwnerlessSettlement() public {
        if (!useLocalMode) return;

        uint120 principal = 12 ether;
        uint120 surplus = 2 ether;
        uint16 stakingCommissionBps = 1_000;
        uint120 expectedCommission = surplus * stakingCommissionBps / 10_000;
        uint120 expectedSweep = principal + surplus - expectedCommission;
        (, uint64 validatorId) = _addAndActivateValidator("isolated-ownerless-settlement");

        // Model the state after replacement liquidity has already paid and deleted the final redemption request.
        testShMonad.harnessSetPendingIsolatedWithdrawal(validatorId, ISOLATED_WITHDRAW_ID_MIN, principal);
        testShMonad.harnessSetIsolatedTotalAssets(principal);
        testShMonad.harnessSetGlobalStakedAmount(principal);

        vm.prank(deployer);
        shMonad.updateStakingCommission(stakingCommissionBps);

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        uint256 ownerCommissionBefore = shMonad.unclaimedOwnerCommission();
        (, uint120 earnedRevenueBefore) = testShMonad.exposeGlobalRevenueCurrent();

        vm.deal(address(shMonad), address(shMonad).balance + principal + surplus);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(principal + surplus));

        (uint128 isolatedTotal, uint128 isolatedLiquid, uint128 isolatedIdle,,) =
            testShMonad.exposeIsolatedTotals();
        (, uint120 earnedRevenueAfter) = testShMonad.exposeGlobalRevenueCurrent();

        assertEq(isolatedTotal, 0, "ownerless settlement should leave isolated accounting");
        assertEq(isolatedLiquid, 0, "ownerless liquid accounting should clear");
        assertEq(isolatedIdle, 0, "ownerless idle accounting should clear");
        assertEq(shMonad.totalAssets() - pooledAssetsBefore, expectedSweep, "net settlement should rejoin pooled equity");
        assertEq(earnedRevenueAfter - earnedRevenueBefore, expectedSweep, "net settlement should enter smoothing");
        assertEq(
            shMonad.unclaimedOwnerCommission() - ownerCommissionBefore,
            expectedCommission,
            "withdrawal surplus should still pay staking commission"
        );
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "ownerless settlement should leave the validator reusable"
        );
    }

    function test_ShMonad_depositIsolated_waitsForPreviousOwnerSetSettlement() public {
        if (!useLocalMode) return;

        uint120 principal = 12 ether;
        uint120 residualQueue = uint120(DUST_THRESHOLD - 1);
        (, uint64 validatorId) = _addAndActivateValidator("isolated-settlement-lock");

        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: principal }(validatorId, principal, bob);
        _advanceUntilIsolatedActive(validatorId, principal);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);
        uint120 pendingUnstake = _advanceUntilIsolatedWithdrawalPending(validatorId);
        assertEq(pendingUnstake, principal, "the original principal should remain in native withdrawal");

        // A live withdrawal prevents terminal-dust completion from clearing this scheduling marker.
        testShMonad.harnessSetIsolatedExitState(validatorId, residualQueue, principal);

        // Delay the validator crank while global epochs mature the fixed redemption.
        while (shMonad.getInternalEpoch() < completionEpoch) {
            vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
            staking.harnessSyscallOnEpochChange(false);
            testShMonad.harnessCrankGlobalOnly();
        }

        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, principal);
        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-replacement-liquidity");
        vm.deal(briber, principal);
        vm.prank(briber);
        shMonad.boostYield{ value: principal }(briber);
        staking.harnessSetProposerValId(0);

        (,,,,, uint120 idleAssets,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(idleAssets, principal, "replacement liquidity should fully fund the fixed redemption");

        uint120 crossCohortDeposit = 24 ether;
        assertEq(
            shMonad.previewDepositIsolated(validatorId, crossCohortDeposit),
            1,
            "the quote should expose the former one-raw-share dilution"
        );
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedSettlementInProgress.selector, validatorId));
        shMonad.depositIsolated{ value: crossCohortDeposit }(validatorId, crossCohortDeposit, alice);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(alice);
        assertEq(
            shMonad.completeUnstakeIsolatedFor(validatorId, bob),
            principal,
            "replacement liquidity should pay the fixed redemption"
        );
        assertEq(bob.balance - bobBalanceBefore, principal, "replacement settlement should pay the request owner");
        assertEq(shMonad.totalSupplyIsolated(validatorId), 0, "the previous owner set should remain fully exited");
        assertEq(shMonad.getIsolatedUnstakeRequestCount(validatorId), 0, "the final request should be deleted");

        uint120 queuedBeforeSettlement;
        bool withdrawalPending;
        (,, pendingUnstake,, queuedBeforeSettlement,,,,,,,, withdrawalPending) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(pendingUnstake, principal, "the original principal should still be recoverable");
        assertEq(queuedBeforeSettlement, residualQueue, "the live withdrawal should preserve the residual marker");
        assertTrue(withdrawalPending, "the original native withdrawal should remain pending");

        uint120 nextDeposit = 5 ether;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedSettlementInProgress.selector, validatorId));
        shMonad.depositIsolated{ value: nextDeposit }(validatorId, nextDeposit, alice);

        uint256 pooledAssetsBeforeSettlement = shMonad.totalAssets();
        _advanceUntilIsolatedFullyIdle(validatorId);

        (uint128 isolatedTotal, uint128 isolatedLiquid, uint128 isolatedIdle,,) =
            testShMonad.exposeIsolatedTotals();
        uint120 queuedAfterSettlement;
        (,,,, queuedAfterSettlement,,,,,,,, withdrawalPending) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(isolatedTotal, 0, "returned principal should leave isolated accounting");
        assertEq(isolatedLiquid, 0, "returned principal should leave isolated liquid accounting");
        assertEq(isolatedIdle, 0, "returned principal should leave isolated idle accounting");
        assertEq(queuedAfterSettlement, 0, "the unbacked scheduling marker should clear");
        assertFalse(withdrawalPending, "the native withdrawal marker should clear");
        assertEq(
            shMonad.totalAssets() - pooledAssetsBeforeSettlement,
            principal,
            "returned principal should rejoin pooled equity"
        );
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "settlement should clear every validator-local reuse blocker"
        );

        vm.prank(alice);
        assertEq(
            shMonad.depositIsolated{ value: nextDeposit }(validatorId, nextDeposit, alice),
            nextDeposit,
            "the next owner set should enter the clean position at par"
        );
    }

    function test_ShMonad_restakeIsolatedRewards_sweepsClaimantFreeIdleAssets() public {
        if (!useLocalMode) return;

        uint120 rewardAmount = 3 ether;
        (, uint64 validatorId) = _addAndActivateValidator("isolated-claimant-free-restake");

        testShMonad.harnessSetIsolatedTotalShares(validatorId, 1);
        vm.deal(address(shMonad), address(shMonad).balance + rewardAmount);
        testShMonad.harnessCreditIsolatedRewards(validatorId, rewardAmount);
        testShMonad.harnessSetIsolatedTotalShares(validatorId, 0);

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        (, uint120 earnedRevenueBefore) = testShMonad.exposeGlobalRevenueCurrent();

        testShMonad.harnessRestakeIsolatedRewards(validatorId, 0, false);

        (uint128 isolatedTotal, uint128 isolatedLiquid, uint128 isolatedIdle,,) =
            testShMonad.exposeIsolatedTotals();
        (,,, uint120 queuedRestake,, uint120 idleAssets,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (, uint120 earnedRevenueAfter) = testShMonad.exposeGlobalRevenueCurrent();

        assertEq(queuedRestake, 0, "claimant-free rewards should leave the restake queue");
        assertEq(idleAssets, 0, "claimant-free idle assets should be swept");
        assertEq(isolatedTotal, 0, "claimant-free rewards should leave isolated accounting");
        assertEq(isolatedLiquid, 0, "claimant-free liquid accounting should clear");
        assertEq(isolatedIdle, 0, "claimant-free global idle accounting should clear");
        assertEq(shMonad.totalAssets() - pooledAssetsBefore, rewardAmount, "rewards should rejoin pooled equity");
        assertEq(
            earnedRevenueAfter - earnedRevenueBefore, rewardAmount, "rewards should enter pooled revenue smoothing"
        );
        assertFalse(
            testShMonad.exposeHasResidualIsolatedState(validatorId),
            "claimant-free rewards should not block validator reuse"
        );
    }

    function test_ShMonad_depositIsolated_rejectsZeroShareQuoteForLiveSupply() public {
        if (!useLocalMode) return;

        uint120 rewardAmount = uint120(MIN_VALIDATOR_DEPOSIT * 2);
        (, uint64 validatorId) = _addAndActivateValidator("isolated-live-zero-share-quote");

        // One raw share against this equity keeps the settlement guard open while flooring the deposit quote to zero.
        testShMonad.harnessSetIsolatedTotalShares(validatorId, 1);
        vm.deal(address(shMonad), address(shMonad).balance + rewardAmount);
        testShMonad.harnessCreditIsolatedRewards(validatorId, rewardAmount);

        assertEq(
            shMonad.previewDepositIsolated(validatorId, MIN_VALIDATOR_DEPOSIT),
            0,
            "the high equity-to-share ratio should floor the quote"
        );

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.IsolatedDepositWouldMintZeroShares.selector, validatorId, MIN_VALIDATOR_DEPOSIT
            )
        );
        shMonad.depositIsolated{ value: MIN_VALIDATOR_DEPOSIT }(
            validatorId, MIN_VALIDATOR_DEPOSIT, alice
        );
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

        for (uint256 i; i < 8; ++i) {
            (uint64 validatorDataEpoch,,,,,,) = shMonad.getValidatorData(validatorId);
            if (validatorDataEpoch != 0) return (validator, validatorId);
            _advanceEpochAndCrank();
        }
        revert("validator snapshot should be ready");
    }

    function _advanceUntilIsolatedActive(uint64 validatorId, uint256 expectedActiveStake) internal {
        for (uint256 i; i < 8; ++i) {
            (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
            if (activeStake >= expectedActiveStake && pendingStake == 0) return;
            _advanceEpochAndCrank();
        }
        revert("isolated stake did not activate");
    }

    function _advanceUntilIsolatedWithdrawalPending(uint64 validatorId)
        internal
        returns (uint120 pendingUnstake)
    {
        for (uint256 i; i < 8; ++i) {
            bool isolatedWithdrawalPending;
            (,, pendingUnstake,,,,,,,,,, isolatedWithdrawalPending) =
                shMonad.getIsolatedValidatorState(validatorId);
            if (isolatedWithdrawalPending) return pendingUnstake;
            _advanceEpochAndCrank();
        }
        revert("isolated withdrawal did not become pending");
    }

    function _advanceUntilIsolatedFullyIdle(uint64 validatorId) internal {
        for (uint256 i; i < SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 8; ++i) {
            (
                uint120 activeStake,
                uint120 pendingStake,
                uint120 pendingUnstake,
                uint120 queuedRestake,
                uint120 queuedUnstake,
                ,
                ,
                ,
                ,
                ,
                ,
                ,
                bool isolatedWithdrawalPending
            ) = shMonad.getIsolatedValidatorState(validatorId);

            if (
                activeStake == 0 && pendingStake == 0 && pendingUnstake == 0 && queuedRestake == 0 && queuedUnstake == 0
                    && !isolatedWithdrawalPending
            ) {
                return;
            }
            _advanceEpochAndCrank();
        }
        revert("isolated validator did not become fully idle");
    }
}
