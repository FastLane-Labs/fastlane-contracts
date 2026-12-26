// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";
import { FixedPointMathLib as Math } from "@solady/utils/FixedPointMathLib.sol";

import { StakeAllocationLib } from "../../../src/shmonad/libraries/StakeAllocationLib.sol";
import {
    AllocationRevenue,
    CashFlows,
    Epoch,
    IsolatedValidatorState,
    StakingEscrow,
    StakeAllocationConfig,
    WorkingCapital
} from "../../../src/shmonad/Types.sol";
import { BPS_SCALE, DEFAULT_STAKING_YIELD_DEADBAND_BPS, DUST_THRESHOLD, RAY } from "../../../src/shmonad/Constants.sol";

contract StakeAllocationLibTest is Test {
    function _makeEpoch(
        uint128 targetStake,
        bool hasDeposit,
        bool crankBoundary
    )
        internal
        pure
        returns (Epoch memory epoch)
    {
        epoch = Epoch({
            epoch: 0,
            withdrawalId: 0,
            hasWithdrawal: false,
            hasDeposit: hasDeposit,
            crankedInBoundaryPeriod: crankBoundary,
            wasCranked: false,
            frozen: false,
            closed: false,
            targetStakeAmount: targetStake
        });
    }

    function _makeAllocationRevenue(
        uint120 stakingYield,
        uint120 nonStakingRevenue
    )
        internal
        pure
        returns (AllocationRevenue memory revenue)
    {
        revenue =
            AllocationRevenue({ stakingYield: stakingYield, nonStakingRevenue: nonStakingRevenue, alwaysTrue: true });
    }

    function _makeStakingEscrow(
        uint120 pendingStaking,
        uint120 pendingUnstaking
    )
        internal
        pure
        returns (StakingEscrow memory stakingEscrow)
    {
        stakingEscrow =
            StakingEscrow({ pendingStaking: pendingStaking, pendingUnstaking: pendingUnstaking, alwaysTrue: true });
    }

    function _makeCashFlows(uint120 toStake, uint120 forUnstake) internal pure returns (CashFlows memory cashFlows) {
        cashFlows = CashFlows({ queueToStake: toStake, queueForUnstake: forUnstake, alwaysTrue: true });
    }

    function _makeAllocationConfig(bool includeIsolatedRewards)
        internal
        pure
        returns (StakeAllocationConfig memory config)
    {
        config.nonStakingRevenueMultiplierRay = uint128(RAY);
        config.includeIsolatedRewardsInStakeAllocation = includeIsolatedRewards;
    }

    function _makeAllocationScoring(
        uint256 totalPooledTargetStake,
        uint256 totalOverallocatedStake,
        uint256 totalAdjustedWeightedRevenue,
        uint256 multiplierRay
    )
        internal
        pure
        returns (StakeAllocationLib.AllocationScoring memory scoring)
    {
        scoring = StakeAllocationLib.AllocationScoring({
            totalPooledTargetStake: totalPooledTargetStake,
            totalOverallocatedStake: totalOverallocatedStake,
            totalAllocationSignalStake: totalPooledTargetStake,
            totalAdjustedWeightedRevenue: totalAdjustedWeightedRevenue,
            validatorSignalStake: totalPooledTargetStake,
            nonStakingRevenueMultiplierRay: multiplierRay,
            stakingYieldDeadbandBps: DEFAULT_STAKING_YIELD_DEADBAND_BPS,
            useAdjustedScoring: false
        });
    }

    function _makeRawAllocationScoring(
        uint256 totalPooledTargetStake,
        uint256 totalOverallocatedStake,
        AllocationRevenue memory globalRevenueLastLast,
        AllocationRevenue memory globalRevenueLast,
        uint256 multiplierRay
    )
        internal
        pure
        returns (StakeAllocationLib.AllocationScoring memory scoring)
    {
        scoring = _makeAllocationScoring(
            totalPooledTargetStake,
            totalOverallocatedStake,
            StakeAllocationLib.getSmoothedWeightedRevenue(globalRevenueLastLast, globalRevenueLast, multiplierRay),
            multiplierRay
        );
    }

    function _makeAdjustedAllocationScoring(
        uint256 totalAllocationSignalStake,
        uint256 validatorSignalStake,
        uint256 multiplierRay
    )
        internal
        pure
        returns (StakeAllocationLib.AllocationScoring memory scoring)
    {
        scoring = _makeAdjustedAllocationScoring(
            totalAllocationSignalStake,
            validatorSignalStake,
            multiplierRay,
            DEFAULT_STAKING_YIELD_DEADBAND_BPS
        );
    }

    function _makeAdjustedAllocationScoring(
        uint256 totalAllocationSignalStake,
        uint256 validatorSignalStake,
        uint256 multiplierRay,
        uint256 deadbandBps
    )
        internal
        pure
        returns (StakeAllocationLib.AllocationScoring memory scoring)
    {
        scoring = _makeAllocationScoring(0, 0, 0, multiplierRay);
        scoring.totalAllocationSignalStake = totalAllocationSignalStake;
        scoring.validatorSignalStake = validatorSignalStake;
        scoring.stakingYieldDeadbandBps = deadbandBps;
        scoring.useAdjustedScoring = true;
    }

    function _makeWorkingCapital(
        uint128 staked,
        uint128 reserved
    )
        internal
        pure
        returns (WorkingCapital memory workingCapital)
    {
        workingCapital = WorkingCapital({ stakedAmount: staked, reservedAmount: reserved });
    }

    function test_StakeAllocationLib_getSmoothedWeightedRevenue_IdentityAtOneX() public pure {
        uint256 weightedRevenue = StakeAllocationLib.getSmoothedWeightedRevenue(
            _makeAllocationRevenue(2_000_000_000, 3_000_000_000),
            _makeAllocationRevenue(4_000_000_000, 5_000_000_000),
            RAY
        );

        assertEq(weightedRevenue, 7_000_000_000, "m=1x should reduce to staking plus non-staking revenue");
    }

    function test_StakeAllocationLib_getSmoothedWeightedRevenue_TwoXNonStakingRevenue() public pure {
        uint256 weightedRevenue = StakeAllocationLib.getSmoothedWeightedRevenue(
            _makeAllocationRevenue(2_000_000_000, 3_000_000_000),
            _makeAllocationRevenue(4_000_000_000, 5_000_000_000),
            2 * RAY
        );

        assertEq(weightedRevenue, 11_000_000_000, "m=2x should double the non-staking component");
    }

    function test_StakeAllocationLib_allocationSignalStake_PooledOnlyWhenIsolatedExcluded() public pure {
        IsolatedValidatorState memory isolatedState;
        isolatedState.snapshotIsolatedStake = 40 ether;
        isolatedState.activeStake = 80 ether;
        isolatedState.pendingStake = 20 ether;

        uint256 signalStake =
            StakeAllocationLib.allocationSignalStake(100 ether, isolatedState, _makeAllocationConfig(false));

        assertEq(signalStake, 100 ether, "isolated stake should be excluded while the signal toggle is off");
    }

    function test_StakeAllocationLib_allocationSignalStake_UsesIsolatedSnapshotWhenIncluded() public pure {
        IsolatedValidatorState memory isolatedState;
        isolatedState.snapshotPooledStake = 100 ether;
        isolatedState.snapshotIsolatedStake = 40 ether;
        isolatedState.activeStake = 200 ether;
        isolatedState.pendingStake = 50 ether;

        uint256 signalStake =
            StakeAllocationLib.allocationSignalStake(100 ether, isolatedState, _makeAllocationConfig(true));

        assertEq(signalStake, 140 ether, "isolated signal should use the stored snapshot, not live stake");
    }

    function test_StakeAllocationLib_allocationSignalStake_TreatsZeroSnapshotAsAuthoritative() public pure {
        IsolatedValidatorState memory isolatedState;
        isolatedState.activeStake = 30 ether;
        isolatedState.pendingStake = 7 ether;

        uint256 signalStake =
            StakeAllocationLib.allocationSignalStake(100 ether, isolatedState, _makeAllocationConfig(true));

        assertEq(signalStake, 100 ether, "zero isolated snapshot should ignore mutable live stake");
    }

    function test_StakeAllocationLib_getSmoothedAllocationWeightedRevenue_AppliesStakingYieldDeadband()
        public
        pure
    {
        uint256 weightedRevenue = StakeAllocationLib.getSmoothedAllocationWeightedRevenue(
            _makeAllocationRevenue(100 ether, 0),
            _makeAllocationRevenue(100 ether, 0),
            _makeAllocationRevenue(30 ether, 3 ether),
            _makeAllocationRevenue(30 ether, 3 ether),
            _makeAdjustedAllocationScoring(100 ether, 20 ether, 2 * RAY)
        );

        uint256 expectedYield = 20 ether;
        uint256 floor = expectedYield * DEFAULT_STAKING_YIELD_DEADBAND_BPS / BPS_SCALE;
        uint256 expectedAdjustedYield = 30 ether - floor;

        assertEq(
            weightedRevenue,
            expectedAdjustedYield + 6 ether,
            "staking yield should be floored before non-staking revenue is multiplied"
        );
    }

    function test_StakeAllocationLib_getSmoothedAllocationWeightedRevenue_UsesConfiguredDeadband() public pure {
        uint256 weightedRevenue = StakeAllocationLib.getSmoothedAllocationWeightedRevenue(
            _makeAllocationRevenue(100 ether, 0),
            _makeAllocationRevenue(100 ether, 0),
            _makeAllocationRevenue(30 ether, 3 ether),
            _makeAllocationRevenue(30 ether, 3 ether),
            _makeAdjustedAllocationScoring(100 ether, 20 ether, 2 * RAY, 5000)
        );

        assertEq(weightedRevenue, 26 ether, "custom deadband should set the staking-yield floor");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_UsesCachedWeightedDenominator()
        public
        pure
    {
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(100 ether, 0);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(10 ether, 0);

        (,,, uint256 stakeAllocationIncrease,,) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            _makeCashFlows(100 ether, 0),
            0,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            _makeEpoch(10 ether, false, false),
            0,
            0,
            _makeAllocationScoring(100 ether, 0, 20 ether, RAY)
        );

        assertEq(
            stakeAllocationIncrease,
            50 ether,
            "stake inflow should divide by the cached active-set denominator, not aggregate global revenue"
        );
    }

    function test_StakeAllocationLib_calculateOverallocatedStake_ZeroStakeOrPoolReturnsZero() public pure {
        AllocationRevenue memory revenue = _makeAllocationRevenue(1 ether, 1 ether);

        uint256 zeroTargetOverallocatedStake = StakeAllocationLib.calculateOverallocatedStake(
            _makeEpoch(0, false, false),
            revenue,
            revenue,
            revenue,
            revenue,
            _makeRawAllocationScoring(100 ether, 0, revenue, revenue, RAY)
        );
        assertEq(zeroTargetOverallocatedStake, 0, "zero validator target should have no overallocation");

        uint256 zeroPoolOverallocatedStake = StakeAllocationLib.calculateOverallocatedStake(
            _makeEpoch(100 ether, false, false),
            revenue,
            revenue,
            revenue,
            revenue,
            _makeRawAllocationScoring(0, 0, revenue, revenue, RAY)
        );
        assertEq(zeroPoolOverallocatedStake, 0, "zero pooled target should have no overallocation");
    }

    function test_StakeAllocationLib_calculateOverallocatedStake_ZeroGlobalWeightedRevenueReturnsZero() public pure {
        uint256 overallocatedStake = StakeAllocationLib.calculateOverallocatedStake(
            _makeEpoch(100 ether, false, false),
            _makeAllocationRevenue(0, 0),
            _makeAllocationRevenue(0, 0),
            _makeAllocationRevenue(1 ether, 1 ether),
            _makeAllocationRevenue(1 ether, 1 ether),
            _makeAllocationScoring(200 ether, 0, 0, RAY)
        );

        assertEq(overallocatedStake, 0, "zero global weighted revenue should disable overallocation");
    }

    function test_StakeAllocationLib_calculateOverallocatedStake_ZeroValidatorWeightedRevenueReturnsTarget()
        public
        pure
    {
        uint256 overallocatedStake = StakeAllocationLib.calculateOverallocatedStake(
            _makeEpoch(100 ether, false, false),
            _makeAllocationRevenue(1 ether, 1 ether),
            _makeAllocationRevenue(1 ether, 1 ether),
            _makeAllocationRevenue(0, 0),
            _makeAllocationRevenue(0, 0),
            _makeRawAllocationScoring(
                200 ether,
                0,
                _makeAllocationRevenue(1 ether, 1 ether),
                _makeAllocationRevenue(1 ether, 1 ether),
                RAY
            )
        );

        assertEq(overallocatedStake, 100 ether, "zero validator weighted revenue should mark full target overallocated");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_UsesWeightedRevenueForIncrease() public pure {
        CashFlows memory globalCashFlows = _makeCashFlows(20 ether, 0);
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(1_000_000_000, 1_000_000_000);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(500_000_000, 500_000_000);
        Epoch memory validatorEpochLast = _makeEpoch(100 ether, false, false);

        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            globalCashFlows,
            0,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            validatorEpochLast,
            0,
            0,
            _makeRawAllocationScoring(200 ether, 0, globalRevenue, globalRevenue, 2 * RAY)
        );

        assertFalse(isWithdrawal, "higher weighted share should drive stake-in");
        assertEq(stakeAllocationIncrease, 10 ether, "validator should receive half of the stake queue");
        assertEq(stakeAllocationDecrease, 0, "no unstake queue means no decrease");
        assertEq(turnoverAllocationDecrease, 0, "no turnover queue means no turnover decrease");
        assertEq(net, 10 ether, "net increase should match weighted stake-in");
        assertEq(target, 110 ether, "target stake should increase by the net amount");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_SplitsNonTurnoverAndTurnoverDecreases()
        public
        pure
    {
        CashFlows memory globalCashFlows = _makeCashFlows(0, 100 ether);
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(100 ether, 0);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(25 ether, 0);
        Epoch memory validatorEpochLast = _makeEpoch(80 ether, false, false);

        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            globalCashFlows,
            40 ether,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            validatorEpochLast,
            90 ether,
            180 ether,
            _makeRawAllocationScoring(200 ether, 60 ether, globalRevenue, globalRevenue, 2 * RAY)
        );

        assertTrue(isWithdrawal, "decrease should dominate");
        assertEq(stakeAllocationIncrease, 0, "no stake queue means no increase");
        assertEq(turnoverAllocationDecrease, 20 ether, "turnover should be distributed by over-allocation share");
        assertEq(stakeAllocationDecrease, 50 ether, "total decrease should include non-turnover plus turnover");
        assertEq(net, 50 ether, "net decrease should equal the full decrease");
        assertEq(target, 30 ether, "target stake should fall by the decrease amount");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_CapsTurnoverToRemainingTarget()
        public
        pure
    {
        CashFlows memory globalCashFlows = _makeCashFlows(0, 100 ether);
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(40 ether, 0);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(10 ether, 0);
        Epoch memory validatorEpochLast = _makeEpoch(80 ether, false, false);

        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            globalCashFlows,
            25 ether,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            validatorEpochLast,
            80 ether,
            100 ether,
            _makeRawAllocationScoring(100 ether, 55 ether, globalRevenue, globalRevenue, RAY)
        );

        assertTrue(isWithdrawal, "mixed unstake demand should still withdraw");
        assertEq(stakeAllocationIncrease, 0, "no stake queue means no increase");
        assertEq(stakeAllocationDecrease, 80 ether, "combined decrease must be capped to validator target");
        assertEq(turnoverAllocationDecrease, 20 ether, "turnover should only use room left after non-turnover");
        assertEq(net, 80 ether, "net decrease should not exceed target stake");
        assertEq(target, 0, "target should floor at zero without underflowing");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_ZeroOverallocationDenominatorClearsTurnover()
        public
        pure
    {
        CashFlows memory globalCashFlows = _makeCashFlows(0, 40 ether);
        AllocationRevenue memory revenue = _makeAllocationRevenue(1 ether, 0);
        Epoch memory validatorEpochLast = _makeEpoch(80 ether, false, false);

        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            ,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            globalCashFlows,
            40 ether,
            revenue,
            revenue,
            revenue,
            revenue,
            validatorEpochLast,
            0,
            0,
            _makeAllocationScoring(80 ether, 0, 0, 2 * RAY)
        );

        assertTrue(isWithdrawal, "zero net still resolves to withdrawal branch");
        assertEq(turnoverAllocationDecrease, 0, "turnover must not be assigned when denominator is zero");
        assertEq(stakeAllocationDecrease, 0, "no non-turnover availability means no decrease");
        assertEq(net, 0, "net should remain unchanged");
        assertEq(target, validatorEpochLast.targetStakeAmount, "target should remain unchanged");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_PreservesGrossTurnoverAcrossNetting()
        public
        pure
    {
        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            _makeCashFlows(20 ether, 45 ether),
            40 ether,
            _makeAllocationRevenue(0, 10 ether),
            _makeAllocationRevenue(0, 10 ether),
            _makeAllocationRevenue(0, 5 ether),
            _makeAllocationRevenue(0, 5 ether),
            _makeEpoch(100 ether, false, false),
            20 ether,
            40 ether,
            _makeRawAllocationScoring(
                100 ether, 80 ether, _makeAllocationRevenue(0, 10 ether), _makeAllocationRevenue(0, 10 ether), RAY
            )
        );

        assertTrue(isWithdrawal, "the decrease branch should be taken");
        assertEq(stakeAllocationIncrease, 10 ether, "weighted inflow should still be computed normally");
        assertEq(stakeAllocationDecrease, 27.5 ether, "gross decrease should include both withdrawal classes");
        assertEq(turnoverAllocationDecrease, 25 ether, "turnover should remain gross after netting");
        assertEq(net, 17.5 ether, "only the executable instruction should be netted");
        assertEq(target, 100 ether - net, "target stake should only fall by the net withdrawal");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_PreservesGrossDecreaseWhenIncreaseWins()
        public
        pure
    {
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(0, 100 ether);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(0, 25 ether);

        (
            uint128 target,
            uint128 net,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        ) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            _makeCashFlows(120 ether, 20 ether),
            20 ether,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            _makeEpoch(100 ether, false, false),
            100 ether,
            200 ether,
            _makeRawAllocationScoring(200 ether, 50 ether, globalRevenue, globalRevenue, RAY)
        );

        assertFalse(isWithdrawal, "the stake increase should win after netting");
        assertEq(stakeAllocationIncrease, 30 ether, "gross stake allocation should be preserved");
        assertEq(stakeAllocationDecrease, 20 ether, "gross withdrawal allocation should be preserved");
        assertEq(turnoverAllocationDecrease, 20 ether, "gross turnover allocation should be preserved");
        assertEq(net, 10 ether, "executable increase should remain net");
        assertEq(target, 110 ether, "target should include only the net increase");
    }

    function test_StakeAllocationLib_calculateValidatorEpochStakeDelta_DustThresholdBlocksIncrease() public pure {
        CashFlows memory globalCashFlows = _makeCashFlows(uint120(DUST_THRESHOLD), 0);
        AllocationRevenue memory globalRevenue = _makeAllocationRevenue(2_000_000_000, 0);
        AllocationRevenue memory validatorRevenue = _makeAllocationRevenue(1_000_000_001, 0);
        Epoch memory validatorEpochLast = _makeEpoch(7 ether, false, false);

        (uint128 target, uint128 net, bool isWithdrawal,,,) = StakeAllocationLib.calculateValidatorEpochStakeDelta(
            globalCashFlows,
            0,
            globalRevenue,
            globalRevenue,
            validatorRevenue,
            validatorRevenue,
            validatorEpochLast,
            0,
            0,
            _makeRawAllocationScoring(7 ether, 0, globalRevenue, globalRevenue, RAY)
        );

        assertTrue(isWithdrawal, "zero/zero tie still returns withdrawal");
        assertEq(net, 0, "dust-threshold queue should not produce stake-in");
        assertEq(target, validatorEpochLast.targetStakeAmount, "target should remain unchanged");
    }

    function test_StakeAllocationLib_getValidatorAmountAvailableToUnstakeSnapshot_NoDeposits_ReturnsTarget()
        public
        pure
    {
        Epoch memory validatorEpochLast = _makeEpoch(1_000_000, false, false);
        Epoch memory validatorEpochLastLast = _makeEpoch(1_000_000, false, false);

        uint256 amount = StakeAllocationLib.getValidatorAmountAvailableToUnstakeSnapshot(
            validatorEpochLast,
            validatorEpochLastLast,
            _makeStakingEscrow(600_000, 0),
            _makeStakingEscrow(700_000, 0)
        );

        assertEq(amount, validatorEpochLast.targetStakeAmount, "no deposits leaves full stake available");
    }

    function test_StakeAllocationLib_getValidatorAmountAvailableToUnstakeSnapshot_BothDepositsSubtract() public pure {
        uint256 amount = StakeAllocationLib.getValidatorAmountAvailableToUnstakeSnapshot(
            _makeEpoch(1_000_000, true, false),
            _makeEpoch(1_000_000, true, true),
            _makeStakingEscrow(400_000, 0),
            _makeStakingEscrow(300_000, 0)
        );

        assertEq(amount, 300_000, "last and boundary last-last deposits should both reduce availability");
    }

    function test_StakeAllocationLib_getGlobalAmountAvailableToUnstake_SubtractsPendingSaturating() public pure {
        WorkingCapital memory globalCapital = _makeWorkingCapital(5_000_000, 0);

        uint256 amount =
            StakeAllocationLib.getGlobalAmountAvailableToUnstake(globalCapital, _makeStakingEscrow(1_000_000, 2_000_000));
        assertEq(amount, 2_000_000, "staked minus pending stake and unstake");

        amount = StakeAllocationLib.getGlobalAmountAvailableToUnstake(globalCapital, _makeStakingEscrow(3_000_000, 3_000_000));
        assertEq(amount, 0, "over-subtraction should saturate to zero");
    }
}
