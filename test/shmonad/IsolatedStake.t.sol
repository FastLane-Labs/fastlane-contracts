// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadEpochTest } from "../base/ShMonadTestHelpers.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { ICoinbase } from "../../src/shmonad/interfaces/ICoinbase.sol";
import { IShMonad } from "../../src/shmonad/interfaces/IShMonad.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import {
    MIN_VALIDATOR_DEPOSIT,
    DUST_THRESHOLD,
    WITHDRAWAL_DELAY,
    SCALE,
    POOLED_WITHDRAW_ID_MIN,
    POOLED_WITHDRAW_ID_MAX,
    ISOLATED_WITHDRAW_ID_MIN,
    ISOLATED_WITHDRAW_ID_MAX,
    OWNER_COMMISSION_ACCOUNT,
    SHMONAD_VALIDATOR_DEACTIVATION_PERIOD
} from "../../src/shmonad/Constants.sol";

contract IsolatedStakeReentrancyAttacker {
    enum AttackMode {
        None,
        Complete,
        Claim
    }

    address public immutable SHMONAD;

    bytes public lastRevertData;
    bool public reentryBlocked;

    AttackMode internal s_attackMode;
    uint64 internal s_validatorId;
    uint256 internal s_claimShares;

    constructor(address shMonad) {
        SHMONAD = shMonad;
    }

    function depositIsolated(uint64 validatorId) external payable {
        IShMonad(SHMONAD).depositIsolated{ value: msg.value }(validatorId, msg.value, address(this));
    }

    function requestUnstakeIsolated(uint64 validatorId, uint256 shares) external returns (uint64 completionEpoch) {
        completionEpoch = IShMonad(SHMONAD).requestUnstakeIsolated(validatorId, shares);
    }

    function attackComplete(uint64 validatorId) external {
        s_attackMode = AttackMode.Complete;
        s_validatorId = validatorId;
        IShMonad(SHMONAD).completeUnstakeIsolated(validatorId);
        s_attackMode = AttackMode.None;
    }

    function attackClaim(uint64 validatorId, uint256 shares) external {
        s_attackMode = AttackMode.Claim;
        s_validatorId = validatorId;
        s_claimShares = shares;
        IShMonad(SHMONAD).claimDeactivatedIsolated(validatorId, shares, address(this));
        s_attackMode = AttackMode.None;
    }

    receive() external payable {
        if (s_attackMode == AttackMode.None) return;

        bytes memory callData = s_attackMode == AttackMode.Complete
            ? abi.encodeWithSignature("completeUnstakeIsolated(uint64)", s_validatorId)
            : abi.encodeWithSignature(
                "claimDeactivatedIsolated(uint64,uint256,address)", s_validatorId, s_claimShares, address(this)
            );

        (bool ok, bytes memory revertData) = SHMONAD.call(callData);
        if (!ok) {
            reentryBlocked = true;
            lastRevertData = revertData;
        }
    }
}

contract IsolatedStakeNonPayableOwner {
    address public immutable SHMONAD;

    constructor(address shMonad) {
        SHMONAD = shMonad;
    }

    function depositIsolated(uint64 validatorId) external payable returns (uint256 shares) {
        shares = IShMonad(SHMONAD).depositIsolated{ value: msg.value }(validatorId, msg.value, address(this));
    }

    function requestUnstakeIsolated(uint64 validatorId, uint256 shares) external returns (uint64 completionEpoch) {
        completionEpoch = IShMonad(SHMONAD).requestUnstakeIsolated(validatorId, shares);
    }
}

contract IsolatedStakeGasObservingOwner {
    address public immutable SHMONAD;

    uint256 public receiveGas;

    constructor(address shMonad) {
        SHMONAD = shMonad;
    }

    function depositIsolated(uint64 validatorId) external payable returns (uint256 shares) {
        shares = IShMonad(SHMONAD).depositIsolated{ value: msg.value }(validatorId, msg.value, address(this));
    }

    function requestUnstakeIsolated(uint64 validatorId, uint256 shares) external returns (uint64 completionEpoch) {
        completionEpoch = IShMonad(SHMONAD).requestUnstakeIsolated(validatorId, shares);
    }

    receive() external payable {
        receiveGas = gasleft();
    }
}

