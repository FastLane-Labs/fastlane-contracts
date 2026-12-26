// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Vm } from "forge-std/Vm.sol";
import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import {
    TARGET_FLOAT,
    FLOAT_PLACEHOLDER,
    SCALE,
    EPOCHS_TRACKED,
    DUST_THRESHOLD,
    POOLED_WITHDRAW_ID_MIN,
    TRADITIONAL_UNSTAKE_MATURED_SLOT,
    SHMONAD_VALIDATOR_DEACTIVATION_PERIOD
} from "../../src/shmonad/Constants.sol";
import { FixedPointMathLib } from "@solady/utils/FixedPointMathLib.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { IERC4626Custom } from "../../src/shmonad/interfaces/IERC4626Custom.sol";
import { ValidatorStats, Epoch } from "../../src/shmonad/Types.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";

contract StakeTrackerUnstakeFlowsTest is ShMonadBaseTest {
    address public alice;
    address public bob;

    uint256 public constant INITIAL_BALANCE = 1000 ether;
    uint256 public constant POOL_SEED = 200 ether;
    uint256 internal constant AMOUNT_TOLERANCE = 2; // allow for share↔asset rounding dust

    TestShMonad internal testShMonad;

    function setUp() public override {
        alice = makeAddr("alice");
        bob = makeAddr("bob");

        vm.deal(alice, INITIAL_BALANCE);
        vm.deal(bob, INITIAL_BALANCE);

        super.setUp();
        // This suite is built around direct storage shaping, synthetic validator registration, and deterministic
        // crank sequencing. Those assumptions are valid for local harnessed state, but not for inherited fork
        // snapshots where live validator history and upgrade state can dominate the setup cost and behavior.
        if (!useLocalMode) vm.skip(true);

        testShMonad = TestShMonad(payable(address(shMonad)));

        vm.deal(deployer, INITIAL_BALANCE);

        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(TARGET_FLOAT);
        shMonad.setUnstakeFeeCurve(0, 0);
        vm.deal(deployer, POOL_SEED);
        shMonad.deposit{ value: POOL_SEED }(POOL_SEED, deployer);
        vm.stopPrank();

        _advanceEpochAndCrank();
    }


    function test_StakeTracker_deactivateValidator_invalidId_reverts() public {
        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.ValidatorAlreadyDeactivated.selector);
        shMonad.deactivateValidator(999999);
    }

    function test_StakeTracker_deactivateValidator_enforcesDelay() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorDelay");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);

        // Validator should be in the active registry initially
        assertTrue(shMonad.isValidatorActive(valId), "Validator should be in active registry initially");
        assertEq(shMonad.getValidatorCoinbase(valId), validator, "Coinbase should be mapped");

        // Begin deactivation
        shMonad.deactivateValidator(valId);

        // After 4 epochs, validator should still be in the active registry (s_validatorIsActive)
        for (uint256 i = 0; i < SHMONAD_VALIDATOR_DEACTIVATION_PERIOD - 1; i++) {
            _advanceEpochAndCrankValidator(validator);
            // Validator should still be in s_validatorIsActive during the delay
            assertTrue(
                shMonad.isValidatorActive(valId),
                "Validator should remain in active registry during 5-epoch delay"
            );
            assertEq(
                shMonad.getValidatorCoinbase(valId),
                validator,
                "Coinbase mapping should persist during delay"
            );
        }

        // After the 5th epoch, crank should complete the deactivation
        _advanceEpochAndCrankValidator(validator);
        assertFalse(shMonad.isValidatorActive(valId), "Validator should be fully deactivated after 5 epochs");
        assertEq(shMonad.getValidatorIdForCoinbase(validator), 0, "Validator mapping should be cleared");
        assertEq(shMonad.getValidatorCoinbase(valId), address(0), "Coinbase should be cleared");
        vm.stopPrank();
    }

    // --------------------------------------------- //
    //          Fund Category Management Tests       //
    // --------------------------------------------- //

    function test_StakeTracker_depositsFillPoolLiquidityFirst() public {
        vm.startPrank(deployer);
        vm.stopPrank();

        uint256 initialBalance = address(shMonad).balance;
        uint256 initialTarget = shMonad.getTargetLiquidity();
        uint256 initialAssets = shMonad.totalAssets();

        uint256 depositAmount = 150 ether;
        vm.prank(alice);
        shMonad.deposit{ value: depositAmount }(depositAmount, alice);
        // Deposit is payable, so native balance must increase immediately (even on forks).
        assertEq(address(shMonad).balance, initialBalance + depositAmount, "Contract balance should increase by deposit");

        _advanceEpochAndCrank();

        uint256 currentLiq = shMonad.getCurrentLiquidity();
        uint256 targetLiq = shMonad.getTargetLiquidity();
        uint256 currentAssets = shMonad.totalAssets();

        uint256 assetDelta = currentAssets - initialAssets;
        if (useLocalMode) {
            uint256 expectedTargetLiquidityDelta = FixedPointMathLib.mulDiv(depositAmount, TARGET_FLOAT, SCALE);
            assertApproxEqAbs(
                targetLiq,
                initialTarget + expectedTargetLiquidityDelta,
                AMOUNT_TOLERANCE,
                "Target liquidity should match expectation"
            );
        } else {
            assertLe(targetLiq, currentAssets, "Target liquidity should not exceed total assets on fork");
            assertLe(currentLiq, targetLiq, "Current liquidity should not exceed target on fork");
        }
        // On a mainnet fork, a crank can also realize background yield (claimRewards / withdrawal settlement),
        // so totalAssets may increase by more than the deposit amount. In local mode we expect equality.
        if (useLocalMode) {
            assertEq(assetDelta, depositAmount, "Asset delta should equal deposit amount");
        } else {
            assertGe(assetDelta, depositAmount, "Asset delta should be at least the deposit amount on fork");
        }

        // After a crank, forked mainnet state can settle withdrawals / claim rewards which changes native balance.

        _advanceEpochAndCrank();

        uint256 targetAfterCrank = shMonad.getTargetLiquidity();
        uint256 liquidityAfterCrank = shMonad.getCurrentLiquidity();
        uint256 totalAssetsAfterCrank = shMonad.totalAssets();
        if (useLocalMode) {
            assertApproxEqAbs(
                targetAfterCrank,
                targetLiq,
                1e17,
                "Target liquidity should remain relatively unchanged ex interest after crank"
            );
        } else {
            assertLe(targetAfterCrank, totalAssetsAfterCrank, "Target liquidity should not exceed total assets");
        }
        // Local mode converges to target exactly after a crank; forked mainnet may have outstanding
        // liabilities/queues that prevent reaching the target in a single step.
        if (useLocalMode) {
            assertEq(liquidityAfterCrank, targetAfterCrank, "Liquidity should match target after crank");
        } else {
            assertLe(liquidityAfterCrank, targetAfterCrank, "Liquidity should not exceed target after crank on fork");
        }
    }

    function test_StakeTracker_rejectsDuplicateCoinbase() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorDuplicate");
        uint64 valId1 = staking.registerValidator(validator);
        shMonad.addValidator(valId1, validator);

        address validatorAlt = makeAddr("validatorDuplicateAlt");
        uint64 valId2 = staking.registerValidator(validatorAlt);
        vm.expectRevert(ShMonadErrors.ValidatorAlreadyAdded.selector);
        shMonad.addValidator(valId2, validator);
        vm.stopPrank();
    }

    function test_StakeTracker_addValidator_revertsIfNotFullyRemoved() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorNotFullyRemoved");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);
        shMonad.deactivateValidator(valId);

        // Simulate partial cleanup performed by crank without resetting validator epoch to allow guard coverage.
        bytes32 validatorIsActiveSlot = keccak256(abi.encode(uint256(valId), uint256(15)));
        vm.store(address(shMonad), validatorIsActiveSlot, bytes32(uint256(0)));

        bytes32 validatorDataSlot = keccak256(abi.encode(validator, uint256(46)));
        bytes32 validatorDataRaw = vm.load(address(shMonad), validatorDataSlot);
        uint64 storedEpoch = uint64(uint256(validatorDataRaw) & type(uint64).max);
        vm.store(address(shMonad), validatorDataSlot, bytes32(uint256(storedEpoch)));

        bytes32 validatorCoinbaseSlot = keccak256(abi.encode(uint256(valId), uint256(47)));
        vm.store(address(shMonad), validatorCoinbaseSlot, bytes32(uint256(0)));

        bytes32 validatorEpochSlot = keccak256(abi.encode(validator, uint256(37)));
        uint64 epochToKeep = storedEpoch == 0 ? uint64(1) : storedEpoch;
        vm.store(address(shMonad), validatorEpochSlot, bytes32(uint256(epochToKeep)));

        vm.expectRevert(ShMonadErrors.ValidatorNotFullyRemoved.selector);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();
    }

    function test_StakeTracker_storesValidatorCoinbaseMapping() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorMapping");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();

        assertEq(shMonad.getValidatorIdForCoinbase(validator), valId, "should resolve validator id");
        assertEq(shMonad.getValidatorCoinbase(valId), validator, "should resolve coinbase address");

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        uint256 removalEpoch = uint256(testShMonad.exposeInternalEpoch()) + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1;
        _advanceToInternalEpochForValidator(validator, removalEpoch);
        assertEq(shMonad.getValidatorIdForCoinbase(validator), 0, "mapping should clear after deactivate");
    }

    function test_StakeTracker_validatorStatsView() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorStats");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();

        ValidatorStats memory stats = shMonad.getValidatorStats(valId);
        assertTrue(stats.isActive, "validator should report active");
        assertEq(stats.coinbase, validator, "validator coinbase should match");
        uint256 internalEpoch = uint256(testShMonad.exposeInternalEpoch());
        uint256 expectedLastEpoch = internalEpoch == 0 ? 0 : internalEpoch - 1;
        assertEq(stats.lastEpoch, expectedLastEpoch, "last epoch should trail internal epoch by one");

        assertTrue(shMonad.isValidatorActive(valId), "validator should be active via view");

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        uint256 removalEpoch = uint256(testShMonad.exposeInternalEpoch()) + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1;
        _advanceToInternalEpochForValidator(validator, removalEpoch);
        assertFalse(shMonad.isValidatorActive(valId), "validator should deactivate");
    }

    function test_StakeTracker_canReactivateValidator() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorCycle");
        uint64 valId = staking.registerValidator(validator);

        shMonad.addValidator(valId, validator);
        shMonad.deactivateValidator(valId);

        // Should be possible to re-add the same validatorId + coinbase.
        uint256 reactivateEpoch = uint256(testShMonad.exposeInternalEpoch()) + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1;
        _advanceToInternalEpochForValidator(validator, reactivateEpoch);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();

        assertTrue(shMonad.isValidatorActive(valId), "validator should be reactivated");
        assertEq(shMonad.getValidatorCoinbase(valId), validator, "coinbase mapping should restore");
    }

    function test_StakeTracker_reactivateValidator_linksBackIntoCrank() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorRelink");
        uint64 valId = staking.registerValidator(validator);

        shMonad.addValidator(valId, validator);
        shMonad.deactivateValidator(valId);

        uint256 reactivateEpoch = uint256(testShMonad.exposeInternalEpoch()) + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1;
        _advanceToInternalEpochForValidator(validator, reactivateEpoch);

        shMonad.addValidator(valId, validator);
        ValidatorStats memory statsBefore = shMonad.getValidatorStats(valId);
        vm.stopPrank();

        _advanceEpochAndCrankValidator(validator);

        ValidatorStats memory statsAfter = shMonad.getValidatorStats(valId);
        assertEq(
            statsAfter.lastEpoch,
            statsBefore.lastEpoch + 1,
            "validator should advance to next epoch when re-linked"
        );
        assertEq(
            shMonad.getValidatorCoinbase(valId),
            validator,
            "coinbase mapping should persist after relinking"
        );
    }

    function test_StakeTracker_reactivateValidator_clearsAllocationRevenueWindows() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorRevenueReset");
        uint64 valId = staking.registerValidator(validator);

        shMonad.addValidator(valId, validator);
        for (uint256 i; i < EPOCHS_TRACKED; i++) {
            uint120 stakingYield = uint120((i + 1) * 1 ether);
            uint120 nonStakingRevenue = uint120((i + 1) * 2 ether);
            testShMonad.harnessSetValidatorAllocationRevenue(
                valId, int256(i), stakingYield, nonStakingRevenue
            );
        }

        shMonad.deactivateValidator(valId);

        uint256 reactivateEpoch = uint256(testShMonad.exposeInternalEpoch()) + SHMONAD_VALIDATOR_DEACTIVATION_PERIOD + 1;
        _advanceToInternalEpochForValidator(validator, reactivateEpoch);

        shMonad.addValidator(valId, validator);
        vm.stopPrank();

        for (uint256 i; i < EPOCHS_TRACKED; i++) {
            (uint120 stakingYield, uint120 nonStakingRevenue) =
                shMonad.getValidatorAllocationRevenue(valId, int256(i));
            assertEq(stakingYield, 0, "reactivated validator should not inherit staking-yield history");
            assertEq(nonStakingRevenue, 0, "reactivated validator should not inherit non-staking history");
        }
    }

    function test_StakeTracker_withdrawalBoundaryDelayIsRetried() public {
        vm.startPrank(deployer);
        address validator = makeAddr("validatorBoundaryDelay");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();

        _activateValidator(validator, valId);

        uint256 stakeSeed = 100 ether;
        vm.deal(address(shMonad), stakeSeed);
        vm.prank(address(shMonad));
        staking.delegate{ value: stakeSeed }(valId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallOnEpochChange(false);
        testShMonad.harnessSetGlobalStakedAmount(uint128(stakeSeed));

        (uint128 pendingStakingBaseline, uint128 pendingUnstakingBaseline) = testShMonad.exposeGlobalPendingRaw();

        uint128 withdrawAmount = uint128(stakeSeed / 2);
        uint128 desiredNextTarget = uint128(stakeSeed - withdrawAmount);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        uint8 withdrawalId = currentEpoch.withdrawalId;

        vm.prank(address(shMonad));
        staking.undelegate(valId, withdrawAmount, withdrawalId);
        testShMonad.harnessMarkPendingWithdrawal(validator, uint120(withdrawAmount));

        (, uint120 pendingUnstakingCurrent) = testShMonad.exposeValidatorPending(validator, 0);
        assertEq(pendingUnstakingCurrent, uint120(withdrawAmount), "pending unstake queued");

        (uint64 baseEpochExternal,) = staking.getEpoch();
        uint64 epochOffset = staking.INITIAL_INTERNAL_EPOCH();
        uint64 baseEpoch = baseEpochExternal - epochOffset;
        uint64 delayedEpoch = baseEpoch + 2;
        staking.harnessSetWithdrawalEpoch(valId, address(shMonad), withdrawalId, delayedEpoch);

        uint64 internalEpoch = testShMonad.exposeInternalEpoch();

        testShMonad.setInternalEpoch(internalEpoch + 1);
        testShMonad.harnessRollValidatorEpochForwards(validator, desiredNextTarget);

        staking.harnessSyscallOnEpochChange(false);

        testShMonad.setInternalEpoch(internalEpoch + 2);
        testShMonad.harnessRollValidatorEpochForwards(validator, desiredNextTarget);

        vm.recordLogs();
        testShMonad.harnessSettlePastEpochEdges(validator);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 delayedSig =
            keccak256("WithdrawSettlementDelayed(address,uint64,uint64,uint256,uint256,uint8)");
        bool foundDelayed;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == delayedSig) {
                foundDelayed = true;
                break;
            }
        }
        assertTrue(foundDelayed, "delay event emitted");

        Epoch memory epochMinusTwo = testShMonad.exposeValidatorEpochLastLast(validator);
        assertTrue(epochMinusTwo.crankedInBoundaryPeriod, "N-2 epoch tagged for boundary retry");

        (, uint120 pendingAfterDelay) = testShMonad.exposeValidatorPending(validator, -2);
        assertEq(pendingAfterDelay, uint120(withdrawAmount), "pending unstake still queued");

        staking.harnessSetWithdrawalEpoch(valId, address(shMonad), withdrawalId, baseEpoch + 1);
        staking.harnessSyscallOnEpochChange(false);

        testShMonad.setInternalEpoch(internalEpoch + 3);
        testShMonad.harnessRollValidatorEpochForwards(validator, desiredNextTarget);
        testShMonad.harnessSettlePastEpochEdges(validator);

        Epoch memory epochMinusThree = testShMonad.exposeValidatorEpochLastLastLast(validator);
        assertFalse(epochMinusThree.hasWithdrawal, "withdrawal flag cleared after retry");


        (uint128 pendingStakingGlobal, uint128 pendingUnstakingGlobal) = testShMonad.exposeGlobalPendingRaw();
        assertEq(pendingStakingGlobal, pendingStakingBaseline, "global pending staking should remain unchanged");
        assertEq(pendingUnstakingGlobal, pendingUnstakingBaseline, "global pending unstake drained after retry");

        (uint256 remaining,,) = staking.getWithdrawalRequest(valId, address(shMonad), withdrawalId);
        assertEq(remaining, 0, "withdrawal request cleared on precompile");
    }

    function test_StakeTracker_turnoverQueue_liabilityOffsetConsumesNonTurnoverFirst() public {
        testShMonad.harnessSetGlobalCashFlows(20 ether, 20 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 5 ether);
        testShMonad.harnessSetGlobalLiabilities(12 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetWorkingCapital(0, 0);
        testShMonad.harnessSetAtomicCapital(0, 0);

        vm.deal(address(shMonad), 20 ether);

        testShMonad.harnessOffsetLiabilitiesWithDeposits();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(queueToStake, 8 ether, "liability offset should reduce queueToStake by the settled amount");
        assertEq(queueForUnstake, 8 ether, "liability offset should reduce aggregate unstake demand");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            5 ether,
            "liability offset should consume non-turnover before touching turnover"
        );
        assertEq(reservedAmount, 12 ether, "settled liabilities should move into reserves");
    }

    function test_StakeTracker_atomicSettlement_redemptionReserveCoverageReducesUnstakeQueue() public {
        _prepareAtomicShrinkSettlement({
            freedLiquidity: 80 ether,
            queueForUnstake: 100 ether,
            turnoverQueueForUnstake: 30 ether,
            rewardsPayable: 0,
            redemptionsPayable: 80 ether,
            pendingUnstaking: 0,
            reservedAmount: 0
        });

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 80 ether, "freed atomic liquidity should reserve newly backed redemptions");
        assertEq(queueForUnstake, 20 ether, "newly liquid-backed redemptions should leave the unstake queue");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            20 ether,
            "redemption coverage should reduce non-turnover before turnover"
        );
    }

    function test_StakeTracker_atomicSettlement_rewardsReserveCoverageDoesNotReduceUnstakeQueue() public {
        _prepareAtomicShrinkSettlement({
            freedLiquidity: 60 ether,
            queueForUnstake: 80 ether,
            turnoverQueueForUnstake: 20 ether,
            rewardsPayable: 60 ether,
            redemptionsPayable: 0,
            pendingUnstaking: 0,
            reservedAmount: 0
        });

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 60 ether, "freed atomic liquidity should still reserve rewards");
        assertEq(queueForUnstake, 80 ether, "reward reserve coverage must not cancel unstake demand");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 20 ether, "turnover queue should be unchanged");
    }

    function test_StakeTracker_atomicSettlement_pendingUnstakingOffsetsRedemptionReserveNeed() public {
        _prepareAtomicShrinkSettlement({
            freedLiquidity: 100 ether,
            queueForUnstake: 100 ether,
            turnoverQueueForUnstake: 0,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether,
            pendingUnstaking: 60 ether,
            reservedAmount: 0
        });

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 40 ether, "pending unstaking should reduce the atomic reserve deficit");
        assertEq(queueForUnstake, 0, "remaining freed liquidity should net against the residual queue");
        assertEq(queueToStake, 0, "liquidity needed by redemptions or queue netting should not route to staking");
    }

    function test_StakeTracker_atomicSettlement_remainingFreedLiquidityPreservesTurnover() public {
        _prepareAtomicShrinkSettlement({
            freedLiquidity: 50 ether,
            queueForUnstake: 100 ether,
            turnoverQueueForUnstake: 40 ether,
            rewardsPayable: 0,
            redemptionsPayable: 20 ether,
            pendingUnstaking: 0,
            reservedAmount: 0
        });

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 20 ether, "reserve coverage should use freed liquidity first");
        assertEq(queueForUnstake, 50 ether, "freed liquidity should reduce the aggregate unstake queue");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            40 ether,
            "remaining freed liquidity should consume non-turnover before turnover"
        );
    }

    function _prepareAtomicShrinkSettlement(
        uint120 freedLiquidity,
        uint120 queueForUnstake,
        uint120 turnoverQueueForUnstake,
        uint128 rewardsPayable,
        uint128 redemptionsPayable,
        uint120 pendingUnstaking,
        uint128 reservedAmount
    )
        internal
    {
        testShMonad.harnessSetGlobalCashFlows(0, queueForUnstake);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, turnoverQueueForUnstake);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, redemptionsPayable);
        testShMonad.harnessSetGlobalPending(0, pendingUnstaking);
        testShMonad.harnessSetWorkingCapital(0, reservedAmount);
        testShMonad.harnessSetAtomicCapital(freedLiquidity, 0);

        uint256 nativeBalance = uint256(freedLiquidity) + uint256(reservedAmount);
        uint256 currentLiabilities = uint256(rewardsPayable) + uint256(redemptionsPayable);
        if (nativeBalance < currentLiabilities) nativeBalance = currentLiabilities;
        vm.deal(address(shMonad), nativeBalance);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);
    }

    function test_StakeTracker_targetDecreaseBelowUtilizationAppliesRequestedAllocation() public {
        uint128 oldAllocated = 100 ether;
        uint128 oldDistributed = 80 ether;

        vm.deal(address(shMonad), 20 ether);
        testShMonad.harnessSetWorkingCapital(980 ether, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, oldDistributed);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(1_000);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0.05e18);

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint128 allocated, uint128 distributed) = shMonad.getAtomicCapital();
        (uint120 queueForStaking, uint120 queueForUnstaking) = shMonad.getGlobalCashFlows(0);

        assertEq(allocated, 50 ether, "requested allocation should be applied");
        assertEq(distributed, 40 ether, "utilization should scale with allocation");
        assertEq(shMonad.getCurrentLiquidity(), 10 ether, "only proportional available liquidity should remain");
        assertEq(queueForStaking, 10 ether, "released available liquidity should enter the staking queue");
        assertEq(queueForUnstaking, 0, "target decrease should not create an unstaking deficit");
        assertEq(testShMonad.scaledTargetLiquidityPercentage(), 0.05e18, "active target should match the request");
        assertEq(
            testShMonad.exposePendingTargetAtomicLiquidityPercent(),
            FLOAT_PLACEHOLDER,
            "applied target should clear"
        );
    }

    function test_StakeTracker_automaticDriftDownRestoresConfiguredTarget() public {
        vm.deal(address(shMonad), 0);
        testShMonad.harnessSetWorkingCapital(1_000 ether, 0);
        testShMonad.harnessSetAtomicCapital(110 ether, 110 ether);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(1_000);

        assertEq(
            testShMonad.exposePendingTargetAtomicLiquidityPercent(),
            FLOAT_PLACEHOLDER,
            "fixture should enter through automatic rebalancing"
        );

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint128 allocated, uint128 distributed) = shMonad.getAtomicCapital();
        (uint120 queueForStaking, uint120 queueForUnstaking) = shMonad.getGlobalCashFlows(0);
        assertEq(allocated, 100 ether, "automatic rebalance should restore configured allocation");
        assertEq(distributed, 100 ether, "full utilization should scale with the allocation");
        assertEq(queueForStaking, 0, "full utilization should release no cash for staking");
        assertEq(queueForUnstaking, 0, "full utilization should require no validator withdrawal");
        assertEq(testShMonad.scaledTargetLiquidityPercentage(), 0.1e18, "configured target should remain active");
        assertEq(
            testShMonad.exposePendingTargetAtomicLiquidityPercent(),
            FLOAT_PLACEHOLDER,
            "automatic rebalance should complete"
        );
    }

    function test_StakeTracker_zeroTargetRetiresFullyUtilizedPoolAndStopsRefills() public {
        uint128 oldAllocated = 100 ether;

        vm.deal(address(shMonad), 0);
        testShMonad.harnessSetWorkingCapital(1_000 ether, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, oldAllocated);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(1_000);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint128 allocated, uint128 distributed) = shMonad.getAtomicCapital();
        assertEq(allocated, 0, "zero target should retire allocation");
        assertEq(distributed, 0, "fully utilized accounting should retire proportionally");
        assertEq(testShMonad.scaledTargetLiquidityPercentage(), 0, "zero target should become active");
        assertEq(
            testShMonad.exposePendingTargetAtomicLiquidityPercent(),
            FLOAT_PLACEHOLDER,
            "applied target should clear"
        );

        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        (allocated, distributed) = shMonad.getAtomicCapital();
        (uint120 queueForStaking, uint120 queueForUnstaking) = shMonad.getGlobalCashFlows(0);
        assertEq(allocated, 0, "later deposits should not refill a retired pool");
        assertEq(distributed, 0, "later deposits should not recreate utilization");
        assertEq(shMonad.getCurrentLiquidity(), 0, "retired pool should expose no atomic liquidity");
        assertEq(queueForStaking, 10 ether, "later deposits should remain available for staking");
        assertEq(queueForUnstaking, 0, "later deposits should not create an unstaking deficit");
    }

    function test_StakeTracker_zeroTargetPreservesFeeAdjustedOverutilization() public {
        uint128 oldAllocated = 100 ether;
        uint128 rawDistributed = 105 ether;
        uint120 earnedRevenue = 5 ether;

        vm.deal(address(shMonad), 0);
        testShMonad.harnessSetWorkingCapital(1_000 ether, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, rawDistributed);
        testShMonad.harnessSetGlobalRevenue(0, earnedRevenue);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetTargetLiquidityPercentageBps(1_000);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint128 allocated, uint128 distributed) = shMonad.getAtomicCapital();
        (uint120 queueForStaking, uint120 queueForUnstaking) = shMonad.getGlobalCashFlows(0);
        assertEq(allocated, 0, "zero target should retire allocation");
        assertEq(distributed, earnedRevenue, "unallocated fee revenue should remain in raw utilization");
        assertEq(queueForStaking, 0, "fully utilized retirement should not release cash");
        assertEq(queueForUnstaking, 0, "fee-adjusted retirement should not create a deficit");

        testShMonad.harnessCarryOverAtomicUnstakeIntoQueue();

        (, distributed) = shMonad.getAtomicCapital();
        (, queueForUnstaking) = shMonad.getGlobalCashFlows(0);
        assertEq(distributed, 0, "carryover should clear the remaining raw utilization");
        assertEq(queueForUnstaking, earnedRevenue, "carryover should preserve the fee-related obligation");
    }

    // --------------------------------------------- //
    //          Revenue Earmarking Checks            //
    // --------------------------------------------- //

    function test_StakeTracker_pooledWithdrawalSurplusProtectsMatureRedemptionFromAtomicExit() public {
        uint120 expectedPrincipal = 90 ether;
        uint120 surplus = 10 ether;
        uint120 redemption = expectedPrincipal + surplus;
        uint64 valId = _seedPooledSurplusSettlement({
            expectedPrincipal: expectedPrincipal,
            surplus: surplus,
            rewardsPayable: 0,
            redemptionsPayable: redemption,
            queueForUnstake: surplus
        });
        testShMonad.harnessSetUnstakeRequestSlot(
            alice, TRADITIONAL_UNSTAKE_MATURED_SLOT, redemption, shMonad.getInternalEpoch()
        );

        bool settled = testShMonad.harnessHandleCompleteDecreasedAllocation(
            valId, -1, expectedPrincipal + surplus
        );

        (, uint128 reservedAfterSettlement) = shMonad.getWorkingCapital();
        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 allocatedRevenue, uint120 earnedRevenue) = shMonad.getGlobalRevenue(0);
        assertTrue(settled, "pooled withdrawal should settle");
        assertEq(reservedAfterSettlement, redemption, "the full receipt should cover the mature redemption");
        assertEq(queueToStake, 0, "surplus needed by the mature redemption must not be restaked");
        assertEq(queueForUnstake, 0, "newly backed redemption demand should leave the unstake queue");
        assertEq(earnedRevenue, surplus, "surplus ownership should remain pooled revenue");
        assertEq(allocatedRevenue, surplus, "reserved surplus revenue should be marked unavailable");
        assertEq(shMonad.getCurrentLiquidity(), 0, "reserved surplus must not appear as atomic liquidity");

        uint256 maxWithdraw = shMonad.maxWithdraw(deployer);
        assertEq(maxWithdraw, 0, "a newer atomic exiter should not consume reserved MON");
        vm.expectRevert(
            abi.encodeWithSelector(IERC4626Custom.ERC4626ExceededMaxWithdraw.selector, deployer, surplus, maxWithdraw)
        );
        vm.prank(deployer);
        shMonad.withdraw(surplus, deployer, deployer);

        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        shMonad.completeUnstake();
        assertEq(alice.balance - aliceBalanceBefore, redemption, "the mature redemption should complete in full");
    }

    function test_StakeTracker_pooledWithdrawalSurplusRoutesOnlyUnreservedRemainderToStake() public {
        uint120 expectedPrincipal = 90 ether;
        uint120 surplus = 10 ether;
        uint120 redemption = 95 ether;
        uint120 surplusUsedByReserves = redemption - expectedPrincipal;
        uint64 valId = _seedPooledSurplusSettlement({
            expectedPrincipal: expectedPrincipal,
            surplus: surplus,
            rewardsPayable: 0,
            redemptionsPayable: redemption,
            queueForUnstake: surplusUsedByReserves
        });

        testShMonad.harnessHandleCompleteDecreasedAllocation(valId, -1, expectedPrincipal + surplus);

        (, uint128 reservedAfterSettlement) = shMonad.getWorkingCapital();
        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 allocatedRevenue, uint120 earnedRevenue) = shMonad.getGlobalRevenue(0);
        assertEq(reservedAfterSettlement, redemption, "reserves should stop at current liabilities");
        assertEq(queueToStake, surplus - surplusUsedByReserves, "only unreserved surplus should remain stakeable");
        assertEq(queueForUnstake, 0, "only redemption demand newly backed by reserves should be retired");
        assertEq(earnedRevenue, surplus, "the full surplus should remain pooled revenue");
        assertEq(allocatedRevenue, surplusUsedByReserves, "only reserve-consumed revenue should be earmarked");
        assertEq(
            shMonad.getCurrentLiquidity(),
            surplus - surplusUsedByReserves,
            "unreserved revenue may continue to settle atomic utilization"
        );
    }

    function test_StakeTracker_pooledWithdrawalSurplusPreservesTurnoverAndAllocationSnapshot() public {
        uint120 expectedPrincipal = 90 ether;
        uint120 surplus = 10 ether;
        uint120 turnover = 7 ether;
        uint120 currentNonTurnover = 4 ether;
        uint120 snapshotQueueForUnstake = 23 ether;
        uint120 snapshotTurnover = 3 ether;
        uint64 valId = _seedPooledSurplusSettlement({
            expectedPrincipal: expectedPrincipal,
            surplus: surplus,
            rewardsPayable: 0,
            redemptionsPayable: expectedPrincipal + surplus,
            queueForUnstake: currentNonTurnover + turnover
        });
        testShMonad.harnessSetTurnoverQueueForUnstake(0, turnover);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, snapshotQueueForUnstake);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, snapshotTurnover);

        testShMonad.harnessHandleCompleteDecreasedAllocation(valId, -1, expectedPrincipal + surplus);

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 snapshotQueueAfterSettlement) = shMonad.getGlobalCashFlows(-1);
        assertEq(currentQueueForUnstake, turnover, "new backing should retire only current non-turnover demand");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), turnover, "current turnover demand should remain unchanged");
        assertEq(snapshotQueueAfterSettlement, snapshotQueueForUnstake, "the allocation snapshot should not change");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(-1), snapshotTurnover, "snapshotted turnover demand should not change"
        );
    }

    function _seedPooledSurplusSettlement(
        uint120 expectedPrincipal,
        uint120 surplus,
        uint128 rewardsPayable,
        uint128 redemptionsPayable,
        uint120 queueForUnstake
    )
        internal
        returns (uint64 valId)
    {
        valId = 900;
        vm.deal(address(shMonad), uint256(expectedPrincipal) + uint256(surplus));
        testShMonad.harnessSetWorkingCapital(uint128(1_000 ether + uint256(expectedPrincipal)), 0);
        // A fully utilized raw allocation makes unallocated revenue visible as atomic liquidity before earmarking.
        testShMonad.harnessSetAtomicCapital(surplus, surplus);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, redemptionsPayable);
        testShMonad.harnessSetGlobalCashFlows(0, queueForUnstake);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalPending(0, expectedPrincipal);
        testShMonad.harnessSetValidatorPending(valId, -1, 0, expectedPrincipal);
    }

    function test_StakeTracker_reservedRevenueCannotBeReusedForAtomicWithdrawals() public {
        uint120 amount = 10 ether;

        vm.prank(bob);
        shMonad.deposit{ value: 100 ether }(100 ether, bob);

        _seedReserveOffsetState({
            nativeBalance: amount,
            earnedRevenue: amount,
            reserveFillAmount: amount,
            queueToStake: amount,
            queueForUnstake: amount
        });
        testShMonad.harnessSetUnstakeRequestSlot(
            alice, TRADITIONAL_UNSTAKE_MATURED_SLOT, amount, shMonad.getInternalEpoch()
        );

        testShMonad.harnessOffsetLiabilitiesWithDeposits();

        (, uint128 reservedAfterOffset) = shMonad.getWorkingCapital();
        (uint120 queueToStakeAfterOffset, uint120 queueForUnstakeAfterOffset) = shMonad.getGlobalCashFlows(0);
        (uint120 allocatedRevenueAfterOffset,) = shMonad.getGlobalRevenue(0);
        assertEq(reservedAfterOffset, amount, "revenue should be reserved for the delayed redemption");
        assertEq(queueToStakeAfterOffset, 0, "stake queue should be consumed by the reserve fill");
        assertEq(queueForUnstakeAfterOffset, 0, "unstake queue should be consumed by the reserve fill");
        assertEq(allocatedRevenueAfterOffset, amount, "reserved revenue should be marked unavailable");

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();
        testShMonad.harnessCarryOverAtomicUnstakeIntoQueue();

        (, uint128 distributedAfterCarry) = shMonad.getAtomicCapital();
        (, uint120 queueForUnstakeAfterCarry) = shMonad.getGlobalCashFlows(0);
        assertEq(distributedAfterCarry, amount, "reserved revenue should not reduce atomic utilization");
        assertEq(queueForUnstakeAfterCarry, 0, "reserved revenue should not queue another validator withdrawal");
        assertEq(shMonad.getCurrentLiquidity(), 0, "reserved revenue should not appear as atomic liquidity");

        uint256 maxWithdraw = shMonad.maxWithdraw(bob);
        assertEq(maxWithdraw, 0, "the non-claimant should have no withdrawable liquidity");
        vm.expectRevert(
            abi.encodeWithSelector(IERC4626Custom.ERC4626ExceededMaxWithdraw.selector, bob, amount, maxWithdraw)
        );
        vm.prank(bob);
        shMonad.withdraw(amount, bob, bob);

        uint256 aliceBalanceBefore = alice.balance;
        vm.prank(alice);
        shMonad.completeUnstake();
        assertEq(alice.balance - aliceBalanceBefore, amount, "reserved MON should remain payable to the claimant");
    }

    function test_StakeTracker_reserveFillMarksOnlyConsumedRevenueUnavailable() public {
        uint120 earnedRevenue = 10 ether;
        uint120 reserveFillAmount = 4 ether;

        _seedReserveOffsetState({
            nativeBalance: earnedRevenue,
            earnedRevenue: earnedRevenue,
            reserveFillAmount: reserveFillAmount,
            queueToStake: reserveFillAmount,
            queueForUnstake: reserveFillAmount
        });

        testShMonad.harnessOffsetLiabilitiesWithDeposits();

        (uint120 allocatedRevenueAfterOffset,) = shMonad.getGlobalRevenue(0);
        assertEq(
            allocatedRevenueAfterOffset,
            reserveFillAmount,
            "only revenue actually consumed by reserves should be marked unavailable"
        );

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();
        testShMonad.harnessCarryOverAtomicUnstakeIntoQueue();

        (, uint128 distributedAfterCarry) = shMonad.getAtomicCapital();
        (, uint120 queueForUnstakeAfterCarry) = shMonad.getGlobalCashFlows(0);
        uint120 remainingRevenue = earnedRevenue - reserveFillAmount;

        assertEq(distributedAfterCarry, 10 ether - remainingRevenue, "unreserved revenue can still settle utilization");
        assertEq(queueForUnstakeAfterCarry, remainingRevenue, "unreserved revenue should carry into the unstake queue");
    }

    function test_StakeTracker_atomicReserveFillMarksRevenueUnavailable() public {
        uint128 oldAllocated = 100 ether;
        uint128 oldDistributed = 60 ether;
        uint120 earnedRevenue = 10 ether;
        uint120 reserveFillAmount = 25 ether;

        vm.deal(address(shMonad), uint256(oldAllocated) - uint256(oldDistributed) + earnedRevenue);
        testShMonad.harnessSetWorkingCapital(200 ether, 0);
        testShMonad.harnessSetAtomicCapital(oldAllocated, oldDistributed);
        testShMonad.harnessSetGlobalRevenue(0, earnedRevenue);
        testShMonad.harnessSetGlobalCashFlows(0, reserveFillAmount);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, reserveFillAmount);
        testShMonad.harnessSetGlobalPending(0, 0);

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);

        testShMonad.harnessSettleGlobalNetMONAgainstAtomicUnstaking();

        (uint120 allocatedRevenueAfterSettle,) = shMonad.getGlobalRevenue(0);
        (, uint128 reservedAfterSettle) = shMonad.getWorkingCapital();
        (uint128 allocatedAfterSettle, uint128 distributedAfterSettle) = shMonad.getAtomicCapital();
        (uint120 queueToStakeAfterSettle, uint120 queueForUnstakeAfterSettle) = shMonad.getGlobalCashFlows(0);

        assertEq(allocatedRevenueAfterSettle, earnedRevenue, "reserve-filled revenue should be marked unavailable");
        assertEq(reservedAfterSettle, reserveFillAmount, "freed liquidity should fill redemption reserves");
        assertEq(queueToStakeAfterSettle, 25 ether, "only net released liquidity should be available for staking");
        assertEq(queueForUnstakeAfterSettle, 0, "newly backed redemptions should leave the unstake queue");
        assertEq(allocatedAfterSettle, 0, "requested zero target should retire the allocation");
        assertEq(distributedAfterSettle, earnedRevenue, "raw utilization should retain earmarked revenue");
        assertEq(shMonad.getCurrentLiquidity(), 0, "retired pool should expose no atomic liquidity");

        testShMonad.harnessCarryOverAtomicUnstakeIntoQueue();

        (, uint128 distributedAfterCarry) = shMonad.getAtomicCapital();
        (, uint120 queueForUnstakeAfterCarry) = shMonad.getGlobalCashFlows(0);

        assertEq(distributedAfterCarry, distributedAfterSettle, "carryover should not reuse reserve-filled revenue");
        assertEq(queueForUnstakeAfterCarry, 0, "carryover should not queue another validator withdrawal");
    }

    function _seedReserveOffsetState(
        uint120 nativeBalance,
        uint120 earnedRevenue,
        uint120 reserveFillAmount,
        uint120 queueToStake,
        uint120 queueForUnstake
    )
        internal
    {
        vm.deal(address(shMonad), nativeBalance);
        uint128 stakedAmount = uint128(500 ether + uint256(reserveFillAmount) - nativeBalance);
        testShMonad.harnessSetWorkingCapital(stakedAmount, 0);
        testShMonad.harnessSetAtomicCapital(10 ether, 10 ether);
        testShMonad.harnessSetGlobalLiabilities(0, reserveFillAmount);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalRevenue(0, earnedRevenue);
        testShMonad.harnessSetGlobalCashFlows(queueToStake, queueForUnstake);
    }

    function test_StakeTracker_turnoverQueue_nettingPreservesTurnoverFirst() public {
        testShMonad.harnessSetGlobalCashFlows(4 ether, 12 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 7 ether);
        testShMonad.harnessSetWorkingCapital(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);

        vm.deal(address(shMonad), 4 ether);

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, 0, "netting should fully consume the staking queue");
        assertEq(queueForUnstake, 8 ether, "netting should leave only the residual unstake queue");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            7 ether,
            "netting should preserve turnover while non-turnover can absorb the offset"
        );
    }

    function test_StakeTracker_excessQueueOffset_carriesLiquidCapacityNettingForward() public {
        testShMonad.harnessSetGlobalCashFlows(4 ether, 12 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 1 ether, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 7 ether);
        testShMonad.harnessSetWorkingCapital(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetAtomicCapital(0, 0);

        vm.deal(address(shMonad), 4 ether);

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 0, "capacity-only netting should not increase reserves");
        assertEq(queueToStake, 0, "current stake queue should still be netted out");
        assertEq(queueForUnstake, 8 ether, "unstake queue should be reduced by the net amount");
        assertEq(nextQueueToStake, 5 ether, "liquid stake queue reduction should carry forward explicitly");
    }

    function test_StakeTracker_excessQueueOffset_carriesOnlyLiquidStakeQueueReduction() public {
        testShMonad.harnessSetGlobalCashFlows(80 ether, 100 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 2 ether, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetWorkingCapital(30 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 0);
        testShMonad.harnessSetAtomicCapital(0, 0);

        vm.deal(address(shMonad), 60 ether);

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 0, "no reserve deficit should mean no reserve increase");
        assertEq(queueToStake, 10 ether, "capacity netting should reduce the current stake queue");
        assertEq(queueForUnstake, 30 ether, "unstake queue should reduce by the capacity offset");
        assertEq(nextQueueToStake, 52 ether, "only liquid stake queue reduction should carry forward");
    }

    function test_StakeTracker_excessQueueOffset_netsAtomicDemandAndRollsRedemptionDust() public {
        testShMonad.harnessSetGlobalCashFlows(1000 ether, 1000 ether + 1);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetWorkingCapital(1000 ether + 1, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, 1);
        testShMonad.harnessSetAtomicCapital(0, 0);
        testShMonad.harnessSetActiveValidatorCount(1);
        vm.deal(address(shMonad), 0);

        // Mirror global-crank ordering after atomic demand and a tiny redemption enter the aggregate unstake queue.
        vm.recordLogs();
        testShMonad.harnessOffsetExcessQueueCapacityWithNet();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 reservesIncreasedEvent = keccak256("ReservesIncreasedByExcessQueueCapacity(uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(shMonad)) {
                assertNotEq(
                    logs[i].topics[0],
                    reservesIncreasedEvent,
                    "zero reserve increase should not emit a reserve-increase event"
                );
            }
        }

        testShMonad.harnessClampQueuesToCapacityOrRoll();
        testShMonad.harnessRollDustNonTurnoverUnstakeQueue();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 0, "the uncovered redemption should not gain fictitious backing");
        assertEq(queueToStake, 0, "opposing unfunded stake demand should be fully netted");
        assertEq(queueForUnstake, 0, "redemption dust should not execute in the current allocation");
        assertEq(nextQueueToStake, 0, "unfunded stake demand should not be carried forward");
        assertEq(nextQueueForUnstake, 1, "the uncovered redemption should roll forward");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "no turnover should be introduced");
    }

    function test_StakeTracker_excessQueueOffset_preservesUncoveredRedemptionFloor() public {
        _seedExcessQueueOffsetState({
            queueToStake: 50 ether,
            queueForUnstake: 100 ether,
            turnoverQueueForUnstake: 0,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether
        });

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 30 ether, "available MON should still move into reserves");
        assertEq(queueToStake, 20 ether, "pool demand above uncovered redemptions should be netted");
        assertEq(queueForUnstake, 70 ether, "uncovered redemption demand should stay queued");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "no turnover should be introduced");
    }

    function test_StakeTracker_excessQueueOffset_consumesTurnoverWithoutBreachingRedemptionFloor() public {
        _seedExcessQueueOffsetState({
            queueToStake: 50 ether,
            queueForUnstake: 100 ether,
            turnoverQueueForUnstake: 30 ether,
            rewardsPayable: 0,
            redemptionsPayable: 100 ether
        });
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 nextQueueToStake,) = shMonad.getGlobalCashFlows(1);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 30 ether, "reserve fill should use liquid MON");
        assertEq(queueToStake, 20 ether, "protected redemption demand should limit the offset");
        assertEq(queueForUnstake, 70 ether, "uncovered redemption demand should remain queued");
        assertEq(nextQueueToStake, 0, "unbacked stake queue reduction should not carry forward");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "available turnover should be consumed");
    }

    function test_StakeTracker_excessQueueOffset_rewardReserveFillDoesNotCancelRedemptionDemand() public {
        _seedExcessQueueOffsetState({
            queueToStake: 50 ether,
            queueForUnstake: 70 ether,
            turnoverQueueForUnstake: 0,
            rewardsPayable: 30 ether,
            redemptionsPayable: 70 ether
        });

        testShMonad.harnessOffsetExcessQueueCapacityWithNet();

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();

        assertEq(reservedAmount, 30 ether, "reserve fill should first cover senior rewards");
        assertEq(queueToStake, 50 ether, "reward backing should not apply queue netting");
        assertEq(queueForUnstake, 70 ether, "redemption-backed queue should stay live");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "turnover queue should remain empty");
    }

    function test_StakeTracker_dustNonTurnoverUnstakeQueue_rollsForward() public {
        uint120 dust = uint120(DUST_THRESHOLD);

        testShMonad.harnessSetGlobalCashFlows(0, dust);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 2);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        testShMonad.harnessRollDustNonTurnoverUnstakeQueue();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentQueueForUnstake, 0, "dust should leave the current allocation queue");
        assertEq(uint256(nextQueueForUnstake), uint256(dust) + 2, "dust should be carried into the next epoch");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "non-turnover dust should not create turnover");
    }

    function test_StakeTracker_nonTurnoverUnstakeQueueAboveDust_staysCurrent() public {
        uint120 amount = uint120(DUST_THRESHOLD + 1);

        testShMonad.harnessSetGlobalCashFlows(0, amount);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        testShMonad.harnessRollDustNonTurnoverUnstakeQueue();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentQueueForUnstake, amount, "allocatable non-turnover queue should stay current");
        assertEq(nextQueueForUnstake, 0, "allocatable non-turnover queue should not roll");
    }

    function test_StakeTracker_dustNonTurnoverUnstakeQueue_preservesTurnover() public {
        uint120 dust = uint120(DUST_THRESHOLD);
        uint120 turnover = 3 ether;
        uint120 aggregateQueue = uint120(uint256(turnover) + dust);

        testShMonad.harnessSetGlobalCashFlows(0, aggregateQueue);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, turnover);

        testShMonad.harnessRollDustNonTurnoverUnstakeQueue();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentQueueForUnstake, turnover, "only non-turnover dust should roll");
        assertEq(nextQueueForUnstake, dust, "rolled dust should stay non-turnover");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), turnover, "turnover queue should remain current");
        assertEq(shMonad.getTurnoverQueueForUnstake(1), 0, "rolled non-turnover dust should not become turnover");
    }

    function test_StakeTracker_pooledWithdrawalRoundsUpNativeDustRemainder() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 1 ether;
        uint120 dustRemainder = uint120(DUST_THRESHOLD - 1);
        uint128 requestedWithdrawal = uint128(uint256(activeStake) - dustRemainder);
        uint128 rawNextTarget = uint128(uint256(activeStake) + pendingDeposit - requestedWithdrawal);

        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("pooledNativeDustRemainder", activeStake, pendingDeposit);
        (, uint120 globalPendingUnstakingBefore) = shMonad.getGlobalPending();

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(valId, activeStake, rawNextTarget, requestedWithdrawal, true, 0, 0);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        (, uint120 globalPendingUnstakingAfter) = shMonad.getGlobalPending();
        (uint256 nativeWithdrawal,,) = staking.getWithdrawalRequest(valId, address(shMonad), currentEpoch.withdrawalId);

        assertEq(nextTargetAfterApply, pendingDeposit, "target should remove the native-rounded dust remainder");
        assertEq(netAmountAfterApply, activeStake, "pooled pending unstake should match native rounded withdrawal");
        assertTrue(currentEpoch.hasWithdrawal, "current epoch should track the pooled withdrawal");
        assertEq(pendingUnstaking, activeStake, "validator pending unstake should include rounded dust");
        assertEq(
            uint256(globalPendingUnstakingAfter) - globalPendingUnstakingBefore,
            activeStake,
            "global pending unstake should include rounded dust"
        );
        assertEq(nativeWithdrawal, activeStake, "precompile withdrawal should match ShMonad accounting");
    }

    function test_StakeTracker_pooledWithdrawalAtDustThresholdStaysExact() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 1 ether;
        uint128 requestedWithdrawal = uint128(uint256(activeStake) - DUST_THRESHOLD);
        uint128 rawNextTarget = uint128(uint256(activeStake) + pendingDeposit - requestedWithdrawal);

        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("pooledNativeDustThreshold", activeStake, pendingDeposit);
        (, uint120 globalPendingUnstakingBefore) = shMonad.getGlobalPending();

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(valId, activeStake, rawNextTarget, requestedWithdrawal, true, 0, 0);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        (, uint120 globalPendingUnstakingAfter) = shMonad.getGlobalPending();
        (uint256 nativeWithdrawal,,) = staking.getWithdrawalRequest(valId, address(shMonad), currentEpoch.withdrawalId);

        assertEq(nextTargetAfterApply, rawNextTarget, "target should keep the dust-threshold remainder");
        assertEq(netAmountAfterApply, requestedWithdrawal, "withdrawal should stay exact at the threshold");
        assertTrue(currentEpoch.hasWithdrawal, "current epoch should track the pooled withdrawal");
        assertEq(pendingUnstaking, requestedWithdrawal, "validator pending unstake should stay exact");
        assertEq(
            uint256(globalPendingUnstakingAfter) - globalPendingUnstakingBefore,
            requestedWithdrawal,
            "global pending unstake should stay exact"
        );
        assertEq(nativeWithdrawal, requestedWithdrawal, "precompile withdrawal should stay exact at the threshold");
    }

    function test_StakeTracker_failedInactiveValidatorCrankPreservesQueuesAndTarget() public {
        uint120 targetStake = 100 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("failedInactiveValidatorCrank", targetStake, 0);

        testShMonad.harnessSetValidatorFlags(valId, false, false, false);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);
        testShMonad.harnessSetWorkingCapitalLast(targetStake, 0);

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
        // ShMonad sees a zero amount as free, but the native mock still rejects reuse of the occupied request.
        staking.harnessUpsertWithdrawals(withdrawalSeeds);

        vm.recordLogs();
        testShMonad.harnessCrankValidator(valId);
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
                assertEq(loggedValId, valId, "failure should identify the validator");
                assertEq(restoredTarget, targetStake, "failure should report the restored target");
                assertEq(remainingNetAmount, 0, "failure should consume the forced physical withdrawal");
                sawFailedUnstake = true;
                break;
            }
        }
        assertTrue(sawFailedUnstake, "native undelegation failure should be observed");

        (uint256 nativeActiveStake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        (uint256 nativeWithdrawal,,) =
            staking.getWithdrawalRequest(valId, address(shMonad), POOLED_WITHDRAW_ID_MIN);
        assertEq(nativeActiveStake, targetStake, "failed undelegation should leave native stake unchanged");
        assertEq(nativeWithdrawal, 0, "failed undelegation should not create a native withdrawal");

        (,,, uint128 currentTargetStake) = shMonad.getValidatorEpochs(valId);
        (,, uint120 currentPendingStaking, uint120 currentPendingUnstaking) =
            shMonad.getValidatorPendingEscrow(valId);
        (uint120 globalPendingStaking, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();
        assertEq(currentTargetStake, targetStake, "failed forced exit should restore the validator target");
        assertEq(currentPendingStaking, 0, "failed forced exit should not create pending stake");
        assertEq(currentPendingUnstaking, 0, "failed forced exit should not create pending unstake");
        assertEq(globalPendingStaking, 0, "failed forced exit should not change global pending stake");
        assertEq(globalPendingUnstaking, 0, "failed forced exit should not change global pending unstake");

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        assertEq(queueToStake, 0, "protocol-only forced exit failure should not create stake demand");
        assertEq(queueForUnstake, 0, "protocol-only forced exit failure should not create unstake demand");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "protocol-only failure should not create turnover");

        (, uint64 storedValId,, bool isActive,,, address storedCoinbase) = shMonad.getValidatorData(valId);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        assertEq(storedValId, valId, "failed forced exit should keep the validator registered");
        assertEq(storedCoinbase, validator, "failed forced exit should preserve the validator coinbase");
        assertFalse(isActive, "failed forced exit should keep the validator inactive");
        assertFalse(currentEpoch.wasCranked, "restored target should remain retryable next epoch");
    }

    function test_StakeTracker_successfulMinimumDepositExitCarriesCanceledGrossStakeAllocation() public {
        uint120 activeStake = 2 ether;
        uint128 netWithdrawal = 1.5 ether;
        uint256 grossStakeAllocation = 0.4 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("successfulForcedExitCarryover", activeStake, 0);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activeStake,
                activeStake - netWithdrawal,
                netWithdrawal,
                true,
                grossStakeAllocation,
                0
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);

        assertEq(queueToStake, grossStakeAllocation, "minimum-deposit exit should carry canceled stake allocation");
        assertEq(queueForUnstake, 0, "successful forced exit should satisfy the original withdrawal demand");
        assertEq(nextTargetAfterApply, 0, "successful forced exit should remove all active pooled stake");
        assertEq(netAmountAfterApply, activeStake, "successful forced exit should record the full physical withdrawal");
        assertEq(pendingUnstaking, activeStake, "successful forced exit should track the pending native withdrawal");
    }

    function test_StakeTracker_successfulCapacityLimitedForcedExitRequeuesUnavailableTail() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 50 ether;
        uint128 requestedWithdrawal = 149.5 ether;
        uint120 requestedTurnover = 60 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("successfulCapacityLimitedForcedExit", activeStake, pendingDeposit);

        uint128 targetStake = uint128(uint256(activeStake) + pendingDeposit);
        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 1 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 1 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -2, 0, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 0, 0);
        testShMonad.harnessSetAllocationTotals(-1, targetStake, targetStake, targetStake, 1 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 0, uint120(requestedWithdrawal));
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, requestedTurnover);
        testShMonad.harnessSetWorkingCapitalLast(targetStake, 0);
        testShMonad.harnessSetGlobalPendingLast(pendingDeposit, 0);
        testShMonad.harnessSetIsolatedTotalsLast(0, 0);

        // Non-turnover demand consumes 89.5 MON before this zero-signal validator receives 60 MON of turnover.
        (
            uint128 computedTarget,
            uint128 computedNet,
            bool computedIsWithdrawal,
            uint256 stakeAllocationIncrease,,
            uint256 computedTurnover
        ) = testShMonad.harnessComputeStakeDelta(valId, activeStake);
        assertEq(computedTarget, 0.5 ether, "computed target should trigger an active minimum-deposit exit");
        assertEq(computedNet, requestedWithdrawal, "computed withdrawal should include both demand classes");
        assertTrue(computedIsWithdrawal, "computed allocation should withdraw");
        assertEq(stakeAllocationIncrease, 0, "withdrawal-only round should not allocate stake");
        assertEq(computedTurnover, requestedTurnover, "computed withdrawal should preserve the turnover slice");

        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activeStake,
                computedTarget,
                computedNet,
                computedIsWithdrawal,
                stakeAllocationIncrease,
                computedTurnover
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        uint120 unavailableWithdrawal = uint120(computedNet - activeStake);

        assertEq(queueToStake, 0, "successful forced exit should not create stake demand");
        assertEq(queueForUnstake, unavailableWithdrawal, "only unavailable withdrawal demand should remain queued");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            unavailableWithdrawal,
            "unavailable turnover tail should preserve its routing label"
        );
        assertEq(nextTargetAfterApply, pendingDeposit, "successful forced exit should retain pending pooled stake");
        assertEq(netAmountAfterApply, activeStake, "successful forced exit should use local unstakable capacity");
        assertEq(pendingUnstaking, activeStake, "successful forced exit should track the initiated withdrawal");
    }

    function test_StakeTracker_successfulMixedForcedExitRequeuesGrossInstructions() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 50 ether;
        uint256 grossStakeAllocation = 0.4 ether;
        uint128 netWithdrawal = 149.5 ether;
        uint256 grossWithdrawalAllocation = grossStakeAllocation + netWithdrawal;
        uint256 grossTurnoverAllocation = 60 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("successfulMixedForcedExit", activeStake, pendingDeposit);

        uint128 targetStake = uint128(uint256(activeStake) + pendingDeposit);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activeStake,
                targetStake - netWithdrawal,
                netWithdrawal,
                true,
                grossStakeAllocation,
                grossTurnoverAllocation
            );

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        uint256 unfulfilledWithdrawal = grossWithdrawalAllocation - activeStake;

        assertEq(queueToStake, grossStakeAllocation, "forced exit should restore the gross stake allocation");
        assertEq(queueForUnstake, unfulfilledWithdrawal, "forced exit should requeue the gross withdrawal tail");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            unfulfilledWithdrawal,
            "unfulfilled turnover should preserve its routing label"
        );
        assertEq(nextTargetAfterApply, pendingDeposit, "forced exit should retain pending pooled stake");
        assertEq(netAmountAfterApply, activeStake, "forced exit should use pooled unstakable capacity");
        assertEq(pendingUnstaking, activeStake, "forced exit should track the initiated native withdrawal");
    }

    function test_StakeTracker_successfulStakeWinningForcedExitReconcilesGrossQueues() public {
        uint120 activeStake = 0.5 ether;
        uint120 pendingDeposit = 0.3 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("successfulStakeWinningForcedExit", activeStake, pendingDeposit);
        _configureStakeWinningForcedExitRound(valId, activeStake, pendingDeposit);
        _assertStakeWinningForcedExitDelta(valId, activeStake);

        testShMonad.harnessCrankValidator(valId);

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);

        assertEq(queueToStake, 0.9 ether, "forced exit should restore the gross stake allocation");
        assertEq(queueForUnstake, 0.3 ether, "forced exit should requeue the unfulfilled gross withdrawal");
        assertEq(
            uint256(queueForUnstake) + pendingUnstaking,
            0.8 ether,
            "pending and requeued withdrawals should preserve the gross allocation"
        );
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            0.3 ether,
            "non-turnover-first fulfillment should leave the gross turnover allocation queued"
        );
        assertEq(pendingUnstaking, activeStake, "forced exit should withdraw all active pooled stake");
        assertEq(currentEpoch.targetStakeAmount, pendingDeposit, "pending stake should remain in the validator target");
    }

    function test_StakeTracker_failedStakeWinningForcedExitRestoresGrossQueues() public {
        uint120 activeStake = 0.5 ether;
        uint120 pendingDeposit = 0.3 ether;
        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("failedStakeWinningForcedExit", activeStake, pendingDeposit);
        _configureStakeWinningForcedExitRound(valId, activeStake, pendingDeposit);

        // Occupy the pooled withdrawal ID so the native forced exit fails after the stake-winning delta is computed.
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
        staking.harnessUpsertWithdrawals(withdrawalSeeds);
        _assertStakeWinningForcedExitDelta(valId, activeStake);

        testShMonad.harnessCrankValidator(valId);

        (uint120 queueToStake, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);

        assertEq(queueToStake, 0.9 ether, "failed exit should restore the gross stake allocation");
        assertEq(queueForUnstake, 0.8 ether, "failed exit should restore the gross withdrawal allocation");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            0.3 ether,
            "failed exit should restore the gross turnover allocation"
        );
        assertEq(pendingUnstaking, 0, "failed exit should not create a pending withdrawal");
        assertEq(currentEpoch.targetStakeAmount, 0.8 ether, "failed exit should restore the original validator target");
    }

    function test_StakeTracker_failedPooledDustRoundedWithdrawalRequeuesAdjustedAmount() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 1 ether;
        uint120 dustRemainder = uint120(DUST_THRESHOLD - 1);
        uint128 requestedWithdrawal = uint128(uint256(activeStake) - dustRemainder);
        uint128 targetStake = uint128(uint256(activeStake) + pendingDeposit);
        uint128 rawNextTarget = targetStake - requestedWithdrawal;
        address validator = makeAddr("failedPooledNativeDustRemainder");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, targetStake);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(
                valId,
                activeStake,
                rawNextTarget,
                requestedWithdrawal,
                true,
                0,
                0
            );

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();

        assertEq(nextTargetAfterApply, targetStake, "failed rounded withdrawal should restore the full pooled target");
        assertEq(netAmountAfterApply, 0, "failed rounded withdrawal should consume the attempted decrease");
        assertEq(queueForUnstake, activeStake, "ordinary failure should requeue the native-rounded pooled amount");
        assertEq(globalPendingUnstaking, 0, "failed native call should not create pending unstake");
    }

    function test_StakeTracker_pooledDustRoundedWithdrawalSweepsIsolatedNativeDust() public {
        uint120 activeStake = 100 ether;
        uint120 pendingDeposit = 1 ether;
        uint120 pooledDustRemainder = uint120(DUST_THRESHOLD - 1);
        uint120 isolatedDust = 1;
        uint128 requestedWithdrawal = uint128(uint256(activeStake) - pooledDustRemainder);
        uint128 rawNextTarget = uint128(uint256(activeStake) + pendingDeposit - requestedWithdrawal);

        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("pooledAndIsolatedNativeDust", activeStake, pendingDeposit, isolatedDust);
        (, uint120 globalPendingUnstakingBefore) = shMonad.getGlobalPending();

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(valId, activeStake, rawNextTarget, requestedWithdrawal, true, 0, 0);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        (, uint120 globalPendingUnstakingAfter) = shMonad.getGlobalPending();
        (uint256 nativeWithdrawal,,) = staking.getWithdrawalRequest(valId, address(shMonad), currentEpoch.withdrawalId);
        (uint120 isolatedActive,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);
        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(nextTargetAfterApply, pendingDeposit, "pooled target should remove the rounded pooled dust only");
        assertEq(netAmountAfterApply, activeStake, "pooled net amount should stay pooled-only");
        assertEq(pendingUnstaking, uint256(activeStake) + isolatedDust, "pooled pending should match native withdrawal");
        assertEq(
            uint256(globalPendingUnstakingAfter) - globalPendingUnstakingBefore,
            uint256(activeStake) + isolatedDust,
            "global pending should include swept isolated dust"
        );
        assertEq(nativeWithdrawal, uint256(activeStake) + isolatedDust, "native withdrawal should sweep isolated dust");
        assertEq(isolatedActive, 0, "isolated active dust should be debited");
        assertEq(isolatedTotalAssets, 0, "isolated total assets should absorb the dust debit");
        assertEq(isolatedLiquidAssets, 0, "isolated liquid assets should be unchanged");

        _advanceMockEpoch();
        uint64 internalEpoch = testShMonad.exposeInternalEpoch();
        testShMonad.harnessRollValidatorEpochForwards(validator, nextTargetAfterApply);
        testShMonad.setInternalEpoch(internalEpoch + 1);
        bool halted = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);

        assertFalse(halted, "balance verification should not halt after combined dust sweep");
        assertFalse(frozen, "combined dust sweep should not freeze the protocol");
        assertFalse(closed, "combined dust sweep should not close the protocol");
    }

    function test_StakeTracker_pooledFullWithdrawalSweepsIsolatedNativeDust() public {
        uint120 activeStake = 100 ether;
        uint120 isolatedDust = uint120(DUST_THRESHOLD - 1);

        (address validator, uint64 valId) =
            _seedPooledWithdrawalPosition("pooledFullExitIsolatedDust", activeStake, 0, isolatedDust);
        (, uint120 globalPendingUnstakingBefore) = shMonad.getGlobalPending();

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(valId, activeStake, 0, activeStake, true, 0, 0);

        Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
        (, uint120 pendingUnstaking) = testShMonad.exposeValidatorPending(validator, 0);
        (, uint120 globalPendingUnstakingAfter) = shMonad.getGlobalPending();
        (uint256 nativeWithdrawal,,) = staking.getWithdrawalRequest(valId, address(shMonad), currentEpoch.withdrawalId);
        (uint120 isolatedActive,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);
        (uint128 isolatedTotalAssets, uint128 isolatedLiquidAssets,,,) = testShMonad.exposeIsolatedTotals();

        assertEq(nextTargetAfterApply, 0, "pooled target should not include isolated dust");
        assertEq(netAmountAfterApply, activeStake, "pooled net amount should stay pooled-only");
        assertEq(pendingUnstaking, uint256(activeStake) + isolatedDust, "pooled pending should match native withdrawal");
        assertEq(
            uint256(globalPendingUnstakingAfter) - globalPendingUnstakingBefore,
            uint256(activeStake) + isolatedDust,
            "global pending should include swept isolated dust"
        );
        assertEq(nativeWithdrawal, uint256(activeStake) + isolatedDust, "native withdrawal should sweep isolated dust");
        assertEq(isolatedActive, 0, "isolated active dust should be debited");
        assertEq(isolatedTotalAssets, 0, "isolated total assets should absorb the dust debit");
        assertEq(isolatedLiquidAssets, 0, "isolated liquid assets should be unchanged");

        uint64 internalEpoch = testShMonad.exposeInternalEpoch();
        testShMonad.harnessRollValidatorEpochForwards(validator, nextTargetAfterApply);
        testShMonad.setInternalEpoch(internalEpoch + 1);
        bool halted = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);
        (bool frozen, bool closed) = shMonad.getGlobalStatus(0);

        assertFalse(halted, "balance verification should not halt after isolated dust sweep");
        assertFalse(frozen, "dust sweep should not freeze the protocol");
        assertFalse(closed, "dust sweep should not close the protocol");
    }

    function test_StakeTracker_failedPooledFullWithdrawalDoesNotSweepIsolatedDust() public {
        uint120 activeStake = 100 ether;
        uint120 isolatedDust = uint120(DUST_THRESHOLD - 1);
        address validator = makeAddr("failedPooledFullExitIsolatedDust");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, activeStake);
        testShMonad.harnessSetIsolatedStake(valId, isolatedDust, 0);
        testShMonad.harnessSetIsolatedTotalAssets(isolatedDust);
        testShMonad.harnessSetIsolatedTotalShares(valId, isolatedDust);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);

        (,,,, uint128 nextTargetAfterApply, uint128 netAmountAfterApply) =
            testShMonad.harnessApplyForcedExitStakeDelta(valId, activeStake, 0, activeStake, true, 0, 0);

        (, uint120 queueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 isolatedActive,,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(valId);
        (uint128 isolatedTotalAssets,,,,) = testShMonad.exposeIsolatedTotals();
        (, uint120 globalPendingUnstaking) = shMonad.getGlobalPending();

        assertEq(nextTargetAfterApply, activeStake, "failed pooled withdrawal should restore only pooled target");
        assertEq(netAmountAfterApply, 0, "failed pooled withdrawal should consume the attempted decrease");
        assertEq(queueForUnstake, activeStake, "failed native call should requeue only pooled stake");
        assertEq(globalPendingUnstaking, 0, "failed native call should not create pending unstake");
        assertEq(isolatedActive, isolatedDust, "failed native call should not debit isolated dust");
        assertEq(isolatedTotalAssets, isolatedDust, "failed native call should not reduce isolated assets");
    }

    function test_StakeTracker_globalCrankCarriesDepositOffsetDustResidualForward() public {
        address validator = makeAddr("depositOffsetDustValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint120 requestAmount = 10 ether;
        uint120 dust = uint120(DUST_THRESHOLD);
        uint120 depositOffset = uint120(uint256(requestAmount) - uint256(dust));

        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);

        testShMonad.harnessSetWorkingCapital(100 ether, 0);
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, 100 ether);
        testShMonad.harnessSetAtomicCapital(0, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetGlobalLiabilities(0, requestAmount);
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetGlobalCashFlows(depositOffset, requestAmount);
        testShMonad.harnessSetGlobalCashFlowsAt(1, 0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(1, 0);
        vm.deal(address(shMonad), depositOffset);

        _advanceMockEpoch();
        testShMonad.harnessCrankGlobalOnly();

        (uint120 currentQueueToStake, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (uint120 lastQueueToStake, uint120 lastQueueForUnstake) = shMonad.getGlobalCashFlows(-1);
        (, uint128 reservedAmount) = shMonad.getWorkingCapital();
        (, uint128 redemptionsPayable,) = shMonad.globalLiabilities();

        assertEq(reservedAmount, depositOffset, "deposits should reserve the backed portion");
        assertEq(redemptionsPayable, requestAmount, "redemption liability should remain whole");
        assertEq(currentQueueToStake, 0, "deposit offset should consume the stake queue");
        assertEq(currentQueueForUnstake, dust, "dust residual should carry into the next current epoch");
        assertEq(lastQueueToStake, 0, "settled stake queue should not remain in the allocation snapshot");
        assertEq(lastQueueForUnstake, 0, "dust should not age into a net-zero allocation snapshot");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "carried residual should remain non-turnover");
    }

    function _seedPooledWithdrawalPosition(
        string memory label,
        uint120 activeStake,
        uint120 pendingDeposit
    )
        internal
        returns (address validator, uint64 valId)
    {
        return _seedPooledWithdrawalPosition(label, activeStake, pendingDeposit, 0);
    }

    function _seedPooledWithdrawalPosition(
        string memory label,
        uint120 activeStake,
        uint120 pendingDeposit,
        uint120 isolatedActiveStake
    )
        internal
        returns (address validator, uint64 valId)
    {
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint128 nativeActiveStake = uint128(uint256(activeStake) + isolatedActiveStake);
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
            deltaStake: pendingDeposit,
            nextDeltaStake: 0,
            deltaEpoch: pendingDeposit == 0 ? 0 : currentEpoch + 1,
            nextDeltaEpoch: 0
        });
        staking.harnessUpsertDelegators(delegatorSeeds);

        uint128 expectedTotalStake = uint128(uint256(activeStake) + pendingDeposit);
        testShMonad.harnessSetValidatorFlags(valId, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valId, -1, expectedTotalStake);
        testShMonad.harnessSetValidatorEpochTarget(valId, 0, expectedTotalStake);
        testShMonad.harnessSetValidatorPending(valId, -1, pendingDeposit, 0);
        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, pendingDeposit != 0);
        testShMonad.harnessSetGlobalStakedAmount(uint128(uint256(expectedTotalStake) + isolatedActiveStake));

        if (isolatedActiveStake != 0) {
            testShMonad.harnessSetIsolatedStake(valId, isolatedActiveStake, 0);
            testShMonad.harnessSetIsolatedTotalAssets(isolatedActiveStake);
            testShMonad.harnessSetIsolatedTotalShares(valId, isolatedActiveStake);
            testShMonad.harnessSetIsolatedSnapshots(valId, activeStake, isolatedActiveStake);
        }
    }

    function _configureStakeWinningForcedExitRound(
        uint64 valId,
        uint120 activeStake,
        uint120 pendingDeposit
    )
        internal
    {
        uint128 targetStake = uint128(uint256(activeStake) + pendingDeposit);
        (uint64 monadEpoch,) = staking.getEpoch();

        testShMonad.harnessSetValidatorEpochBoundaryPeriod(valId, -1, true);
        testShMonad.harnessSetValidatorEpochWasCranked(valId, -1, false);
        testShMonad.harnessSetGlobalEpochMarker(-1, monadEpoch);

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetGlobalAllocationRevenue(-2, 0, 0.5 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 0, 0.5 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -2, 0, 0.25 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valId, -1, 0, 0.25 ether);
        // A 50% revenue share receives 0.9 MON of stake, while 0.3 MON of overallocation receives all turnover.
        testShMonad.harnessSetAllocationTotals(-1, 1 ether, 0.3 ether, 1 ether, 1 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(-1, 1.8 ether, 0.8 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(-1, 0.3 ether);

        testShMonad.harnessSetWorkingCapital(targetStake, 0);
        testShMonad.harnessSetWorkingCapitalLast(targetStake, 0);
        testShMonad.harnessSetGlobalPending(pendingDeposit, 0);
        testShMonad.harnessSetGlobalPendingLast(pendingDeposit, 0);
        testShMonad.harnessSetIsolatedTotalsLast(0, 0);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
    }

    function _assertStakeWinningForcedExitDelta(uint64 valId, uint120 activeStake) internal view {
        (
            uint128 computedTarget,
            uint128 computedNet,
            bool computedIsWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = testShMonad.harnessComputeStakeDelta(valId, activeStake);

        assertEq(computedTarget, 0.9 ether, "net stake should leave a sub-minimum target");
        assertEq(computedNet, 0.1 ether, "stake should exceed withdrawal by 0.1 MON");
        assertFalse(computedIsWithdrawal, "the computed instruction should be a stake increase");
        assertEq(stakeAllocationIncrease, 0.9 ether, "gross stake allocation should remain available");
        assertEq(stakeAllocationDecrease, 0.8 ether, "gross withdrawal allocation should remain available");
        assertEq(turnoverAllocationDecrease, 0.3 ether, "gross turnover allocation should remain available");
    }

    function _seedExcessQueueOffsetState(
        uint120 queueToStake,
        uint120 queueForUnstake,
        uint120 turnoverQueueForUnstake,
        uint128 rewardsPayable,
        uint128 redemptionsPayable
    )
        internal
    {
        testShMonad.harnessSetGlobalCashFlows(queueToStake, queueForUnstake);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, turnoverQueueForUnstake);
        testShMonad.harnessSetGlobalLiabilities(rewardsPayable, redemptionsPayable);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetWorkingCapital(60 ether, 20 ether);
        testShMonad.harnessSetAtomicCapital(0, 0);

        // The shaped state gives the planner 60 MON of unstakable capacity and 10 MON of liquid pooled reserve capacity.
        vm.deal(address(shMonad), 30 ether);
    }

    function test_StakeTracker_turnoverQueue_clampRollsTurnoverFirstIntoNextEpoch() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(0);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 120 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 40 ether);
        testShMonad.harnessSetWorkingCapital(100 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 200 ether, 50 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentQueueForUnstake, 100 ether, "current epoch queue should be clamped to available capacity");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            20 ether,
            "current epoch should keep the non-rolled turnover remainder"
        );
        assertEq(nextQueueForUnstake, 20 ether, "excess unstake demand should roll forward");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(1),
            20 ether,
            "rolled capacity deficit should preserve the turnover component first"
        );
    }

    function test_StakeTracker_turnoverQueue_zeroDenominatorClearsCarriedTurnover() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(0);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 40 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 15 ether);
        testShMonad.harnessSetWorkingCapital(200 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 200 ether, 0);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);
        (, uint120 nextQueueForUnstake) = shMonad.getGlobalCashFlows(1);

        assertEq(currentQueueForUnstake, 25 ether, "zero denominator should remove carried turnover from the queue");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 0, "turnover queue should be cleared when denominator is 0");
        assertEq(nextQueueForUnstake, 0, "no turnover should be rolled when denominator is 0");
        assertEq(shMonad.getTurnoverQueueForUnstake(1), 0, "next epoch turnover should remain empty");
    }

    function test_StakeTracker_incentiveAlignment_doesNotTopUpTurnoverWhenNonTurnoverAlreadyMeetsFloor() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(5_000);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 80 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetWorkingCapital(400 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 200 ether, 50 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);

        assertEq(currentQueueForUnstake, 80 ether, "existing non-turnover queue should already satisfy the floor");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0), 0, "alignment should not add turnover on top of user withdrawals"
        );
    }

    function test_StakeTracker_incentiveAlignment_onlyTopsUpGapAfterNonTurnoverQueue() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(5_000);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 40 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 10 ether);
        testShMonad.harnessSetWorkingCapital(400 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 200 ether, 50 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);

        assertEq(currentQueueForUnstake, 50 ether, "alignment should only raise the total queue to the legacy floor");
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            20 ether,
            "turnover should be topped up only to the gap left after non-turnover withdrawals"
        );
    }

    function test_StakeTracker_incentiveAlignment_capsTurnoverToOverallocationDenominator() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(9_999);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 0);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 0);
        testShMonad.harnessSetWorkingCapital(400 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 400 ether, 5 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);

        assertEq(
            currentQueueForUnstake,
            5 ether,
            "turnover queue should not exceed the measured overallocation denominator"
        );
        assertEq(
            shMonad.getTurnoverQueueForUnstake(0),
            5 ether,
            "seeded turnover should be clamped to total overallocation"
        );
    }

    function test_StakeTracker_turnoverQueue_capsCarriedTurnoverToOverallocationDenominator() public {
        vm.prank(deployer);
        shMonad.updateIncentiveAlignmentPercentage(0);

        testShMonad.harnessSetActiveValidatorCount(2);
        testShMonad.harnessSetGlobalCashFlows(0, 50 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 40 ether);
        testShMonad.harnessSetWorkingCapital(400 ether, 0);
        testShMonad.harnessSetGlobalPending(0, 0);
        testShMonad.harnessSetAllocationTotals(0, 400 ether, 5 ether);

        testShMonad.harnessClampQueuesToCapacityOrRoll();

        (, uint120 currentQueueForUnstake) = shMonad.getGlobalCashFlows(0);

        assertEq(currentQueueForUnstake, 15 ether, "excess carried turnover should be stripped from aggregate queue");
        assertEq(shMonad.getTurnoverQueueForUnstake(0), 5 ether, "carried turnover should cap at total overallocation");
    }

    function test_StakeTracker_recomputeAllocationTotals_usesPendingRoundTargetStake() public {
        address validatorA = makeAddr("allocationTotalsA");
        address validatorB = makeAddr("allocationTotalsB");
        uint64 valIdA = staking.registerValidator(validatorA);
        uint64 valIdB = staking.registerValidator(validatorB);

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA, validatorA);
        shMonad.addValidator(valIdB, validatorB);
        vm.stopPrank();

        testShMonad.harnessSetValidatorFlags(valIdA, true, true, true);
        testShMonad.harnessSetValidatorFlags(valIdB, true, true, true);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 120 ether);

        testShMonad.harnessSetGlobalAllocationRevenue(-1, 100 ether, 0);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 100 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, -1, 25 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdA, 0, 25 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, -1, 75 ether, 0);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdB, 0, 75 ether, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (
            uint128 totalPooledTargetStake,
            uint128 totalOverallocatedStake,
            ,
            uint128 totalAdjustedWeightedRevenue
        ) = shMonad.getAllocationTotals(0);
        assertEq(totalPooledTargetStake, 200 ether, "prepass should sum pooled validator stake");
        assertEq(totalAdjustedWeightedRevenue, 27 ether, "prepass should sum deadband-adjusted weighted revenue");
        assertEq(totalOverallocatedStake, 80 ether, "prepass should sum exact weighted overallocation");
    }

    function test_StakeTracker_recomputeAllocationTotals_alignsTargetEpochAfterGlobalAdvance() public {
        address validatorA = makeAddr("allocationTotalsAdvanceA");
        address validatorB = makeAddr("allocationTotalsAdvanceB");
        address validatorC = makeAddr("allocationTotalsAdvanceC");
        address validatorD = makeAddr("allocationTotalsAdvanceD");
        uint64 valIdA = staking.registerValidator(validatorA);
        uint64 valIdB = staking.registerValidator(validatorB);
        uint64 valIdC = staking.registerValidator(validatorC);
        uint64 valIdD = staking.registerValidator(validatorD);

        vm.startPrank(deployer);
        shMonad.addValidator(valIdA, validatorA);
        shMonad.addValidator(valIdB, validatorB);
        shMonad.addValidator(valIdC, validatorC);
        shMonad.addValidator(valIdD, validatorD);
        vm.stopPrank();

        // Keep the fixture's seeded validators from contributing to this denominator-only regression.
        (uint64[] memory activeIds,) = shMonad.listActiveValidators();
        for (uint256 i; i < activeIds.length; ++i) {
            testShMonad.harnessSetValidatorEpochTarget(activeIds[i], -1, 0);
            testShMonad.harnessSetValidatorEpochTarget(activeIds[i], 0, 0);
        }

        testShMonad.harnessSetValidatorFlags(valIdA, true, true, true);
        testShMonad.harnessSetValidatorFlags(valIdB, true, true, true);
        testShMonad.harnessSetValidatorFlags(valIdC, true, true, true);
        testShMonad.harnessSetValidatorFlags(valIdD, true, true, true);

        // Pre-advance N(-1) totals are intentionally different from N(0). The cached denominator must match
        // the post-advance N(-1) target epoch that validator stake deltas use as their numerator.
        testShMonad.harnessSetValidatorEpochTarget(valIdA, -1, 40 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, -1, 35 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdC, -1, 25 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdA, 0, 80 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdB, 0, 70 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdC, 0, 50 ether);
        testShMonad.harnessSetValidatorEpochTarget(valIdD, -1, 0);
        testShMonad.harnessSetValidatorEpochTarget(valIdD, 0, 0);

        testShMonad.harnessSetAllocationSplitStartEpoch(0);
        testShMonad.harnessSetGlobalAllocationRevenue(-1, 0, 100 ether);
        testShMonad.harnessSetGlobalAllocationRevenue(0, 0, 100 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdD, -1, 0, 100 ether);
        testShMonad.harnessSetValidatorAllocationRevenue(valIdD, 0, 0, 100 ether);
        testShMonad.harnessSetGlobalCashFlowsAt(0, 0, 40 ether);
        testShMonad.harnessSetTurnoverQueueForUnstake(0, 40 ether);
        testShMonad.harnessSetWorkingCapitalLast(200 ether, 0);
        testShMonad.harnessSetGlobalPendingLast(0, 0);

        testShMonad.harnessRecomputeCurrentAllocationTotals();

        (uint128 totalPooledTargetStake, uint128 totalOverallocatedStake,,) = shMonad.getAllocationTotals(0);
        assertEq(totalPooledTargetStake, 200 ether, "prepass should cache the upcoming validator target total");
        assertEq(totalOverallocatedStake, 200 ether, "prepass should cache the upcoming overallocation denominator");

        uint64 internalEpochBefore = testShMonad.exposeInternalEpoch();
        testShMonad.setInternalEpoch(internalEpochBefore + 1);

        (,,,,, uint256 turnoverA) = testShMonad.harnessComputeStakeDelta(valIdA, 80 ether);
        (,,,,, uint256 turnoverB) = testShMonad.harnessComputeStakeDelta(valIdB, 70 ether);
        (,,,,, uint256 turnoverC) = testShMonad.harnessComputeStakeDelta(valIdC, 50 ether);

        assertEq(turnoverA, 16 ether, "validator A should receive its current overallocation share");
        assertEq(turnoverB, 14 ether, "validator B should receive its current overallocation share");
        assertEq(turnoverC, 10 ether, "validator C should receive its current overallocation share");
        assertEq(turnoverA + turnoverB + turnoverC, 40 ether, "turnover assignments should preserve the queue budget");
    }

    // --------------------------------------------- //
    //                Helper Functions               //
    // --------------------------------------------- //

    function _activateValidator(address validator, uint64 valId) internal {
        uint256 minStake = staking.MIN_VALIDATE_STAKE();
        vm.deal(validator, minStake);
        vm.prank(validator);
        staking.delegate{ value: minStake }(valId);
    }

    function _advanceToInternalEpoch(uint256 targetInternalEpoch) internal {
        while (testShMonad.exposeInternalEpoch() < targetInternalEpoch) {
            _advanceEpochAndCrank();
        }
    }

    function _advanceToInternalEpochForValidator(address validator, uint256 targetInternalEpoch) internal {
        while (testShMonad.exposeInternalEpoch() < targetInternalEpoch) {
            _advanceEpochAndCrankValidator(validator);
        }
    }

    function _advanceEpochAndCrankValidator(address validator) internal {
        _advanceEpochAndCrank();
        if (!useLocalMode) {
            uint256 valId = shMonad.getValidatorIdForCoinbase(validator);
            if (valId == 0) return;
            Epoch memory currentEpoch = testShMonad.exposeValidatorEpochCurrent(validator);
            testShMonad.harnessRollValidatorEpochForwards(validator, currentEpoch.targetStakeAmount);
        }
    }

    function _advanceEpochAndCrank() internal {
        if (!useLocalMode) {
            (uint64 stakingEpochExternal,) = staking.getEpoch();
            (uint64 expectedEpochExternal,,,,,,,,) = shMonad.getGlobalEpoch(0);
            if (stakingEpochExternal < expectedEpochExternal) {
                staking.harnessSetEpoch(expectedEpochExternal, false);
            }
        }

        uint256 rollBy = useLocalMode ? UNSTAKE_BLOCK_DELAY + 1 : 50_000;
        vm.roll(block.number + rollBy);
        staking.harnessSyscallOnEpochChange(false);
        if (!useLocalMode) {
            uint64 internalEpochBefore = shMonad.getInternalEpoch();
            for (uint256 i = 0; i < 4; i++) {
                testShMonad.harnessCrankGlobalOnly();
                if (shMonad.getInternalEpoch() > internalEpochBefore) {
                    return;
                }
            }
            while (!shMonad.crank()) { }
            require(shMonad.getInternalEpoch() > internalEpochBefore, "fork: crank did not advance internal epoch");
            return;
        }
        while (!shMonad.crank()) { }
    }
}