contract IsolatedStakeTest is ShMonadEpochTest {
    uint256 internal constant INITIAL_BALANCE = 1_000 ether;
    uint256 internal constant SOLADY_NO_GRIEF_STIPEND = 100_000;
    // Value-bearing CALLs add the EVM stipend to the requested gas before the receiver hook starts.
    uint256 internal constant ETH_VALUE_STIPEND = 2_300;
    bytes4 internal constant REENTRANCY_SELECTOR = bytes4(keccak256("ReentrancyGuardReentrantCall()"));

    struct YieldAttributionState {
        uint256 pooledAssets;
        uint256 isolatedAssets;
        uint256 globalPooledRevenue;
        uint256 validatorPooledRevenue;
        uint256 pooledQueue;
        uint256 zeroYieldPayable;
        uint256 ownerCommission;
    }

    TestShMonad internal testShMonad;

    address internal alice;
    address internal bob;

    function setUp() public override {
        alice = makeAddr("isolated-alice");
        bob = makeAddr("isolated-bob");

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

    function test_ShMonad_depositIsolated_mintsShares_andExcludesAssetsFromPooledEquity() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-deposit");

        uint256 assets = 5 ether;
        uint256 pooledAssetsBefore = shMonad.totalAssets();
        uint256 previewShares = shMonad.previewDepositIsolated(validatorId, assets);

        vm.prank(bob);
        uint256 mintedShares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);

        assertEq(mintedShares, previewShares, "previewDepositIsolated must match minted shares");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), mintedShares, "receiver should hold isolated shares");
        assertEq(shMonad.totalAssets(), pooledAssetsBefore, "isolated deposit must not change pooled totalAssets");

        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(isolatedTotalAssets, assets, "isolated total assets should increase by deposit");
        assertEq(isolatedLiquidAssets, 0, "fresh isolated stake should not remain liquid");
        (,,,,,, uint120 redemptionsPayable,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(redemptionsPayable, 0, "fresh isolated stake should not create redemptions");

        (, uint120 pendingStake, , , , , , , , , , ,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(pendingStake, assets, "deposit should begin as pending isolated stake");

        _advanceUntilIsolatedActive(validatorId, assets);

        (uint120 activeStake, uint120 pendingStakeAfter,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, assets, "isolated stake should become active after crank");
        assertEq(pendingStakeAfter, 0, "pending isolated stake should clear after activation");
        assertEq(shMonad.previewRedeemIsolated(validatorId, mintedShares), assets, "previewRedeem should round-trip");
    }

    function test_ShMonad_depositIsolated_revertsBeforeValidatorSnapshotRoll() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addNativeActiveValidator("isolated-onboarding");
        assertFalse(
            testShMonad.exposeIsolatedSnapshotsInitialized(validatorId),
            "validator should remain unready until its first snapshot roll"
        );

        uint256 assets = 5 ether;
        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.IsolatedValidatorSnapshotNotReady.selector, validatorId)
        );
        shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);

        _advanceUntilValidatorSnapshotReady(validatorId);
        assertTrue(
            testShMonad.exposeIsolatedSnapshotsInitialized(validatorId),
            "snapshot roll should explicitly mark the validator ready"
        );

        vm.prank(bob);
        uint256 mintedShares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);

        assertGt(mintedShares, 0, "deposit should mint after snapshots are initialized");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), mintedShares, "receiver should hold isolated shares");
    }

    function test_ShMonad_requestUnstakeIsolated_addsActivationDelayForPendingStake() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-pending-exit-timing");

        uint256 assets = 5 ether;
        uint64 requestEpoch = shMonad.getInternalEpoch();
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        assertEq(
            completionEpoch,
            requestEpoch + uint64(WITHDRAWAL_DELAY) + 6,
            "pending isolated stake should include the activation delay"
        );

        (uint120 activeStake, uint120 pendingStake,,, uint120 queuedUnstake,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, 0, "fresh isolated stake should not be active");
        assertEq(pendingStake, assets, "fresh isolated stake should remain pending");
        assertEq(queuedUnstake, assets, "pending isolated exit should still be queued");
    }

    function test_ShMonad_requestUnstakeIsolated_preventsPendingExitFromUsingOlderIdleAssets() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-pending-exit-ordering");

        uint256 aliceAssets = 5 ether;
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, aliceAssets);

        uint256 bobAssets = 5 ether;
        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);

        uint64 requestEpoch = shMonad.getInternalEpoch();
        vm.prank(alice);
        uint64 aliceCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, aliceShares);
        vm.prank(bob);
        uint64 bobCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        uint64 baseCompletionEpoch = requestEpoch + uint64(WITHDRAWAL_DELAY) + 4;
        assertEq(aliceCompletionEpoch, baseCompletionEpoch, "active-backed exit should keep the base delay");
        assertEq(bobCompletionEpoch, baseCompletionEpoch + 2, "pending-backed exit should wait for activation");

        // Settle only the active-backed slice. The pending-backed request must not be able to consume its idle MON.
        testShMonad.harnessQueueAndInitiateIsolatedUnstake(validatorId);
        vm.deal(address(shMonad), address(shMonad).balance + aliceAssets);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(aliceAssets));
        testShMonad.setInternalEpoch(baseCompletionEpoch);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.IsolatedCompletionEpochNotReached.selector,
                validatorId,
                baseCompletionEpoch,
                bobCompletionEpoch
            )
        );
        shMonad.completeUnstakeIsolated(validatorId);

        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        shMonad.completeUnstakeIsolated(validatorId);
        assertEq(alice.balance - aliceBalanceBefore, aliceAssets, "older active-backed exit should receive its MON");
    }

    function test_ShMonad_isolatedPendingSync_keepsAmbiguousStakePending() public {
        if (!useLocalMode) return;

        uint120 pooledPending = 20 ether;
        uint120 isolatedAmount = 10 ether;
        uint64 validatorId = _seedIsolatedPendingSyncScenario(
            "isolated-pending-ambiguous",
            pooledPending,
            isolatedAmount,
            pooledPending,
            isolatedAmount
        );

        testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);

        (
            uint120 activeStake,
            uint120 pendingStake,
            uint120 pendingUnstake,
            ,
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
        assertEq(activeStake, 0, "ambiguous isolated stake should not be promoted");
        assertEq(pendingStake, isolatedAmount, "isolated stake should remain pending while native pending can cover it");
        assertEq(pendingUnstake, 0, "isolated withdrawal should not be pending before initiation");
        assertEq(queuedUnstake, isolatedAmount, "isolated exit should stay queued");
        assertFalse(isolatedWithdrawalPending, "isolated withdrawal should not be live");

        testShMonad.harnessQueueAndInitiateIsolatedUnstake(validatorId);

        (
            activeStake,
            pendingStake,
            pendingUnstake,
            ,
            queuedUnstake,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            isolatedWithdrawalPending
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActive,,, uint256 nativePending,,,) = staking.getDelegator(validatorId, address(shMonad));

        assertEq(activeStake, 0, "ambiguous isolated stake should still not be active");
        assertEq(pendingStake, isolatedAmount, "ambiguous isolated stake should stay pending");
        assertEq(pendingUnstake, 0, "isolated withdrawal should not initiate from ambiguous active stake");
        assertEq(queuedUnstake, isolatedAmount, "queued isolated exit should wait for provable activation");
        assertFalse(isolatedWithdrawalPending, "isolated withdrawal id should remain unused");
        assertEq(nativeActive, pooledPending, "native active stake should remain untouched");
        assertEq(nativePending, isolatedAmount, "native pending stake should remain untouched");
    }

    function test_ShMonad_isolatedPendingSync_onlyPromotesStakeNotCoveredByAggregatePending() public {
        if (!useLocalMode) return;

        uint120 pooledPending = 20 ether;
        uint120 isolatedAmount = 10 ether;
        uint120 aggregatePending = 4 ether;
        uint120 provablyActiveIsolated = isolatedAmount - aggregatePending;
        uint64 validatorId = _seedIsolatedPendingSyncScenario(
            "isolated-pending-partial",
            pooledPending,
            isolatedAmount,
            pooledPending + provablyActiveIsolated,
            aggregatePending
        );

        testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);

        (
            uint120 activeStake,
            uint120 pendingStake,
            ,
            ,
            uint120 queuedUnstake,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
        ) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, provablyActiveIsolated, "only stake not covered by aggregate pending should activate");
        assertEq(pendingStake, aggregatePending, "aggregate pending should be treated as possibly isolated");
        assertEq(queuedUnstake, isolatedAmount, "full isolated exit should remain queued before initiation");

        testShMonad.harnessQueueAndInitiateIsolatedUnstake(validatorId);

        uint120 pendingUnstake;
        bool isolatedWithdrawalPending;
        (
            activeStake,
            pendingStake,
            pendingUnstake,
            ,
            queuedUnstake,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            isolatedWithdrawalPending
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActive,,, uint256 nativePending,,,) = staking.getDelegator(validatorId, address(shMonad));

        assertEq(activeStake, 0, "provably active isolated stake should be moved into withdrawal");
        assertEq(pendingStake, aggregatePending, "remaining ambiguous isolated stake should stay pending");
        assertEq(pendingUnstake, provablyActiveIsolated, "only provably active stake should be withdrawn");
        assertEq(queuedUnstake, aggregatePending, "ambiguous stake should remain queued for later withdrawal");
        assertTrue(isolatedWithdrawalPending, "isolated withdrawal should be live for the proven active amount");
        assertEq(nativeActive, pooledPending, "native active stake should only decrease by proven isolated active stake");
        assertEq(nativePending, aggregatePending, "native pending stake should remain untouched");
    }

    function test_ShMonad_isolatedPendingSync_doesNotReclassifyStakeWhenNativeReadFails() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-pending-read-failure");
        uint120 isolatedAmount = 10 ether;

        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedAmount }(validatorId, isolatedAmount, bob);

        staking.harnessSetDelegatorReadFailure(true);
        bool haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);

        (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertTrue(haltedByPrincipalDeficit, "an unreadable native position should fail closed");
        assertEq(activeStake, 0, "a failed native read must not make isolated principal withdrawable");
        assertEq(pendingStake, isolatedAmount, "local pending classification should remain unchanged");
    }

    function test_ShMonad_matureIsolatedPrincipalWaitsForStaleNativeTrackProcessing() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-stale-native-track");
        (uint64 currentEpoch,) = staking.getEpoch();
        uint120 isolatedAmount = 10 ether;

        // Model a locally mature cohort while Monad still reports its older, not-yet-processed pending track.
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, isolatedAmount, currentEpoch - 2, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, isolatedAmount);
        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch);
        _assertIsolatedPendingMetadataInvariant(validatorId, isolatedAmount);
        _seedShMonadNativePosition(validatorId, 0, isolatedAmount, 0, currentEpoch - 1, 0);

        bool haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);
        (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint120 rewardProductiveStake,,) = testShMonad.exposeIsolatedPendingStakeState(validatorId);
        assertFalse(haltedByPrincipalDeficit, "the stale native track is a conservative pending state, not a deficit");
        assertEq(activeStake, 0, "a stale native track must keep isolated principal non-withdrawable");
        assertEq(pendingStake, isolatedAmount, "mature isolated principal should remain locally pending");
        assertEq(rewardProductiveStake, isolatedAmount, "mature principal should remain reward-productive");
        _assertIsolatedPendingMetadataInvariant(validatorId, isolatedAmount);

        // Once Monad processes the stale track, the same source-proven amount becomes locally active exactly once.
        _seedShMonadNativePosition(validatorId, isolatedAmount, 0, 0, 0, 0);
        haltedByPrincipalDeficit = testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);
        assertFalse(haltedByPrincipalDeficit, "processed native activation should reconcile cleanly");
        (activeStake, pendingStake,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        (rewardProductiveStake,,) = testShMonad.exposeIsolatedPendingStakeState(validatorId);
        assertEq(activeStake, isolatedAmount, "processed source-proven principal should become withdrawable");
        assertEq(pendingStake, 0, "processed source-proven principal should leave pending accounting");
        assertEq(rewardProductiveStake, 0, "promoted principal should be consumed from activation metadata");
        _assertIsolatedPendingMetadataInvariant(validatorId, isolatedAmount);

        testShMonad.harnessHandleStakeBalanceVerification(validatorId, -1);
        (activeStake, pendingStake,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, isolatedAmount, "repeated verification must not promote principal twice");
        assertEq(pendingStake, 0, "repeated verification must leave pending principal at zero");
        _assertIsolatedPendingMetadataInvariant(validatorId, isolatedAmount);
    }

    function test_ShMonad_isolatedPendingMetadataMergesAndConsumesCohortsOldestFirst() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = 991;
        uint64 currentEpoch = 500;
        uint120 oldestAmount = 3 ether;
        uint120 middleAmount = 6 ether;
        uint120 latestAmount = 7 ether;
        uint120 totalPrincipal = oldestAmount + middleAmount + latestAmount;

        // A cohort scheduled in the prior epoch can coexist with both native activation targets available now.
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, oldestAmount, currentEpoch - 1, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, oldestAmount);
        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch);
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, 4 ether, currentEpoch, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, oldestAmount + 4 ether);
        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch);
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, 2 ether, currentEpoch, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, oldestAmount + middleAmount);
        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch);
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, latestAmount, currentEpoch, true);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);

        (uint120 rewardProductiveStake, uint120[3] memory amounts, uint64[3] memory activationEpochs) =
            testShMonad.exposeIsolatedPendingStakeState(validatorId);
        assertEq(rewardProductiveStake, 0, "current-epoch activation is not reward-productive yet");
        assertEq(_occupiedCohortCount(amounts), 3, "current, current+1, and current+2 cohorts should coexist");
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch), oldestAmount);
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch + 1), middleAmount);
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch + 2), latestAmount);

        // Aggregate activation proves five MON active. Metadata must consume the current cohort, then only the
        // necessary portion of current+1, without touching the current+2 cohort.
        uint120 aggregateActivated = 5 ether;
        testShMonad.harnessSyncIsolatedPendingStake(validatorId, totalPrincipal - aggregateActivated);
        (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (, amounts, activationEpochs) = testShMonad.exposeIsolatedPendingStakeState(validatorId);
        assertEq(activeStake, aggregateActivated, "aggregate synchronization should conserve promoted principal");
        assertEq(pendingStake, totalPrincipal - aggregateActivated, "only proven activation should leave pending");
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch), 0, "oldest cohort should clear first");
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch + 1), 4 ether);
        assertEq(_cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch + 2), latestAmount);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);

        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch + 2);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
        testShMonad.harnessActivateProductiveIsolatedPendingStake(validatorId, currentEpoch + 2, 0, 0);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch + 3);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
        testShMonad.harnessActivateProductiveIsolatedPendingStake(validatorId, currentEpoch + 3, 0, 0);

        (activeStake, pendingStake,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, totalPrincipal, "every metadata transition should conserve isolated principal");
        assertEq(pendingStake, 0, "all source-proven cohorts should eventually leave pending accounting");
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
    }

    function test_ShMonad_boundaryIsolatedDepositsAndRewardRestakeMergeIntoDelayedCohort() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-boundary-cohort");
        (uint64 currentEpoch,) = staking.getEpoch();
        staking.harnessSetEpoch(currentEpoch, true);

        uint120 firstDeposit = 5 ether;
        uint120 secondDeposit = 6 ether;
        uint120 rewardAmount = 4 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: firstDeposit }(validatorId, firstDeposit, bob);
        vm.prank(alice);
        shMonad.depositIsolated{ value: secondDeposit }(validatorId, secondDeposit, alice);

        // Reward settlement makes isolated MON liquid first; restaking during the same boundary window must use the
        // same delayed native activation target as fresh isolated principal.
        vm.deal(address(shMonad), address(shMonad).balance + rewardAmount);
        testShMonad.harnessCreditIsolatedRewards(validatorId, rewardAmount);
        testShMonad.harnessRestakeIsolatedRewards(validatorId, currentEpoch, true);

        uint120 expectedPending = firstDeposit + secondDeposit + rewardAmount;
        (uint120 activeStake, uint120 pendingStake,, uint120 queuedRestake,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (, uint120[3] memory amounts, uint64[3] memory activationEpochs) =
            testShMonad.exposeIsolatedPendingStakeState(validatorId);
        (,,, uint256 nativeDeltaStake, uint256 nativeNextDeltaStake, uint64 deltaEpoch, uint64 nextDeltaEpoch) =
            staking.getDelegator(validatorId, address(shMonad));

        assertEq(activeStake, 0, "boundary-scheduled isolated stake should remain locally pending");
        assertEq(pendingStake, expectedPending, "deposits and reward restake should share pending accounting");
        assertEq(queuedRestake, 0, "the isolated reward should be fully delegated");
        assertEq(_occupiedCohortCount(amounts), 1, "equal activation epochs should merge into one cohort");
        assertEq(
            _cohortAmountAtEpoch(amounts, activationEpochs, currentEpoch + 2),
            expectedPending,
            "boundary work should target current+2"
        );
        assertEq(nativeDeltaStake, 0, "boundary work must not use the next-epoch native bucket");
        assertEq(deltaEpoch, 0, "empty next-epoch bucket must not retain an activation epoch");
        assertEq(nativeNextDeltaStake, expectedPending, "native delayed bucket should conserve all boundary inputs");
        assertEq(nextDeltaEpoch, currentEpoch + 2, "boundary work should use the two-epoch native bucket");
        _assertIsolatedPendingMetadataInvariant(validatorId, expectedPending);
    }

    function testFuzz_ShMonad_isolatedPendingMetadataConservesPrincipal(
        uint64 oldestSeed,
        uint64 middleSeed,
        uint64 latestSeed,
        uint64 activationSeed
    )
        public
    {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = 992;
        uint64 currentEpoch = 500;
        uint120 oldestAmount = uint120(uint256(oldestSeed) + 1);
        uint120 middleAmount = uint120(uint256(middleSeed) + 1);
        uint120 latestAmount = uint120(uint256(latestSeed) + 1);
        uint120 totalPrincipal = oldestAmount + middleAmount + latestAmount;

        testShMonad.harnessRecordIsolatedPendingStake(validatorId, oldestAmount, currentEpoch - 1, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, oldestAmount);
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, middleAmount, currentEpoch, false);
        _assertIsolatedPendingMetadataInvariant(validatorId, oldestAmount + middleAmount);
        testShMonad.harnessRecordIsolatedPendingStake(validatorId, latestAmount, currentEpoch, true);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);

        uint120 aggregateActivated = uint120(bound(uint256(activationSeed), 0, totalPrincipal));
        testShMonad.harnessSyncIsolatedPendingStake(validatorId, totalPrincipal - aggregateActivated);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);

        testShMonad.harnessRefreshProductiveIsolatedPendingStake(validatorId, currentEpoch + 3);
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
        testShMonad.harnessActivateProductiveIsolatedPendingStake(validatorId, currentEpoch + 3, 0, 0);

        (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeStake, totalPrincipal, "all source-proven principal should finish active");
        assertEq(pendingStake, 0, "no pending principal should remain after every cohort matures");
        _assertIsolatedPendingMetadataInvariant(validatorId, totalPrincipal);
    }

    function test_ShMonad_productiveIsolatedStakeReceivesYieldWhileLaterPooledDepositMasksActivation() public {
        if (!useLocalMode) vm.skip(true);

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-masked-activation");
        uint120 isolatedAmount = 10 ether;
        uint120 pooledAmount = 12 ether;

        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedAmount }(validatorId, isolatedAmount, bob);

        // Activate isolated principal, then schedule pooled stake from the boundary window before ShMonad observes the
        // activation. The pooled deposit is delayed an extra epoch and can keep native pending above the isolated sum.
        staking.harnessSyscallOnEpochChange(true);
        (uint64 boundaryEpoch, bool inDelayPeriod) = staking.getEpoch();
        assertTrue(inDelayPeriod, "pooled delegation should be scheduled in the boundary window");
        vm.deal(address(shMonad), address(shMonad).balance + pooledAmount);
        vm.prank(address(shMonad));
        assertTrue(staking.delegate{ value: pooledAmount }(validatorId), "pooled delegation should succeed");
        testShMonad.harnessMarkPendingDeposit(validator, pooledAmount, true);

        staking.harnessSetEpoch(boundaryEpoch, false);
        while (!shMonad.crank()) { }

        (uint120 activeAfterFirstCrank, uint120 pendingAfterFirstCrank,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActive,,, uint256 nativeDelta, uint256 nativeNextDelta,,) =
            staking.getDelegator(validatorId, address(shMonad));

        assertEq(nativeActive, isolatedAmount, "isolated principal should already be native-active");
        assertEq(nativeDelta + nativeNextDelta, pooledAmount, "later pooled principal should remain native-pending");
        assertEq(activeAfterFirstCrank, 0, "ambiguous native pending must not unlock isolated principal");
        assertEq(pendingAfterFirstCrank, isolatedAmount, "isolated principal should remain locally pending");

        // A validator-wide reward equal to current consensus stake advances the accumulator by exactly one MON per
        // staked MON. The isolated position therefore earns exactly its principal without rounding assumptions.
        (,,,,,, uint256 consensusStake,,,,,) = staking.getValidator(validatorId);
        uint120 rewardAmount = isolatedAmount;
        vm.deal(address(this), consensusStake);
        staking.harnessSyscallReward{ value: consensusStake }(validatorId, consensusStake);

        // The global roll moves N(+1), plus this fixture's unassignable current queue, into the post-roll N(0) bucket.
        YieldAttributionState memory attributionBefore = _yieldAttributionState(validator, 1);
        (uint120 queueAwaitingRoll,) = shMonad.getGlobalCashFlows(0);
        attributionBefore.pooledQueue += queueAwaitingRoll;
        _advanceEpochAndCrank();
        YieldAttributionState memory attributionAfter = _yieldAttributionState(validator, 0);

        (uint120 activeAfterReward, uint120 pendingAfterReward,, uint120 queuedAfterReward,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActiveAfterReward,,, uint256 finalNativeDelta, uint256 finalNativeNextDelta,,) =
            staking.getDelegator(validatorId, address(shMonad));

        uint256 isolatedCredit = attributionAfter.isolatedAssets - attributionBefore.isolatedAssets;
        uint256 pooledCredit = attributionAfter.globalPooledRevenue - attributionBefore.globalPooledRevenue;
        uint256 commissionCredit = attributionAfter.zeroYieldPayable - attributionBefore.zeroYieldPayable;
        assertEq(isolatedCredit, rewardAmount, "productive isolated stake owns the yield");
        assertEq(attributionAfter.pooledAssets, attributionBefore.pooledAssets, "isolated yield must not increase pooled equity");
        assertEq(pooledCredit, 0, "isolated yield must not enter global pooled revenue");
        assertEq(
            attributionAfter.validatorPooledRevenue,
            attributionBefore.validatorPooledRevenue,
            "isolated yield must not enter validator pooled revenue"
        );
        assertEq(attributionAfter.pooledQueue, attributionBefore.pooledQueue, "isolated yield must not enter pooled staking");
        assertEq(commissionCredit, 0, "zero-commission isolated yield must not create commission liabilities");
        assertEq(
            attributionAfter.ownerCommission,
            attributionBefore.ownerCommission,
            "zero-commission isolated yield must not credit the owner"
        );
        assertEq(isolatedCredit + pooledCredit + commissionCredit, rewardAmount, "reward credits must conserve claimed yield");
        assertEq(activeAfterReward, isolatedAmount, "source-proven isolated principal should become active");
        assertEq(
            pendingAfterReward,
            rewardAmount,
            "only the newly restaked isolated reward should remain locally pending"
        );
        assertEq(queuedAfterReward, 0, "isolated yield should be restaked in the same crank");
        assertEq(nativeActiveAfterReward, isolatedAmount, "mature isolated principal should remain native-active");
        assertEq(
            finalNativeDelta + finalNativeNextDelta,
            pooledAmount + rewardAmount,
            "native pending should contain the pooled principal and isolated reward restake"
        );

        _advanceEpochAndCrank();

        (uint120 finalActiveStake, uint120 finalPendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint256 finalNativeActive,,, uint256 finalPendingDelta, uint256 finalPendingNextDelta,,) =
            staking.getDelegator(validatorId, address(shMonad));
        assertEq(finalActiveStake, isolatedAmount + rewardAmount, "isolated principal should unlock after ambiguity clears");
        assertEq(finalPendingStake, 0, "all isolated cohorts should leave pending accounting");
        assertEq(
            finalNativeActive,
            isolatedAmount + pooledAmount + rewardAmount,
            "all principal and restaked yield should become native-active"
        );
        assertEq(finalPendingDelta + finalPendingNextDelta, 0, "native pending should clear");
    }

    function _yieldAttributionState(address validator, int256 epochPointer)
        internal
        view
        returns (YieldAttributionState memory state)
    {
        (, uint120 globalPooledRevenue) = shMonad.getGlobalRevenue(epochPointer);
        (uint120 pooledQueue,) = shMonad.getGlobalCashFlows(epochPointer);
        uint120 validatorPooledRevenue;
        if (epochPointer == 1) {
            (, validatorPooledRevenue) = testShMonad.exposeValidatorRewardsNext(validator);
        } else {
            (, validatorPooledRevenue) = testShMonad.exposeValidatorRewardsCurrent(validator);
        }
        (uint128 isolatedAssets,,,,) = testShMonad.exposeIsolatedTotals();
        (,, uint128 zeroYieldPayable) = shMonad.globalLiabilities();

        state = YieldAttributionState({
            pooledAssets: shMonad.totalAssets(),
            isolatedAssets: isolatedAssets,
            globalPooledRevenue: globalPooledRevenue,
            validatorPooledRevenue: validatorPooledRevenue,
            pooledQueue: pooledQueue,
            zeroYieldPayable: zeroYieldPayable,
            ownerCommission: shMonad.unclaimedOwnerCommission()
        });
    }

    function test_ShMonad_matureIsolatedExitIgnoresLaterPooledPending() public {
        if (!useLocalMode) vm.skip(true);

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-masked-exit");
        uint120 isolatedAmount = 10 ether;
        uint120 pooledAmount = 12 ether;

        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: isolatedAmount }(validatorId, isolatedAmount, bob);

        // Activate isolated principal, then add a boundary-period pooled cohort before ShMonad synchronizes it. The
        // newer pooled cohort remains native-pending after the isolated cohort has completed a productive period.
        staking.harnessSyscallOnEpochChange(true);
        (uint64 boundaryEpoch, bool inDelayPeriod) = staking.getEpoch();
        assertTrue(inDelayPeriod, "pooled delegation should be scheduled in the boundary window");
        vm.deal(address(shMonad), address(shMonad).balance + pooledAmount);
        vm.prank(address(shMonad));
        assertTrue(staking.delegate{ value: pooledAmount }(validatorId), "pooled delegation should succeed");
        testShMonad.harnessMarkPendingDeposit(validator, pooledAmount, true);

        staking.harnessSetEpoch(boundaryEpoch, false);
        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);
        while (!shMonad.crank()) { }

        (
            uint120 activeBeforeMaturity,
            uint120 pendingBeforeMaturity,
            uint120 pendingUnstakeBeforeMaturity,
            ,
            uint120 queuedUnstakeBeforeMaturity,
            ,
            ,
            ,
            ,
            ,
            ,
            ,
            bool withdrawalPendingBeforeMaturity
        ) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(activeBeforeMaturity, 0, "newly active isolated principal should wait one productive period");
        assertEq(pendingBeforeMaturity, isolatedAmount, "aggregate pending should remain conservative initially");
        assertEq(pendingUnstakeBeforeMaturity, 0, "isolated withdrawal should not start before source maturity");
        assertEq(queuedUnstakeBeforeMaturity, isolatedAmount, "the full fixed claim should remain queued");
        assertFalse(withdrawalPendingBeforeMaturity, "no isolated withdrawal id should be consumed yet");

        _advanceEpochAndCrank();

        (
            uint120 activeAfterMaturity,
            uint120 pendingAfterMaturity,
            uint120 pendingUnstakeAfterMaturity,
            ,
            uint120 queuedUnstakeAfterMaturity,
            ,
            ,
            ,
            ,
            ,
            ,
            uint8 withdrawalId,
            bool withdrawalPendingAfterMaturity
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint256 nativeActive,,, uint256 nativeDelta, uint256 nativeNextDelta,,) =
            staking.getDelegator(validatorId, address(shMonad));
        (uint256 nativeWithdrawalAmount,,) =
            staking.getWithdrawalRequest(validatorId, address(shMonad), withdrawalId);

        assertEq(activeAfterMaturity, 0, "mature isolated principal should move directly into withdrawal");
        assertEq(pendingAfterMaturity, 0, "newer pooled pending must not mask mature isolated principal");
        assertEq(pendingUnstakeAfterMaturity, isolatedAmount, "the full fixed claim should be undelegated");
        assertEq(queuedUnstakeAfterMaturity, 0, "no isolated exit tail should remain queued");
        assertTrue(withdrawalPendingAfterMaturity, "the isolated withdrawal should be live");
        assertEq(nativeActive, 0, "the isolated principal should leave native active stake");
        assertEq(nativeDelta + nativeNextDelta, pooledAmount, "the later pooled cohort should remain native-pending");
        assertEq(nativeWithdrawalAmount, isolatedAmount, "the native withdrawal should cover the full fixed claim");

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, isolatedAmount);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - bobBalanceBefore, isolatedAmount, "the full isolated claim should be paid");
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertFalse(frozen, "source-aware activation should not freeze the protocol");
        assertFalse(closed, "source-aware activation should not close the protocol");
    }

    function test_ShMonad_boostYield_splitsValidatorRewardBetweenPooledAndIsolated() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-reward-split");

        uint256 pooledDeposit = 40 ether;
        vm.prank(alice);
        shMonad.deposit{ value: pooledDeposit }(pooledDeposit, alice);

        uint256 isolatedDeposit = 60 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedDeposit }(validatorId, isolatedDeposit, bob);
        _advanceUntilIsolatedActive(validatorId, isolatedDeposit);
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 180 ether, uint120(isolatedDeposit));

        uint256 rewardAmount = 9 ether;
        uint120 snapshotPooledStake = 180 ether;
        uint120 snapshotIsolatedStake = uint120(isolatedDeposit);
        uint256 expectedIsolated =
            rewardAmount * snapshotIsolatedStake / (uint256(snapshotPooledStake) + uint256(snapshotIsolatedStake));
        uint256 expectedPooled = rewardAmount - expectedIsolated;

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        (uint128 isolatedTotalBefore, uint128 isolatedLiquidBefore,,,) = testShMonad.exposeIsolatedTotals();
        (, uint120 validatorNonStakingBefore) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        assertEq(
            shMonad.totalAssets() - pooledAssetsBefore,
            expectedPooled,
            "pooled totalAssets should only receive the pooled share"
        );

        (uint128 isolatedTotalAfter, uint128 isolatedLiquidAfter,,,) = testShMonad.exposeIsolatedTotals();
        (, uint120 validatorNonStakingAfter) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (, uint120 globalNonStakingAfter) = shMonad.getGlobalAllocationRevenue(0);
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedIsolated, "isolated total assets should receive split");
        assertEq(
            isolatedLiquidAfter - isolatedLiquidBefore, expectedIsolated, "isolated reward share should stay liquid until re-staked"
        );
        assertEq(
            validatorNonStakingAfter - validatorNonStakingBefore,
            expectedPooled,
            "boostYield should keep the allocation signal pooled-only while the toggle is off"
        );
        assertEq(
            globalNonStakingAfter - globalNonStakingBefore,
            expectedPooled,
            "global boost signal should stay pooled-only while the toggle is off"
        );
        (,,,,,, uint120 redemptionsPayable,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(redemptionsPayable, 0, "reward split must not create isolated redemption liabilities");

        (, , , uint120 queuedRestake, , , , , , , , ,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(queuedRestake, expectedIsolated, "isolated reward share should queue for restake");

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_boostYield_doesNotCreditPostSnapshotIsolatedDeposit() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-zero-snapshot-reward");
        (,,,,,,, uint120 pooledSnapshot, uint120 isolatedSnapshot,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(pooledSnapshot, 0, "test requires an empty pooled snapshot");
        assertEq(isolatedSnapshot, 0, "test requires an empty isolated snapshot");
        assertTrue(
            testShMonad.exposeIsolatedSnapshotsInitialized(validatorId),
            "the empty snapshot must be initialized rather than missing"
        );

        uint256 pooledDeposit = 20 ether;
        vm.prank(alice);
        shMonad.deposit{ value: pooledDeposit }(pooledDeposit, alice);

        uint256 isolatedDeposit = 5 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedDeposit }(validatorId, isolatedDeposit, bob);

        uint256 rewardAmount = 3 ether;
        uint256 pooledAssetsBefore = shMonad.totalAssets();
        (uint128 isolatedAssetsBefore,,,,) = testShMonad.exposeIsolatedTotals();

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("post-snapshot-isolated-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        (uint128 isolatedAssetsAfter,,,,) = testShMonad.exposeIsolatedTotals();
        (,,, uint120 queuedRestake,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(shMonad.totalAssets() - pooledAssetsBefore, rewardAmount, "the prior reward should remain pooled");
        assertEq(isolatedAssetsAfter, isolatedAssetsBefore, "new isolated shares must not receive the prior reward");
        assertEq(queuedRestake, 0, "no isolated reward should be queued from a zero snapshot");

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_boostYield_includesIsolatedShareInAllocationSignalWhenEnabled() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-reward-signal-on");

        uint256 pooledDeposit = 40 ether;
        vm.prank(alice);
        shMonad.deposit{ value: pooledDeposit }(pooledDeposit, alice);

        uint256 isolatedDeposit = 60 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedDeposit }(validatorId, isolatedDeposit, bob);
        _advanceUntilIsolatedActive(validatorId, isolatedDeposit);
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 180 ether, uint120(isolatedDeposit));

        vm.prank(deployer);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        uint256 rewardAmount = 9 ether;
        uint120 snapshotPooledStake = 180 ether;
        uint120 snapshotIsolatedStake = uint120(isolatedDeposit);
        uint256 expectedIsolated =
            rewardAmount * snapshotIsolatedStake / (uint256(snapshotPooledStake) + uint256(snapshotIsolatedStake));
        uint256 expectedPooled = rewardAmount - expectedIsolated;

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        (uint128 isolatedTotalBefore,, , ,) = testShMonad.exposeIsolatedTotals();
        (, uint120 validatorNonStakingBefore) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-briber-signal-on");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        assertEq(
            shMonad.totalAssets() - pooledAssetsBefore,
            expectedPooled,
            "pooled totalAssets should still only receive the pooled share when the signal toggle is enabled"
        );

        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();
        (, uint120 validatorNonStakingAfter) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (, uint120 globalNonStakingAfter) = shMonad.getGlobalAllocationRevenue(0);
        assertEq(
            isolatedTotalAfter - isolatedTotalBefore,
            expectedIsolated,
            "isolated accounting should still receive its proportional boost rewards when the signal toggle is enabled"
        );
        assertEq(
            validatorNonStakingAfter - validatorNonStakingBefore,
            rewardAmount,
            "enabled boost signal should count both pooled and isolated shares"
        );
        assertEq(
            globalNonStakingAfter - globalNonStakingBefore,
            rewardAmount,
            "global boost signal should count both pooled and isolated shares when enabled"
        );

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_requestAndCompleteUnstakeIsolated_preservesPooledAssets() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-unstake");

        uint256 assets = 12 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        uint256 expectedAmount = shMonad.previewRedeemIsolated(validatorId, shares);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        assertEq(shMonad.totalAssets(), pooledAssetsBefore, "isolated request must not change pooled totalAssets");

        (uint128 requestAmount, uint64 requestEpoch) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        assertEq(requestAmount, expectedAmount, "locked isolated request amount should match previewRedeem");
        assertEq(requestEpoch, completionEpoch, "stored completion epoch should match return value");

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, expectedAmount);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - bobBalanceBefore, expectedAmount, "completeUnstakeIsolated should pay the locked amount");
        assertEq(shMonad.totalAssets(), pooledAssetsBefore, "isolated completion must not leak into pooled totalAssets");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), 0, "completed request should burn isolated shares");

        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets, uint128 isolatedIdleAssets,,)
            = testShMonad.exposeIsolatedTotals();
        assertEq(isolatedTotalAssets, 0, "isolated assets should be fully removed after completion");
        assertEq(isolatedLiquidAssets, 0, "isolated liquid assets should be fully drained after completion");
        assertEq(isolatedIdleAssets, 0, "isolated idle assets should be fully drained after completion");
        (,,,,,, uint120 redemptionsPayable,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(redemptionsPayable, 0, "isolated redemptions should clear after completion");
    }

    function test_ShMonad_requestUnstakeIsolated_revertsWhenRemainderBelowMinimum() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-remainder-revert");

        uint256 assets = MIN_VALIDATOR_DEPOSIT;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.IsolatedRemainderBelowMinimum.selector, validatorId, bob, 1, MIN_VALIDATOR_DEPOSIT
            )
        );
        shMonad.requestUnstakeIsolated(validatorId, shares - 1);
    }

    function test_ShMonad_requestUnstakeIsolated_allowsMinimumRemainder() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-min-remainder");

        uint256 assets = 2 * MIN_VALIDATOR_DEPOSIT;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares / 2);

        uint256 remainingShares = shMonad.balanceOfIsolated(validatorId, bob);
        assertEq(
            shMonad.previewRedeemIsolated(validatorId, remainingShares),
            MIN_VALIDATOR_DEPOSIT,
            "remaining isolated position should stay at the floor"
        );
    }

    function test_ShMonad_requestUnstakeIsolated_allowsExactMinimumFullExit() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-min-full-exit");

        uint256 assets = MIN_VALIDATOR_DEPOSIT;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, assets);

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertFalse(frozen, "full isolated exit should not create a staking mismatch");
        assertFalse(closed, "full isolated exit should not close the protocol");

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - bobBalanceBefore, assets, "full exit should pay the original isolated stake");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), 0, "full exit should burn every isolated share");
    }

    function test_ShMonad_fullIsolatedExitAccountsForNativeDustRounding() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-native-dust-rounding");

        uint256 assets = MIN_VALIDATOR_DEPOSIT;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        address rewardSender = makeAddr("isolated-native-dust-rounding-reward");
        vm.deal(rewardSender, 1);
        vm.prank(rewardSender);
        shMonad.sendValidatorRewards{ value: 1 }(validatorId, SCALE);

        uint256 lockedAmount = shMonad.previewRedeemIsolated(validatorId, shares);
        assertEq(lockedAmount, assets, "virtual-share rounding should leave the tiny reward outside the exit");

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        (
            uint120 activeStakeBeforeInitiation,
            ,
            uint120 pendingUnstakeBeforeInitiation,
            uint120 queuedRestakeBeforeInitiation,
            uint120 queuedUnstakeBeforeInitiation,
            uint120 idleAssetsBeforeInitiation,
            uint120 redemptionsPayable,
            ,
            ,
            ,
            ,
            ,
            bool isolatedWithdrawalPendingBeforeInitiation
        ) = shMonad.getIsolatedValidatorState(validatorId);

        assertEq(activeStakeBeforeInitiation, assets, "native stake should still be active before the crank");
        assertEq(pendingUnstakeBeforeInitiation, 0, "withdrawal should not be pending before the crank");
        assertEq(queuedRestakeBeforeInitiation, 0, "tiny reward should be reserved for the exit");
        assertEq(queuedUnstakeBeforeInitiation, assets - 1, "idle reward should reduce the queued principal by one wei");
        assertEq(idleAssetsBeforeInitiation, 1, "tiny reward should provide idle redemption coverage");
        assertEq(redemptionsPayable, lockedAmount, "locked exit should not be repriced by residual equity");
        assertFalse(isolatedWithdrawalPendingBeforeInitiation, "withdrawal id should not be consumed before the crank");

        _advanceEpochAndCrank();

        (
            uint120 activeStakeAfterInitiation,
            ,
            uint120 pendingUnstakeAfterInitiation,
            uint120 queuedRestakeAfterInitiation,
            uint120 queuedUnstakeAfterInitiation,
            ,
            ,
            ,
            ,
            ,
            ,
            uint8 isolatedWithdrawalId,
            bool isolatedWithdrawalPending
        ) = shMonad.getIsolatedValidatorState(validatorId);

        assertTrue(isolatedWithdrawalPending, "isolated withdrawal should be pending after the crank");
        assertEq(activeStakeAfterInitiation, 0, "dust-rounded native withdrawal should clear active isolated stake");
        assertEq(pendingUnstakeAfterInitiation, assets, "ShMonad should track the full native withdrawal amount");
        assertEq(queuedRestakeAfterInitiation, 0, "no isolated restake should remain queued");
        assertEq(queuedUnstakeAfterInitiation, 0, "rounded withdrawal should clear the queued exit");

        (uint256 nativeWithdrawalAmount,,) =
            staking.getWithdrawalRequest(validatorId, address(shMonad), isolatedWithdrawalId);
        assertEq(nativeWithdrawalAmount, assets, "native withdrawal should include the sub-dust remainder");

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, lockedAmount);

        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);
        assertFalse(frozen, "dust-rounded isolated exit should not freeze the protocol");
        assertFalse(closed, "dust-rounded isolated exit should not close the protocol");

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - bobBalanceBefore, lockedAmount, "full exit should pay only the locked amount");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), 0, "full exit should burn every isolated share");

        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets, uint128 isolatedIdleAssets,,)
            = testShMonad.exposeIsolatedTotals();
        assertEq(isolatedTotalAssets, 0, "residual isolated dust should be swept once no claimants remain");
        assertEq(isolatedLiquidAssets, 0, "isolated liquid accounting should fully clear");
        assertEq(isolatedIdleAssets, 0, "isolated idle accounting should fully clear");
    }

    function test_ShMonad_completeUnstakeIsolated_doesNotRepriceLockedExitAfterLaterRewards() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-locked-exit");

        uint256 assets = 12 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        uint256 rewardAmount = 3 ether;
        uint256 lockedAmount = shMonad.previewRedeemIsolated(validatorId, shares);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-locked-exit-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, lockedAmount);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - bobBalanceBefore, lockedAmount, "later isolated rewards must not reprice a locked exit");
        assertEq(
            shMonad.totalAssets(),
            pooledAssetsBefore + rewardAmount,
            "orphaned post-exit upside should flow back into pooled equity instead of overpaying the exiting user"
        );

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_completeUnstakeIsolatedFor_smoothsOrphanedRewardsForPooledJoiner() public {
        if (!useLocalMode) return;

        vm.prank(alice);
        shMonad.deposit{ value: 100 ether }(100 ether, alice);

        (, uint64 validatorId) = _addAndActivateValidator("isolated-locked-exit-smoothing");

        uint256 assets = 18 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 lockedAmount = shMonad.previewRedeemIsolated(validatorId, shares);
        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);

        uint256 rewardAmount = 3 ether;
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-locked-exit-smoothing-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, lockedAmount);

        address pooledJoiner = makeAddr("pooled-joiner-reward-sweep");
        _assertPooledJoinerCannotClaimSweepImmediately(validatorId, pooledJoiner, bob, 50 ether, rewardAmount);

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_shortIsolatedSettlement_revertsInsteadOfHaircuttingRequests() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-short-settlement");

        uint256 bobAssets = 5 ether;
        uint256 aliceAssets = 5 ether;

        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, bobAssets + aliceAssets);

        vm.prank(bob);
        uint64 bobCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);
        vm.prank(alice);
        uint64 aliceCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, aliceShares);

        _advanceUntilIsolatedWithdrawalPending(validatorId);
        vm.deal(address(shMonad), 9 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.UnexpectedIsolatedWithdrawalAmount.selector,
                validatorId,
                bobAssets + aliceAssets,
                9 ether
            )
        );
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, 9 ether);
        testShMonad.setInternalEpoch(bobCompletionEpoch > aliceCompletionEpoch ? bobCompletionEpoch : aliceCompletionEpoch);

        (uint128 bobRequestAmount,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        (uint128 aliceRequestAmount,) = shMonad.getIsolatedUnstakeRequest(alice, validatorId);
        assertEq(bobRequestAmount, bobAssets, "short settlement must not haircut bob's request");
        assertEq(aliceRequestAmount, aliceAssets, "short settlement must not haircut alice's request");
        (,,,,,, uint120 redemptionsPayable,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
        assertEq(redemptionsPayable, bobAssets + aliceAssets, "short settlement must not reduce liabilities");
    }

    function test_ShMonad_fullShortSettlementToZero_revertsInsteadOfZeroingRequests() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-zero-settlement");

        uint256 bobAssets = 5 ether;
        uint256 aliceAssets = 5 ether;

        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, bobAssets + aliceAssets);

        vm.prank(bob);
        uint64 bobCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);
        vm.prank(alice);
        uint64 aliceCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, aliceShares);

        _advanceUntilIsolatedWithdrawalPending(validatorId);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.UnexpectedIsolatedWithdrawalAmount.selector,
                validatorId,
                bobAssets + aliceAssets,
                0
            )
        );
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, 0);
        testShMonad.setInternalEpoch(bobCompletionEpoch > aliceCompletionEpoch ? bobCompletionEpoch : aliceCompletionEpoch);

        (uint128 bobRequestAmount,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        (uint128 aliceRequestAmount,) = shMonad.getIsolatedUnstakeRequest(alice, validatorId);
        assertEq(bobRequestAmount, bobAssets, "full short settlement must not zero bob's request");
        assertEq(aliceRequestAmount, aliceAssets, "full short settlement must not zero alice's request");
    }

    function test_ShMonad_deactivationShortSettlement_revertsInsteadOfPrioritizingClaims() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-deactivation-shortfall");

        uint256 bobAssets = 5 ether;
        uint256 aliceAssets = 5 ether;

        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, bobAssets + aliceAssets);

        vm.prank(bob);
        uint64 bobCompletionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedWithdrawalPending(validatorId);
        vm.deal(address(shMonad), 9 ether);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.UnexpectedIsolatedWithdrawalAmount.selector,
                validatorId,
                bobAssets + aliceAssets,
                9 ether
            )
        );
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, 9 ether);
        testShMonad.setInternalEpoch(bobCompletionEpoch);

        (uint128 bobRequestAmount,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        assertEq(bobRequestAmount, bobAssets, "short settlement must not alter locked exits");
        assertEq(shMonad.balanceOfIsolated(validatorId, alice), aliceShares, "direct claim shares must remain unchanged");
    }

    function test_ShMonad_isolatedWithdrawalSurplus_chargesStakingCommissionAndCreditsNetRestake() public {
        if (!useLocalMode) return;

        uint256 assets = 12 ether;
        uint120 surplus = 2 ether;
        uint16 stakingCommissionBps = 1_000;
        uint120 expectedCommission = surplus * stakingCommissionBps / 10_000;
        uint120 expectedNetSurplus = surplus - expectedCommission;
        (uint64 validatorId, uint256 expectedPrincipal) =
            _startIsolatedWithdrawal("isolated-surplus-commission", assets, false);

        vm.prank(deployer);
        shMonad.updateStakingCommission(stakingCommissionBps);

        (uint128 isolatedTotalBefore, uint128 isolatedLiquidBefore, uint128 isolatedIdleBefore,,) =
            testShMonad.exposeIsolatedTotals();
        (,, uint128 totalZeroYieldBefore) = shMonad.globalLiabilities();
        uint256 ownerCommissionBefore = shMonad.unclaimedOwnerCommission();
        uint256 ownerHMonBefore = hMon.balanceOf(OWNER_COMMISSION_ACCOUNT);
        (uint120 validatorStakingBefore,) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (uint120 globalStakingBefore,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint120 queueToStakeBefore,) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 validatorEarnedBefore) = shMonad.getValidatorRewards(validatorId);

        uint256 amountReceived = expectedPrincipal + surplus;
        vm.deal(address(shMonad), address(shMonad).balance + amountReceived);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(amountReceived));

        (uint128 isolatedTotalAfter, uint128 isolatedLiquidAfter, uint128 isolatedIdleAfter,,) =
            testShMonad.exposeIsolatedTotals();
        (uint120 pendingUnstake, uint120 queuedRestake, uint120 idleAssets, bool isolatedWithdrawalPending) =
            _isolatedExitState(validatorId);
        (,, uint128 totalZeroYieldAfter) = shMonad.globalLiabilities();
        (uint120 validatorStakingAfter,) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (uint120 globalStakingAfter,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint120 queueToStakeAfter,) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 validatorEarnedAfter) = shMonad.getValidatorRewards(validatorId);

        assertFalse(isolatedWithdrawalPending, "withdrawal should be finalized");
        assertEq(pendingUnstake, 0, "pending isolated unstake should clear");
        assertEq(idleAssets, expectedPrincipal, "principal should become isolated idle assets");
        assertEq(queuedRestake, expectedNetSurplus, "net surplus should queue for isolated restake");
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedNetSurplus, "only net surplus increases isolated total");
        assertEq(
            isolatedLiquidAfter - isolatedLiquidBefore,
            expectedPrincipal + expectedNetSurplus,
            "principal plus net surplus should become isolated liquid assets"
        );
        assertEq(isolatedIdleAfter - isolatedIdleBefore, expectedPrincipal, "surplus should not become idle while shares remain");
        assertEq(totalZeroYieldAfter - totalZeroYieldBefore, expectedCommission, "staking commission liability should increase");
        assertEq(
            shMonad.unclaimedOwnerCommission() - ownerCommissionBefore,
            expectedCommission,
            "owner zero-yield commission should increase"
        );
        assertEq(
            hMon.balanceOf(OWNER_COMMISSION_ACCOUNT) - ownerHMonBefore,
            expectedCommission,
            "owner hMON commission should increase"
        );
        assertEq(validatorStakingAfter - validatorStakingBefore, 0, "isolated signal should be excluded by default");
        assertEq(globalStakingAfter - globalStakingBefore, 0, "global isolated signal should be excluded by default");
        assertEq(globalEarnedAfter - globalEarnedBefore, 0, "isolated surplus must not increase pooled earned revenue");
        assertEq(validatorEarnedAfter - validatorEarnedBefore, 0, "isolated surplus must not increase validator pooled revenue");
        assertEq(queueToStakeAfter - queueToStakeBefore, expectedCommission, "commission should remain available to stake");
    }

    function test_ShMonad_isolatedWithdrawalSurplus_addsNetSignalWhenIsolatedRewardsIncluded() public {
        if (!useLocalMode) return;

        uint256 assets = 12 ether;
        uint120 surplus = 3 ether;
        uint16 stakingCommissionBps = 700;
        uint120 expectedCommission = surplus * stakingCommissionBps / 10_000;
        uint120 expectedNetSurplus = surplus - expectedCommission;
        (uint64 validatorId, uint256 expectedPrincipal) =
            _startIsolatedWithdrawal("isolated-surplus-signal", assets, false);

        vm.startPrank(deployer);
        shMonad.updateStakingCommission(stakingCommissionBps);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);
        vm.stopPrank();

        (uint120 validatorStakingBefore,) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (uint120 globalStakingBefore,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();
        uint256 ownerCommissionBefore = shMonad.unclaimedOwnerCommission();

        uint256 amountReceived = expectedPrincipal + surplus;
        vm.deal(address(shMonad), address(shMonad).balance + amountReceived);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(amountReceived));

        (uint120 validatorStakingAfter,) = shMonad.getValidatorAllocationRevenue(validatorId, 0);
        (uint120 globalStakingAfter,) = shMonad.getGlobalAllocationRevenue(0);
        (, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(
            validatorStakingAfter - validatorStakingBefore,
            expectedNetSurplus,
            "enabled signal should count net isolated withdrawal yield"
        );
        assertEq(
            globalStakingAfter - globalStakingBefore,
            expectedNetSurplus,
            "global signal should count net isolated withdrawal yield"
        );
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedNetSurplus, "isolated accounting should receive net surplus");
        assertEq(
            shMonad.unclaimedOwnerCommission() - ownerCommissionBefore,
            expectedCommission,
            "commission should be charged before signal accounting"
        );
        assertEq(globalEarnedAfter - globalEarnedBefore, 0, "isolated surplus must stay out of pooled earned revenue");
    }

    function test_ShMonad_isolatedWithdrawalSurplus_staysIdleWhenOwnerSetExited() public {
        if (!useLocalMode) return;

        uint256 assets = 12 ether;
        uint120 surplus = 2 ether;
        uint16 stakingCommissionBps = 1_500;
        uint120 expectedCommission = surplus * stakingCommissionBps / 10_000;
        uint120 expectedNetSurplus = surplus - expectedCommission;
        (uint64 validatorId, uint256 expectedPrincipal) =
            _startIsolatedWithdrawal("isolated-surplus-exited", assets, true);

        vm.prank(deployer);
        shMonad.updateStakingCommission(stakingCommissionBps);

        (uint128 isolatedTotalBefore, uint128 isolatedLiquidBefore, uint128 isolatedIdleBefore,,) =
            testShMonad.exposeIsolatedTotals();
        uint256 ownerCommissionBefore = shMonad.unclaimedOwnerCommission();

        uint256 amountReceived = expectedPrincipal + surplus;
        vm.deal(address(shMonad), address(shMonad).balance + amountReceived);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(amountReceived));

        (uint128 isolatedTotalAfter, uint128 isolatedLiquidAfter, uint128 isolatedIdleAfter,,) =
            testShMonad.exposeIsolatedTotals();
        (,,, uint120 queuedRestake,, uint120 idleAssets,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);

        assertEq(queuedRestake, 0, "surplus should not restake after all isolated shares exit");
        assertEq(idleAssets, expectedPrincipal + expectedNetSurplus, "principal and net surplus should stay idle");
        assertEq(isolatedTotalAfter - isolatedTotalBefore, expectedNetSurplus, "only net surplus increases isolated total");
        assertEq(
            isolatedLiquidAfter - isolatedLiquidBefore,
            expectedPrincipal + expectedNetSurplus,
            "principal and net surplus should be liquid"
        );
        assertEq(
            isolatedIdleAfter - isolatedIdleBefore,
            expectedPrincipal + expectedNetSurplus,
            "principal and net surplus should be immediately payable"
        );
        assertEq(
            shMonad.unclaimedOwnerCommission() - ownerCommissionBefore,
            expectedCommission,
            "staking commission should still be charged after all shares exit"
        );
    }

    function test_ShMonad_completeUnstakeIsolatedFor_smoothsOrphanedWithdrawalSurplusForPooledJoiner() public {
        if (!useLocalMode) return;

        vm.prank(alice);
        shMonad.deposit{ value: 100 ether }(100 ether, alice);

        uint256 assets = 12 ether;
        uint120 surplus = 2 ether;
        (uint64 validatorId, uint256 expectedPrincipal) =
            _startIsolatedWithdrawal("isolated-surplus-sweep-smoothing", assets, true);

        uint256 amountReceived = expectedPrincipal + surplus;
        vm.deal(address(shMonad), address(shMonad).balance + amountReceived);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(amountReceived));

        (, uint64 completionEpoch) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, expectedPrincipal);

        address pooledJoiner = makeAddr("pooled-joiner-surplus-sweep");
        _assertPooledJoinerCannotClaimSweepImmediately(validatorId, pooledJoiner, bob, 50 ether, surplus);
    }

    function test_ShMonad_isolatedRequestViewsUseFixedPrincipal() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-fixed-principal");

        uint256 firstAssets = 5 ether;
        uint256 secondAssets = 3 ether;

        vm.prank(bob);
        uint256 firstShares = shMonad.depositIsolated{ value: firstAssets }(validatorId, firstAssets, bob);
        vm.prank(bob);
        uint256 secondShares = shMonad.depositIsolated{ value: secondAssets }(validatorId, secondAssets, bob);
        _advanceUntilIsolatedActive(validatorId, firstAssets + secondAssets);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, firstShares);
        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, secondShares);

        uint32 requestCount = shMonad.getIsolatedUnstakeRequestCount(validatorId);
        assertEq(requestCount, 1, "same-account requests should collapse");

        (uint128 amountMon, uint64 requestCompletionEpoch) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        assertEq(amountMon, firstAssets + secondAssets, "view should return fixed principal");
        assertEq(requestCompletionEpoch, completionEpoch, "view completion epoch should match latest request");
    }

    function test_ShMonad_rewardsAfterAllIsolatedSharesExit_stayIdleInsteadOfRestaking() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-exit-reward");

        uint256 assets = 18 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        uint256 rewardAmount = 3 ether;
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-exit-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        (
            uint120 activeStake,
            ,
            ,
            uint120 queuedRestake,
            uint120 queuedUnstake,
            uint120 idleAssets,
            uint120 redemptionsPayable,
            ,
            ,
            ,
            ,
            ,
        ) = shMonad.getIsolatedValidatorState(validatorId);

        assertEq(queuedRestake, 0, "post-exit isolated rewards must not queue for restake");
        assertEq(idleAssets, rewardAmount, "post-exit isolated rewards should stay liquid for exits");
        assertEq(queuedUnstake, assets, "principal should remain queued for unstake");
        assertEq(activeStake, assets, "active stake should remain unchanged until withdrawal begins");
        assertEq(redemptionsPayable, assets, "request should remain locked at the preview amount");

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_depositIsolated_revertsWhileExitedOwnerSetHasRewardResidual() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-exit-reward-zero-shares");

        uint256 assets = 18 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        uint256 rewardAmount = 3 ether;
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-exit-reward-zero-shares-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        uint256 newDeposit = MIN_VALIDATOR_DEPOSIT;
        assertEq(shMonad.totalSupplyIsolated(validatorId), 0, "owner set should have exited");
        assertEq(shMonad.previewDepositIsolated(validatorId, newDeposit), 0, "residual equity should zero the mint");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedSettlementInProgress.selector, validatorId));
        shMonad.depositIsolated{ value: newDeposit }(validatorId, newDeposit, alice);

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_depositIsolated_revertsWhileExitedOwnerSetHasWithdrawalResidual() public {
        if (!useLocalMode) return;

        uint256 assets = 12 ether;
        uint120 surplus = 2 ether;
        (uint64 validatorId, uint256 expectedPrincipal) =
            _startIsolatedWithdrawal("isolated-exit-surplus-zero-shares", assets, true);

        uint256 amountReceived = expectedPrincipal + surplus;
        vm.deal(address(shMonad), address(shMonad).balance + amountReceived);
        testShMonad.harnessFinalizeCompletedIsolatedWithdrawal(validatorId, uint128(amountReceived));

        uint256 newDeposit = MIN_VALIDATOR_DEPOSIT;
        assertEq(shMonad.totalSupplyIsolated(validatorId), 0, "owner set should have exited");
        assertEq(shMonad.previewDepositIsolated(validatorId, newDeposit), 0, "surplus equity should zero the mint");

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedSettlementInProgress.selector, validatorId));
        shMonad.depositIsolated{ value: newDeposit }(validatorId, newDeposit, alice);
    }

    function test_ShMonad_crankCoinbaseDonationDuringIsolatedExitUsesExistingSnapshot() public {
        if (!useLocalMode) return;

        (address coinbase, uint64 validatorId, address validatorAuth) =
            _addAndActivateValidatorWithCoinbaseContract("isolated-coinbase-exit");

        vm.prank(validatorAuth);
        ICoinbase(coinbase).updateShMonadDonationRate(SCALE);

        uint256 assets = 12 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        (,,,,,,, uint120 snapshotPooledStake, uint120 snapshotIsolatedStake,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(snapshotPooledStake, 0, "test should isolate the coinbase donation split");
        assertEq(snapshotIsolatedStake, assets, "isolated snapshot should capture pre-exit stake");

        uint256 lockedAmount = shMonad.previewRedeemIsolated(validatorId, shares);
        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        (uint128 isolatedTotalBefore, uint128 isolatedLiquidBefore, uint128 isolatedIdleBefore,,) =
            testShMonad.exposeIsolatedTotals();
        uint256 pooledAssetsBefore = shMonad.totalAssets();

        uint256 donationAmount = 3 ether;
        (bool funded,) = coinbase.call{ value: donationAmount }("");
        assertTrue(funded, "funding coinbase should succeed");

        _advanceEpochAndCrank();

        (
            uint120 activeStake,
            ,
            uint120 pendingUnstake,
            uint120 queuedRestake,
            uint120 queuedUnstake,
            uint120 idleAssets,
            uint120 redemptionsPayable,
            ,
            uint120 snapshotIsolatedAfter,
            ,
            ,
            ,
        ) = shMonad.getIsolatedValidatorState(validatorId);
        (uint128 isolatedTotalAfter, uint128 isolatedLiquidAfter, uint128 isolatedIdleAfter,,) =
            testShMonad.exposeIsolatedTotals();

        assertEq(address(coinbase).balance, 0, "coinbase donation should be processed during the crank");
        assertEq(activeStake, 0, "isolated stake should have entered the exit path");
        assertEq(pendingUnstake, lockedAmount, "isolated principal should be pending withdrawal");
        assertEq(queuedUnstake, 0, "exit should be fully queued into pending withdrawal");
        assertEq(queuedRestake, 0, "post-exit rewards should stay liquid");
        assertEq(idleAssets, donationAmount, "donation should back the isolated exit as idle assets");
        assertEq(redemptionsPayable, lockedAmount, "locked exit principal should not be repriced");
        assertEq(snapshotIsolatedAfter, 0, "snapshot should refresh only after coinbase settlement");
        assertEq(isolatedTotalAfter - isolatedTotalBefore, donationAmount, "donation should increase isolated assets");
        assertEq(isolatedLiquidAfter - isolatedLiquidBefore, donationAmount, "donation should remain liquid");
        assertEq(isolatedIdleAfter - isolatedIdleBefore, donationAmount, "donation should stay idle for exits");
        assertEq(shMonad.totalAssets(), pooledAssetsBefore, "coinbase donation should not be routed to pooled equity");
    }

    function test_ShMonad_staleIsolatedSnapshotsWithoutClaimants_doNotPoisonFutureDeposits() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-stale-snapshot");

        uint256 assets = 8 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);
        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, assets);

        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        uint256 rewardAmount = 2 ether;
        staking.harnessSetProposerValId(validatorId);
        address briber = makeAddr("isolated-stale-snapshot-briber");
        vm.deal(briber, rewardAmount);
        vm.prank(briber);
        shMonad.boostYield{ value: rewardAmount }(briber);

        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(isolatedTotalAssets, 0, "no-claimant validators must not accrue fresh isolated rewards from stale snapshots");
        assertEq(
            shMonad.totalAssets(),
            pooledAssetsBefore + rewardAmount,
            "stale isolated snapshots must route later rewards into pooled equity"
        );

        uint256 previewShares = shMonad.previewDepositIsolated(validatorId, assets);
        vm.prank(alice);
        uint256 mintedShares = shMonad.depositIsolated{ value: assets }(validatorId, assets, alice);
        assertEq(mintedShares, previewShares, "future isolated deposits must price from a clean owner set");

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_claimDeactivatedIsolated_requiresFullIdleThenTransfers() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-claim");

        uint256 assets = 7 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedValidatorNotFullyIdle.selector, validatorId));
        shMonad.claimDeactivatedIsolated(validatorId, shares, bob);

        _advanceUntilIsolatedFullyIdle(validatorId);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        uint256 claimed = shMonad.claimDeactivatedIsolated(validatorId, shares, bob);

        assertEq(claimed, assets, "direct claim should return the validator's idle isolated assets");
        assertEq(bob.balance - bobBalanceBefore, assets, "receiver should get the claimed isolated assets");
        assertEq(shMonad.balanceOfIsolated(validatorId, bob), 0, "claim should burn remaining isolated shares");
    }

    function test_ShMonad_deactivatedValidator_canLeaveCrankSequence_beforeIdleClaimsAreWithdrawn() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-reuse-guard");

        uint256 assets = 7 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedFullyIdle(validatorId);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        assertFalse(shMonad.isValidatorActive(validatorId), "validator should leave the crank sequence once fully idle");

        vm.startPrank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);
        vm.stopPrank();

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        uint256 claimed = shMonad.claimDeactivatedIsolated(validatorId, shares, bob);
        assertEq(claimed, assets, "idle isolated funds should remain claimable after validator removal");
        assertEq(bob.balance - bobBalanceBefore, assets, "receiver should get the delayed isolated claim");

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after isolated state clears");
    }

    function test_ShMonad_completeUnstakeIsolatedFor_paysOwnerAndUnlocksOtherDeactivatedClaims() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-complete");

        uint256 bobAssets = 4 ether;
        uint256 aliceAssets = 6 ether;
        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, bobAssets + aliceAssets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, bobAssets);
        _advanceUntilIsolatedFullyIdle(validatorId);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedDirectClaimUnavailable.selector, validatorId));
        shMonad.claimDeactivatedIsolated(validatorId, aliceShares, alice);

        uint256 bobBalanceBefore = bob.balance;
        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, bob);
        assertEq(completed, bobAssets, "permissionless completion should return the locked request amount");
        assertEq(bob.balance - bobBalanceBefore, bobAssets, "permissionless completion should pay the request owner");
        assertEq(alice.balance - aliceBalanceBefore, 0, "permissionless completion must not pay the caller");

        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolated(validatorId, aliceShares, alice);
        assertEq(claimed, aliceAssets, "other isolated holders should claim once the abandoned request is finalized");
    }

    function test_ShMonad_withdrawalIds_partitionPooledAndIsolated() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-withdraw-ids");

        uint256 isolatedDeposit = 6 ether;
        vm.prank(bob);
        uint256 isolatedShares = shMonad.depositIsolated{ value: isolatedDeposit }(validatorId, isolatedDeposit, bob);
        _advanceUntilIsolatedActive(validatorId, isolatedDeposit);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, isolatedShares);

        _advanceEpochAndCrank();

        uint8 pooledWithdrawalId = testShMonad.harnessConsumeWithdrawalId(validatorId, false);
        assertGe(pooledWithdrawalId, POOLED_WITHDRAW_ID_MIN, "pooled withdrawal id must be in pooled range");
        assertLe(pooledWithdrawalId, POOLED_WITHDRAW_ID_MAX, "pooled withdrawal id must be in pooled range");

        (,,,,,,,,,,, uint8 isolatedWithdrawalId, bool isolatedPending) = shMonad.getIsolatedValidatorState(validatorId);
        assertTrue(isolatedPending, "isolated withdrawal should be initiated");
        assertGe(isolatedWithdrawalId, ISOLATED_WITHDRAW_ID_MIN, "isolated withdrawal id must be in isolated range");
        assertLe(isolatedWithdrawalId, ISOLATED_WITHDRAW_ID_MAX, "isolated withdrawal id must be in isolated range");
        assertTrue(pooledWithdrawalId != isolatedWithdrawalId, "pooled and isolated ids must never collide");

        (uint256 isolatedWithdrawalAmount,,) =
            staking.getWithdrawalRequest(validatorId, address(shMonad), isolatedWithdrawalId);
        assertGt(isolatedWithdrawalAmount, 0, "isolated withdrawal id must correspond to a live precompile request");
    }

    function test_ShMonad_legacyPooledWithdrawalInIsolatedRange_isSkippedWhenSeedingCursor() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-legacy-withdraw-id");

        (uint64 stakingEpoch,) = staking.getEpoch();

        MockMonadStakingPrecompile.WithdrawalSeed[] memory seeds = new MockMonadStakingPrecompile.WithdrawalSeed[](1);
        seeds[0] = MockMonadStakingPrecompile.WithdrawalSeed({
            valId: validatorId,
            delegator: address(shMonad),
            withdrawalId: ISOLATED_WITHDRAW_ID_MIN,
            amount: 1 ether,
            accumulator: 0,
            epoch: stakingEpoch
        });
        staking.harnessUpsertWithdrawals(seeds);

        uint256 assets = 6 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        (uint8 isolatedWithdrawalId,) = _advanceUntilIsolatedWithdrawalPending(validatorId);
        assertEq(
            isolatedWithdrawalId,
            ISOLATED_WITHDRAW_ID_MIN + 1,
            "the seeded isolated cursor must skip legacy pooled occupancy in the isolated range"
        );
    }

    function test_ShMonad_isolatedDustRewards_retryUntilTheyCanRestake() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-dust-restake");

        uint256 assets = 5 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);
        testShMonad.harnessSetIsolatedSnapshots(validatorId, 0, uint120(assets));

        uint256 dustReward = DUST_THRESHOLD - 1;
        staking.harnessSetProposerValId(validatorId);
        address firstBriber = makeAddr("isolated-dust-restake-1");
        vm.deal(firstBriber, dustReward);
        vm.prank(firstBriber);
        shMonad.boostYield{ value: dustReward }(firstBriber);

        _advanceEpochAndCrank();

        (, , uint120 pendingUnstake, uint120 queuedRestake, , , , , , , , ,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertEq(pendingUnstake, 0, "dust rewards should not create a withdrawal");
        assertEq(queuedRestake, dustReward, "sub-dust isolated rewards should stay queued for retry");

        address secondBriber = makeAddr("isolated-dust-restake-2");
        vm.deal(secondBriber, DUST_THRESHOLD);
        vm.prank(secondBriber);
        shMonad.boostYield{ value: DUST_THRESHOLD }(secondBriber);

        _advanceEpochAndCrank();

        (, uint120 pendingStakeAfter,, uint120 queuedRestakeAfter,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        assertGt(pendingStakeAfter, 0, "once enough isolated rewards accumulate they should re-enter staking");
        assertEq(queuedRestakeAfter, 0, "successful retry should clear the queued isolated restake");

        vm.coinbase(address(0));
        staking.harnessSetProposerValId(0);
    }

    function test_ShMonad_deactivatedValidator_allowsOutstandingRequestThenDirectClaim() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-deactivation-request");

        uint256 bobAssets = 4 ether;
        uint256 aliceAssets = 6 ether;
        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        vm.prank(alice);
        uint256 aliceShares = shMonad.depositIsolated{ value: aliceAssets }(validatorId, aliceAssets, alice);
        _advanceUntilIsolatedActive(validatorId, bobAssets + aliceAssets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.IsolatedValidatorNotFullyIdle.selector, validatorId));
        shMonad.claimDeactivatedIsolated(validatorId, aliceShares, alice);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, bobAssets);

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);
        assertEq(bob.balance - bobBalanceBefore, bobAssets, "existing isolated requests should still settle after deactivation");

        _advanceUntilIsolatedFullyIdle(validatorId);

        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolated(validatorId, aliceShares, alice);
        assertEq(claimed, aliceAssets, "remaining isolated holder should claim once the validator is fully idle");
        assertEq(alice.balance - aliceBalanceBefore, aliceAssets, "direct claim should transfer the remaining idle assets");
    }

    function test_ShMonad_deactivatedValidator_reuseBlockedUntilOutstandingIsolatedRequestCompletes() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-request-reuse-guard");

        uint256 bobAssets = 5 ether;
        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        _advanceUntilIsolatedActive(validatorId, bobAssets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, bobAssets);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        assertFalse(shMonad.isValidatorActive(validatorId), "validator should leave the crank sequence before request completion");

        vm.startPrank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);
        vm.stopPrank();

        uint256 bobBalanceBefore = bob.balance;
        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);
        assertEq(
            bob.balance - bobBalanceBefore,
            bobAssets,
            "outstanding isolated requests should still complete after validator removal"
        );

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after outstanding request clears");
    }

    function test_ShMonad_completeUnstakeIsolatedFor_allowsValidatorReuseAfterAbandonedRequest() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-request-reuse");

        uint256 bobAssets = 5 ether;
        vm.prank(bob);
        uint256 bobShares = shMonad.depositIsolated{ value: bobAssets }(validatorId, bobAssets, bob);
        _advanceUntilIsolatedActive(validatorId, bobAssets);

        vm.prank(bob);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, bobShares);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, bobAssets);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        assertFalse(
            shMonad.isValidatorActive(validatorId),
            "validator should still leave the crank sequence before permissionless completion"
        );

        vm.startPrank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);
        vm.stopPrank();

        uint256 bobBalanceBefore = bob.balance;
        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, bob);
        assertEq(completed, bobAssets, "permissionless completion should settle the abandoned request");
        assertEq(bob.balance - bobBalanceBefore, bobAssets, "permissionless completion should pay the request owner");
        assertEq(alice.balance - aliceBalanceBefore, 0, "permissionless completion must not pay the caller");

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after permissionless completion");
    }

    function test_ShMonad_completeUnstakeIsolatedFor_forceSendsToNonPayableOwner() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-force-complete");
        IsolatedStakeNonPayableOwner owner = new IsolatedStakeNonPayableOwner(address(shMonad));

        uint256 assets = 5 ether;
        uint256 shares = owner.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint64 completionEpoch = owner.requestUnstakeIsolated(validatorId, shares);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, assets);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);

        uint256 ownerBalanceBefore = address(owner).balance;
        vm.prank(alice);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, address(owner));
        assertEq(completed, assets, "permissionless completion should settle the abandoned request");
        assertEq(address(owner).balance - ownerBalanceBefore, assets, "force-send should fund a non-payable owner");

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after forced completion");
    }

    function test_ShMonad_completeUnstakeIsolatedFor_boundsOwnerReceiveGas() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-gas-complete");
        IsolatedStakeGasObservingOwner owner = new IsolatedStakeGasObservingOwner(address(shMonad));

        uint256 assets = 5 ether;
        uint256 shares = owner.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint64 completionEpoch = owner.requestUnstakeIsolated(validatorId, shares);
        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, assets);

        uint256 ownerBalanceBefore = address(owner).balance;
        vm.prank(alice);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, address(owner));

        assertEq(completed, assets, "permissionless completion should settle the observed owner request");
        assertEq(address(owner).balance - ownerBalanceBefore, assets, "observed owner should receive the payout");
        assertGt(owner.receiveGas(), 0, "owner receive hook should run");
        assertLe(
            owner.receiveGas(),
            SOLADY_NO_GRIEF_STIPEND + ETH_VALUE_STIPEND,
            "owner receive hook gas should be bounded"
        );
    }

    function test_ShMonad_claimDeactivatedIsolatedFor_allowsValidatorReuseAfterAbandonedShares() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-claim-reuse");

        uint256 assets = 7 ether;
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedFullyIdle(validatorId);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        assertFalse(shMonad.isValidatorActive(validatorId), "validator should be removed before permissionless claim");

        vm.startPrank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);
        vm.stopPrank();

        uint256 bobBalanceBefore = bob.balance;
        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolatedFor(validatorId, shares, bob);
        assertEq(claimed, assets, "permissionless claim should settle the abandoned isolated shares");
        assertEq(bob.balance - bobBalanceBefore, assets, "permissionless claim should pay the share owner");
        assertEq(alice.balance - aliceBalanceBefore, 0, "permissionless claim must not pay the caller");

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after permissionless claim");
    }

    function test_ShMonad_claimDeactivatedIsolatedFor_forceSendsToNonPayableOwner() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-force-claim");
        IsolatedStakeNonPayableOwner owner = new IsolatedStakeNonPayableOwner(address(shMonad));

        uint256 assets = 7 ether;
        uint256 shares = owner.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);

        _advanceUntilIsolatedFullyIdle(validatorId);
        while (testShMonad.exposeInternalEpoch() < deactivationEpoch + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1) {
            _advanceEpochAndCrank();
        }

        vm.prank(deployer);
        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.ValidatorHasOutstandingIsolatedState.selector, validatorId)
        );
        shMonad.addValidator(validatorId, validator);

        uint256 ownerBalanceBefore = address(owner).balance;
        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolatedFor(validatorId, shares, address(owner));
        assertEq(claimed, assets, "permissionless claim should settle the abandoned isolated shares");
        assertEq(address(owner).balance - ownerBalanceBefore, assets, "force-send should fund a non-payable owner");

        vm.prank(deployer);
        shMonad.addValidator(validatorId, validator);
        assertTrue(shMonad.isValidatorActive(validatorId), "validator should be reusable after forced claim");
    }

    function test_ShMonad_claimDeactivatedIsolatedFor_boundsOwnerReceiveGas() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-permissionless-gas-claim");
        IsolatedStakeGasObservingOwner owner = new IsolatedStakeGasObservingOwner(address(shMonad));

        uint256 assets = 7 ether;
        uint256 shares = owner.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);
        _advanceUntilIsolatedFullyIdle(validatorId);

        uint256 ownerBalanceBefore = address(owner).balance;
        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolatedFor(validatorId, shares, address(owner));

        assertEq(claimed, assets, "permissionless claim should settle the observed owner shares");
        assertEq(address(owner).balance - ownerBalanceBefore, assets, "observed owner should receive the payout");
        assertGt(owner.receiveGas(), 0, "owner receive hook should run");
        assertLe(
            owner.receiveGas(),
            SOLADY_NO_GRIEF_STIPEND + ETH_VALUE_STIPEND,
            "owner receive hook gas should be bounded"
        );
    }

    function test_ShMonad_unexpectedWindfall_splitsBetweenPooledAndIsolatedBySnapshot() public {
        if (!useLocalMode) return;

        (address validator, uint64 validatorId) = _addAndActivateValidator("isolated-windfall");

        uint256 pooledAssets = 40 ether;
        vm.prank(alice);
        shMonad.deposit{ value: pooledAssets }(pooledAssets, alice);

        uint256 isolatedAssets = 60 ether;
        vm.prank(bob);
        shMonad.depositIsolated{ value: isolatedAssets }(validatorId, isolatedAssets, bob);
        _advanceUntilIsolatedActive(validatorId, isolatedAssets);

        testShMonad.harnessRollValidatorEpochForwards(validator, uint128(pooledAssets));
        testShMonad.harnessSetIsolatedSnapshots(validatorId, uint120(pooledAssets), uint120(isolatedAssets));

        (, uint256 lastAccumulator, uint256 rewards, uint256 deltaStake, uint256 nextDeltaStake, uint64 deltaEpoch, uint64 nextDeltaEpoch)
            = staking.getDelegator(validatorId, address(shMonad));

        MockMonadStakingPrecompile.DelegatorSeed[] memory seeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        seeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: validatorId,
            delegator: address(shMonad),
            stake: pooledAssets + isolatedAssets + 10 ether,
            lastAccumulator: lastAccumulator,
            rewards: rewards,
            deltaStake: deltaStake,
            nextDeltaStake: nextDeltaStake,
            deltaEpoch: deltaEpoch,
            nextDeltaEpoch: nextDeltaEpoch
        });
        staking.harnessUpsertDelegators(seeds);

        uint256 pooledAssetsBefore = shMonad.totalAssets();
        (uint128 isolatedTotalBefore,,,,) = testShMonad.exposeIsolatedTotals();

        _advanceEpochAndCrank();

        assertEq(
            shMonad.totalAssets() - pooledAssetsBefore,
            4 ether,
            "unexpected validator windfalls should only credit the pooled share into shMON"
        );
        (uint128 isolatedTotalAfter,,,,) = testShMonad.exposeIsolatedTotals();
        assertEq(
            isolatedTotalAfter - isolatedTotalBefore,
            6 ether,
            "unexpected validator windfalls should credit the isolated share into isolated accounting"
        );
    }

    function testFuzz_ShMonad_previewDepositIsolated_matchesMintedShares(uint96 rawAssets) public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-preview-deposit");

        uint256 assets = bound(uint256(rawAssets), MIN_VALIDATOR_DEPOSIT, 500 ether);
        uint256 previewShares = shMonad.previewDepositIsolated(validatorId, assets);

        vm.prank(bob);
        uint256 mintedShares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);

        assertEq(mintedShares, previewShares, "previewDepositIsolated must match depositIsolated");
    }

    function testFuzz_ShMonad_previewRedeemIsolated_matchesLockedRequestAmount(uint96 rawAssets, uint16 redeemBps) public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-preview-redeem");

        uint256 assets = bound(uint256(rawAssets), MIN_VALIDATOR_DEPOSIT, 500 ether);

        vm.prank(bob);
        uint256 mintedShares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 sharesToRedeem = mintedShares * bound(uint256(redeemBps), 1, 10_000) / 10_000;
        if (sharesToRedeem == 0) sharesToRedeem = 1;
        if (sharesToRedeem < mintedShares) {
            uint256 remainingShares = mintedShares - sharesToRedeem;
            if (shMonad.previewRedeemIsolated(validatorId, remainingShares) < MIN_VALIDATOR_DEPOSIT) {
                sharesToRedeem = mintedShares;
            }
        }

        uint256 previewAssets = shMonad.previewRedeemIsolated(validatorId, sharesToRedeem);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, sharesToRedeem);

        (uint128 requestAmount,) = shMonad.getIsolatedUnstakeRequest(bob, validatorId);
        assertEq(requestAmount, previewAssets, "requestUnstakeIsolated must lock the previewRedeem amount");
    }

    function test_ShMonad_completeUnstakeIsolated_reentrancyBlocked() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-reentry-complete");
        IsolatedStakeReentrancyAttacker attacker = new IsolatedStakeReentrancyAttacker(address(shMonad));

        uint256 assets = 4 ether;
        vm.deal(address(this), assets);
        attacker.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 shares = shMonad.balanceOfIsolated(validatorId, address(attacker));
        attacker.requestUnstakeIsolated(validatorId, shares);

        (uint128 requestAmount, uint64 completionEpoch) = shMonad.getIsolatedUnstakeRequest(address(attacker), validatorId);
        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, requestAmount);

        uint256 attackerBalanceBefore = address(attacker).balance;
        attacker.attackComplete(validatorId);

        assertTrue(attacker.reentryBlocked(), "reentrant completeUnstakeIsolated call should be blocked");
        assertEq(_revertSelector(attacker.lastRevertData()), REENTRANCY_SELECTOR, "unexpected reentrancy revert");
        assertEq(
            address(attacker).balance - attackerBalanceBefore,
            requestAmount,
            "attacker contract should still receive the outer payout"
        );
    }

    function test_ShMonad_claimDeactivatedIsolated_reentrancyBlocked() public {
        if (!useLocalMode) return;

        (, uint64 validatorId) = _addAndActivateValidator("isolated-reentry-claim");
        IsolatedStakeReentrancyAttacker attacker = new IsolatedStakeReentrancyAttacker(address(shMonad));

        uint256 assets = 4 ether;
        vm.deal(address(this), assets);
        attacker.depositIsolated{ value: assets }(validatorId);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);
        _advanceUntilIsolatedFullyIdle(validatorId);

        uint256 shares = shMonad.balanceOfIsolated(validatorId, address(attacker));
        uint256 attackerBalanceBefore = address(attacker).balance;
        attacker.attackClaim(validatorId, shares);

        assertTrue(attacker.reentryBlocked(), "reentrant claimDeactivatedIsolated call should be blocked");
        assertEq(_revertSelector(attacker.lastRevertData()), REENTRANCY_SELECTOR, "unexpected reentrancy revert");
        assertEq(
            address(attacker).balance - attackerBalanceBefore,
            assets,
            "attacker contract should still receive the outer claim"
        );
    }

    function _assertIsolatedPendingMetadataInvariant(uint64 validatorId, uint256 expectedPrincipal) internal view {
        (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) =
            shMonad.getIsolatedValidatorState(validatorId);
        (uint120 rewardProductiveStake, uint120[3] memory amounts, uint64[3] memory activationEpochs) =
            testShMonad.exposeIsolatedPendingStakeState(validatorId);

        uint256 trackedPending = rewardProductiveStake;
        for (uint256 i; i < amounts.length; ++i) {
            trackedPending += amounts[i];
            if (amounts[i] == 0) {
                assertEq(activationEpochs[i], 0, "empty cohort should not retain an activation epoch");
                continue;
            }

            assertGt(activationEpochs[i], 0, "live cohort should retain its activation epoch");
            for (uint256 j = i + 1; j < amounts.length; ++j) {
                if (amounts[j] != 0) {
                    assertTrue(
                        activationEpochs[i] != activationEpochs[j],
                        "equal activation epochs should merge into one cohort"
                    );
                }
            }
        }

        assertLe(trackedPending, pendingStake, "activation metadata must remain bounded by local pending stake");
        assertEq(
            uint256(activeStake) + pendingStake,
            expectedPrincipal,
            "active and pending isolated principal must be conserved"
        );
    }

    function _cohortAmountAtEpoch(
        uint120[3] memory amounts,
        uint64[3] memory activationEpochs,
        uint64 targetEpoch
    )
        internal
        pure
        returns (uint120 amount)
    {
        for (uint256 i; i < amounts.length; ++i) {
            if (activationEpochs[i] == targetEpoch) amount += amounts[i];
        }
    }

    function _occupiedCohortCount(uint120[3] memory amounts) internal pure returns (uint256 count) {
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] != 0) ++count;
        }
    }

    function _seedShMonadNativePosition(
        uint64 validatorId,
        uint120 activeStake,
        uint120 deltaStake,
        uint120 nextDeltaStake,
        uint64 deltaEpoch,
        uint64 nextDeltaEpoch
    )
        internal
    {
        MockMonadStakingPrecompile.DelegatorSeed[] memory seeds =
            new MockMonadStakingPrecompile.DelegatorSeed[](1);
        seeds[0] = MockMonadStakingPrecompile.DelegatorSeed({
            valId: validatorId,
            delegator: address(shMonad),
            stake: activeStake,
            lastAccumulator: 0,
            rewards: 0,
            deltaStake: deltaStake,
            nextDeltaStake: nextDeltaStake,
            deltaEpoch: deltaEpoch,
            nextDeltaEpoch: nextDeltaEpoch
        });
        staking.harnessUpsertDelegators(seeds);
    }

    function _addNativeActiveValidator(string memory tag) internal returns (address validator, uint64 validatorId) {
        validator = makeAddr(tag);
        validatorId = staking.registerValidator(validator);

        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(validatorId);

        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.startPrank(deployer);
        shMonad.addValidator(validatorId, validator);
        vm.stopPrank();
    }

    function _addAndActivateValidator(string memory tag) internal returns (address validator, uint64 validatorId) {
        (validator, validatorId) = _addNativeActiveValidator(tag);
        _advanceUntilValidatorSnapshotReady(validatorId);
    }

    function _advanceUntilValidatorSnapshotReady(uint64 validatorId) internal {
        for (uint256 i = 0; i < 8; ++i) {
            (uint64 validatorDataEpoch,,,,,,) = shMonad.getValidatorData(validatorId);
            if (validatorDataEpoch != 0) return;
            _advanceEpochAndCrank();
        }

        (uint64 finalValidatorDataEpoch,,,,,,) = shMonad.getValidatorData(validatorId);
        require(finalValidatorDataEpoch != 0, "validator snapshot should be ready");
    }

    function _addAndActivateValidatorWithCoinbaseContract(string memory tag)
        internal
        returns (address coinbase, uint64 validatorId, address validatorAuth)
    {
        validatorAuth = makeAddr(string.concat(tag, "-auth"));
        validatorId = staking.registerValidator(validatorAuth);

        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validatorAuth, stakeAmount);
        vm.prank(validatorAuth);
        staking.delegate{ value: stakeAmount }(validatorId);

        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        coinbase = shMonad.addValidator(validatorId);
        _advanceUntilValidatorSnapshotReady(validatorId);
    }

    function _startIsolatedWithdrawal(
        string memory tag,
        uint256 assets,
        bool exitAllShares
    )
        internal
        returns (uint64 validatorId, uint256 expectedPrincipal)
    {
        (, validatorId) = _addAndActivateValidator(tag);

        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, bob);
        _advanceUntilIsolatedActive(validatorId, assets);

        uint256 sharesToWithdraw = exitAllShares ? shares : shares / 2;
        expectedPrincipal = shMonad.previewRedeemIsolated(validatorId, sharesToWithdraw);

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, sharesToWithdraw);

        (, uint120 pendingUnstake) = _advanceUntilIsolatedWithdrawalPending(validatorId);
        assertEq(pendingUnstake, expectedPrincipal, "pending isolated unstake should match previewed principal");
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
        returns (uint8 withdrawalId, uint120 pendingUnstake)
    {
        for (uint256 i; i < 8; ++i) {
            bool isolatedWithdrawalPending;
            (
                ,
                ,
                pendingUnstake,
                ,
                ,
                ,
                ,
                ,
                ,
                ,
                ,
                withdrawalId,
                isolatedWithdrawalPending
            ) = shMonad.getIsolatedValidatorState(validatorId);
            if (isolatedWithdrawalPending) return (withdrawalId, pendingUnstake);
            _advanceEpochAndCrank();
        }
        revert("isolated withdrawal did not become pending");
    }

    function _advanceUntilIsolatedLiquidityReady(uint64 validatorId, uint64 completionEpoch, uint256 requiredIdleAssets)
        internal
    {
        for (uint256 i; i < 20; ++i) {
            (, , , , , uint120 idleAssets,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
            if (shMonad.getInternalEpoch() >= completionEpoch && idleAssets >= requiredIdleAssets) return;
            _advanceEpochAndCrank();
        }
        revert("isolated liquidity did not become ready");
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

    function _assertPooledJoinerCannotClaimSweepImmediately(
        uint64 validatorId,
        address pooledJoiner,
        address requestOwner,
        uint256 pooledJoinAmount,
        uint256 expectedSweep
    )
        internal
    {
        vm.deal(pooledJoiner, INITIAL_BALANCE);
        vm.prank(pooledJoiner);
        uint256 joinerShares = shMonad.deposit{ value: pooledJoinAmount }(pooledJoinAmount, pooledJoiner);

        uint256 redeemQuoteBefore = shMonad.previewRedeem(joinerShares);
        uint256 unstakeQuoteBefore = shMonad.previewUnstake(joinerShares);
        uint256 rawPooledAssetsBefore = shMonad.totalAssets();
        (, uint120 earnedRevenueBefore) = testShMonad.exposeGlobalRevenueCurrent();
        (uint128 requestAmount,) = shMonad.getIsolatedUnstakeRequest(requestOwner, validatorId);
        uint256 ownerBalanceBefore = requestOwner.balance;

        vm.prank(pooledJoiner);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, requestOwner);

        assertEq(completed, requestAmount, "permissionless completion should pay the fixed request amount");
        assertEq(
            requestOwner.balance - ownerBalanceBefore, requestAmount, "permissionless completion should pay the owner"
        );
        assertEq(shMonad.totalAssets() - rawPooledAssetsBefore, expectedSweep, "raw pooled equity should receive sweep");

        (, uint120 earnedRevenueAfter) = testShMonad.exposeGlobalRevenueCurrent();
        assertEq(
            uint256(earnedRevenueAfter - earnedRevenueBefore),
            expectedSweep,
            "swept isolated value should enter pooled smoothing"
        );
        assertEq(shMonad.previewRedeem(joinerShares), redeemQuoteBefore, "immediate redeem quote should exclude sweep");
        assertEq(shMonad.previewUnstake(joinerShares), unstakeQuoteBefore, "immediate unstake quote should exclude sweep");

        vm.prank(pooledJoiner);
        shMonad.requestUnstake(joinerShares);
        (uint128 requestedAmount,) = shMonad.getUnstakeRequest(pooledJoiner);
        assertEq(requestedAmount, unstakeQuoteBefore, "traditional request should use the smoothed quote");
    }

    function _revertSelector(bytes memory revertData) internal pure returns (bytes4 selector) {
        if (revertData.length < 4) return bytes4(0);
        assembly ("memory-safe") {
            selector := mload(add(revertData, 0x20))
        }
    }

    function _isolatedExitState(uint64 validatorId)
        internal
        view
        returns (uint120 pendingUnstake, uint120 queuedRestake, uint120 idleAssets, bool isolatedWithdrawalPending)
    {
        (,, pendingUnstake, queuedRestake,, idleAssets,,,,,,, isolatedWithdrawalPending) =
            shMonad.getIsolatedValidatorState(validatorId);
    }
}
