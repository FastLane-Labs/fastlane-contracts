// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonad } from "../../../src/shmonad/ShMonad.sol";
import {
    PendingBoost,
    Epoch,
    WorkingCapital,
    CurrentLiabilities,
    AtomicCapital,
    StakingEscrow,
    CashFlows,
    Revenue,
    ValidatorData,
    AllocationRevenue,
    AllocationTotals,
    IsolatedValidatorState,
    IsolatedPendingStakeState,
    IsolatedUnstakeRequest,
    UserUnstakeRequest,
    UserUnstakesState
} from "../../../src/shmonad/Types.sol";
import {
    UNKNOWN_VAL_ID,
    UNKNOWN_VAL_ADDRESS,
    FIRST_VAL_ID,
    LAST_VAL_ID,
    TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT,
    MIN_VALIDATOR_DEPOSIT
} from "../../../src/shmonad/Constants.sol";
import { SafeCastLib } from "@solady/utils/SafeCastLib.sol";
import { AccountingLib } from "../../../src/shmonad/libraries/AccountingLib.sol";
import { QueueLib } from "../../../src/shmonad/libraries/QueueLib.sol";

// TODO this needs a massive refactor:
// - There should be no custom `exposeXYZ` functions - instead we should add those as real view functions to ShMonad
// - Any tests that pass in coinbase address to these expose functions should be changed to pass in valId instead

/// @title TestShMonad
/// @notice A thin test-only wrapper to expose internal AtomicUnstakePool fee math for unit tests.
contract TestShMonad is ShMonad {
    using SafeCastLib for uint256;
    using SafeCastLib for uint128;

    constructor(address holisticMonProxy) ShMonad(holisticMonProxy) { }

    function _validatorIdForCoinbase(address coinbase) internal view returns (uint64) {
        return s_valIdByCoinbase[coinbase];
    }

    function exposeTotalAssets(bool treatAsWithdrawal) external view returns (uint256 assets) {
        assets = _totalEquity({ deductRecentRevenue: treatAsWithdrawal });
    }

    function exposeRecentRevenueOffset() external view returns (uint256) {
        return _recentRevenueOffset();
    }

    function exposeRevenueSmoother() external view returns (uint120 earnedRevenueLast, uint64 epochChangeBlockNumber) {
        return (s_revenueSmoother.earnedRevenueLast, s_revenueSmoother.epochChangeBlockNumber);
    }

    function exposeCurrentAssets() external view returns (uint128 assets) {
        assets = uint128(_pooledCurrentAssets(address(this).balance));
    }

    function exposeAttributedCoinbase(address coinbase) external view returns (address) {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) return UNKNOWN_VAL_ADDRESS;
        return s_valCoinbases[valId];
    }

    function exposeGlobalTargetStakeNext() external view returns (uint128 totalAmount, uint128 reservedAmount) {
        (, reservedAmount) = this.getWorkingCapital();
        (,,,,,,,, totalAmount) = this.getGlobalEpoch(0);
    }

    function exposeGlobalAssetsCurrent() external view returns (uint120 debits, uint120 credits) {
        return this.getGlobalCashFlows(0);
    }

    function exposeGlobalAtomicCapital() external view returns (uint128 allocatedAmount, uint128 distributedAmount) {
        return this.getAtomicCapital();
    }

    function exposeGlobalAssetsLast() external view returns (uint120 debits, uint120 credits) {
        return this.getGlobalCashFlows(-1);
    }

    function exposeGlobalRevenueCurrent() external view returns (uint120 rewardsPayable, uint120 earnedRevenue) {
        return this.getGlobalRevenue(0);
    }

    function exposeInternalEpoch() external view returns (uint64) {
        return this.getInternalEpoch();
    }

    function setInternalEpoch(uint64 epoch) external {
        s_admin.internalEpoch = epoch;
    }

    function harnessSetZeroYieldBalance(address account, uint256 amount) external {
        s_zeroYieldBalances[account] = amount;
    }

    function harnessPooledShareRateUnsafeMint(address account, uint256 shares) external cbPooledShareRate {
        _mint(account, shares);
    }

    function harnessPooledShareRateUnsafeBurn(address account, uint256 shares) external cbPooledShareRate {
        _burn(account, shares);
    }

    function harnessPooledShareRateNoopPayable() external payable cbPooledShareRate { }

    function harnessSetTotalZeroYieldPayable(uint128 amount) external {
        s_admin.totalZeroYieldPayable = amount;
    }

    function harnessSetIsolatedTotalAssets(uint128 amount) external {
        s_isolatedTotalAssets = amount;
    }

    function harnessSetIsolatedTotalsLast(uint128 totalAssets, uint128 liquidAssets) external {
        s_isolatedTotalAssetsLast = totalAssets;
        s_isolatedLiquidAssetsLast = liquidAssets;
    }

    function harnessSetIsolatedLiquidAssets(uint128 amount) external {
        s_isolatedLiquidAssets = amount;
    }

    function exposeValidatorRewardsCurrent(address coinbase)
        external
        view
        returns (uint120 rewardsPayable, uint120 earnedRevenue)
    {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) valId = UNKNOWN_VAL_ID;
        PendingBoost memory rewards = validatorRewardsPtr_N(0, valId);
        rewardsPayable = rewards.rewardsPayable;
        earnedRevenue = rewards.earnedRevenue;
        // if (rewardsPayable > 0) --rewardsPayable;
    }

    function exposeValidatorRewardsLast(address coinbase)
        external
        view
        returns (uint120 rewardsPayable, uint120 earnedRevenue)
    {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) valId = UNKNOWN_VAL_ID;
        PendingBoost memory rewards = validatorRewardsPtr_N(-1, valId);
        rewardsPayable = rewards.rewardsPayable;
        earnedRevenue = rewards.earnedRevenue;
        // if (!validatorEpochPtr_N(0, coinbase).wasCranked) --rewardsPayable;
    }

    function exposeValidatorRewardsNext(address coinbase)
        external
        view
        returns (uint120 rewardsPayable, uint120 earnedRevenue)
    {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) valId = UNKNOWN_VAL_ID;
        PendingBoost memory rewards = validatorRewardsPtr_N(1, valId);
        rewardsPayable = rewards.rewardsPayable;
        earnedRevenue = rewards.earnedRevenue;
        // if (validatorEpochPtr_N(0, coinbase).wasCranked) --rewardsPayable;
    }

    function exposeValidatorEpochLast(address coinbase) external view returns (Epoch memory epochData) {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) valId = UNKNOWN_VAL_ID;
        epochData = validatorEpochPtr_N(-1, valId);
    }

    function exposeValidatorEpochLastLast(address coinbase) external view returns (Epoch memory epochData) {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        if (valId == 0) valId = UNKNOWN_VAL_ID;
        epochData = validatorEpochPtr_N(-2, valId);
    }

    function exposeValidatorEpochCurrent(address coinbase) external view returns (Epoch memory epochData) {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        epochData = validatorEpochPtr_N(0, valId);
    }

    function exposeValidatorEpochLastLastLast(address coinbase) external view returns (Epoch memory epochData) {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        epochData = validatorEpochPtr_N(-3, valId);
    }

    function exposeValidatorPending(
        address coinbase,
        int8 offset
    )
        external
        view
        returns (uint120 pendingStaking, uint120 pendingUnstaking)
    {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        StakingEscrow storage escrow = validatorPendingPtr_N(offset, valId);
        pendingStaking = escrow.pendingStaking;
        pendingUnstaking = escrow.pendingUnstaking;
    }

    function harnessRollValidatorEpochForwards(address coinbase, uint128 newTargetStakeAmount) external {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        _rollValidatorEpochForwards(valId, newTargetStakeAmount);
    }

    function harnessSettlePastEpochEdges(address coinbase) external {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        ValidatorData memory data = _getValidatorData(valId);
        (uint64 monadEpoch,) = _getEpochInfo();
        _settlePastEpochEdges(data.id, _getMonadEpochDistance(monadEpoch), monadEpoch);
    }

    function harnessSettleRewardProductiveDepositEdges(uint64 validatorId) external {
        (uint64 monadEpoch,) = _getEpochInfo();
        _settleRewardProductiveDepositEdges(validatorId, _getMonadEpochDistance(monadEpoch), monadEpoch);
    }

    function harnessSettleEarnedStakingYield(uint64 validatorId) external expectsRewards {
        _settleEarnedStakingYield(validatorId);
    }

    function harnessSettleCoinbaseContract(uint64 valId, address coinbase) external {
        _settleCoinbaseContract(valId, coinbase);
    }

    function harnessForceSetValidatorCoinbase(uint64 valId, address coinbase) external {
        address oldCoinbase = s_valCoinbases[valId];
        if (oldCoinbase != address(0)) {
            delete s_valIdByCoinbase[oldCoinbase];
        }

        s_valCoinbases[valId] = coinbase;
        if (coinbase != address(0)) {
            s_valIdByCoinbase[coinbase] = valId;
        }
    }

    function harnessMarkPendingWithdrawal(address coinbase, uint120 amount) external {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        Epoch storage epoch = validatorEpochPtr_N(0, valId);
        epoch.hasWithdrawal = true;
        epoch.hasDeposit = false;
        epoch.crankedInBoundaryPeriod = false;
        // epoch.targetStakeAmount -= uint128(amount); // TODO: <-- Fix tests that underflow on this line
        validatorPendingPtr_N(0, valId).pendingUnstaking += amount;
        s_globalPending.pendingUnstaking += amount;
    }

    function harnessMarkPendingDeposit(address coinbase, uint120 amount, bool crankedInBoundaryPeriod) external {
        uint64 valId = _validatorIdForCoinbase(coinbase);
        Epoch storage epoch = validatorEpochPtr_N(0, valId);
        (uint64 monadEpoch,) = _getEpochInfo();
        epoch.hasDeposit = true;
        epoch.hasWithdrawal = false;
        epoch.crankedInBoundaryPeriod = crankedInBoundaryPeriod;
        epoch.targetStakeAmount += uint128(amount);
        validatorPendingPtr_N(0, valId).pendingStaking += amount;
        s_pooledDepositActivationEpochs[valId][N(0)] = monadEpoch + (crankedInBoundaryPeriod ? 2 : 1);
        s_globalPending.pendingStaking += amount;
        s_globalCapital.stakedAmount += amount;
    }

    function harnessSetGlobalStakedAmount(uint128 amount) external {
        s_globalCapital.stakedAmount = amount;
    }

    function harnessSetAtomicCapital(uint128 allocatedAmount, uint128 distributedAmount) external {
        s_atomicAssets.allocatedAmount = allocatedAmount;
        s_atomicAssets.distributedAmount = distributedAmount;
    }

    function harnessSetTargetLiquidityPercentageBps(uint16 targetLiquidityPercentage) external {
        s_admin.targetLiquidityPercentage = targetLiquidityPercentage;
    }

    function harnessSetGlobalRevenue(uint120 allocatedRevenue, uint120 earnedRevenue) external {
        Revenue storage revenue = globalRevenuePtr_N(0);
        revenue.allocatedRevenue = allocatedRevenue;
        revenue.earnedRevenue = earnedRevenue;
        revenue.alwaysTrue = true;
    }

    function harnessSetGlobalRevenueAt(int256 epochPointer, uint120 allocatedRevenue, uint120 earnedRevenue) external {
        Revenue storage revenue = globalRevenuePtr_N(epochPointer);
        revenue.allocatedRevenue = allocatedRevenue;
        revenue.earnedRevenue = earnedRevenue;
        revenue.alwaysTrue = true;
    }

    function harnessSetGlobalCashFlows(uint120 queueToStake, uint120 queueForUnstake) external {
        CashFlows storage cashFlows = globalCashFlowsPtr_N(0);
        cashFlows.queueToStake = queueToStake;
        cashFlows.queueForUnstake = queueForUnstake;
        cashFlows.alwaysTrue = true;
    }

    function harnessSetGlobalCashFlowsAt(int256 epochPointer, uint120 queueToStake, uint120 queueForUnstake) external {
        CashFlows storage cashFlows = globalCashFlowsPtr_N(epochPointer);
        cashFlows.queueToStake = queueToStake;
        cashFlows.queueForUnstake = queueForUnstake;
        cashFlows.alwaysTrue = true;
    }

    function harnessSetTurnoverQueueForUnstake(int256 epochPointer, uint120 queueForUnstake) external {
        turnoverQueuePtr_N(epochPointer).queueForUnstake = queueForUnstake;
        turnoverQueuePtr_N(epochPointer).alwaysTrue = true;
    }

    function harnessSetGlobalAllocationRevenue(
        int256 epochPointer,
        uint120 stakingYield,
        uint120 nonStakingRevenue
    )
        external
    {
        AllocationRevenue storage revenue = globalAllocationRevenuePtr_N(epochPointer);
        revenue.stakingYield = stakingYield;
        revenue.nonStakingRevenue = nonStakingRevenue;
        revenue.alwaysTrue = true;
    }

    function harnessSetValidatorAllocationRevenue(
        uint64 validatorId,
        int256 epochPointer,
        uint120 stakingYield,
        uint120 nonStakingRevenue
    )
        external
    {
        AllocationRevenue storage revenue = validatorAllocationRevenuePtr_N(epochPointer, validatorId);
        revenue.stakingYield = stakingYield;
        revenue.nonStakingRevenue = nonStakingRevenue;
        revenue.alwaysTrue = true;
    }

    function harnessSetAllocationTotals(
        int256 epochPointer,
        uint128 totalPooledTargetStake,
        uint128 totalOverallocatedStake
    )
        external
    {
        AllocationTotals storage totals = allocationTotalsPtr_N(epochPointer);
        totals.totalPooledTargetStake = totalPooledTargetStake;
        totals.totalOverallocatedStake = totalOverallocatedStake;
    }

    function harnessSetAllocationTotals(
        int256 epochPointer,
        uint128 totalPooledTargetStake,
        uint128 totalOverallocatedStake,
        uint128 totalAllocationSignalStake,
        uint128 totalAdjustedWeightedRevenue
    )
        external
    {
        AllocationTotals storage totals = allocationTotalsPtr_N(epochPointer);
        totals.totalPooledTargetStake = totalPooledTargetStake;
        totals.totalOverallocatedStake = totalOverallocatedStake;
        totals.totalAllocationSignalStake = totalAllocationSignalStake;
        totals.totalAdjustedWeightedRevenue = totalAdjustedWeightedRevenue;
    }

    function harnessSetWorkingCapital(uint128 stakedAmount, uint128 reservedAmount) external {
        s_globalCapital.stakedAmount = stakedAmount;
        s_globalCapital.reservedAmount = reservedAmount;
    }

    function harnessSetWorkingCapitalLast(uint128 stakedAmount, uint128 reservedAmount) external {
        s_globalCapitalLast.stakedAmount = stakedAmount;
        s_globalCapitalLast.reservedAmount = reservedAmount;
    }

    function harnessSetGlobalLiabilities(uint128 rewardsPayable, uint128 redemptionsPayable) external {
        s_globalLiabilities.rewardsPayable = rewardsPayable;
        s_globalLiabilities.redemptionsPayable = redemptionsPayable;
    }

    function harnessSetGlobalPending(uint120 pendingStaking, uint120 pendingUnstaking) external {
        s_globalPending.pendingStaking = pendingStaking;
        s_globalPending.pendingUnstaking = pendingUnstaking;
        s_globalPending.alwaysTrue = true;
    }

    function harnessSetGlobalPendingLast(uint120 pendingStaking, uint120 pendingUnstaking) external {
        s_globalPendingLast.pendingStaking = pendingStaking;
        s_globalPendingLast.pendingUnstaking = pendingUnstaking;
        s_globalPendingLast.alwaysTrue = true;
    }

    function harnessSetGlobalEpochMarker(int256 epochPointer, uint64 epoch) external {
        globalEpochPtr_N(epochPointer).epoch = epoch;
    }

    function harnessSetValidatorPending(
        uint64 validatorId,
        int256 epochPointer,
        uint120 pendingStaking,
        uint120 pendingUnstaking
    )
        external
    {
        StakingEscrow storage pending = validatorPendingPtr_N(epochPointer, validatorId);
        pending.pendingStaking = pendingStaking;
        pending.pendingUnstaking = pendingUnstaking;
        pending.alwaysTrue = true;
    }

    function harnessSetValidatorRewardsAt(
        uint64 validatorId,
        int256 epochPointer,
        uint120 rewardsPayable,
        uint120 earnedRevenue
    )
        external
    {
        PendingBoost storage rewards = validatorRewardsPtr_N(epochPointer, validatorId);
        rewards.rewardsPayable = rewardsPayable;
        rewards.earnedRevenue = earnedRevenue;
        rewards.alwaysTrue = true;
    }

    function harnessSetValidatorEpochTarget(
        uint64 validatorId,
        int256 epochPointer,
        uint128 targetStakeAmount
    )
        external
    {
        validatorEpochPtr_N(epochPointer, validatorId).targetStakeAmount = targetStakeAmount;
    }

    function harnessSetValidatorEpochWasCranked(uint64 validatorId, int256 epochPointer, bool wasCranked) external {
        validatorEpochPtr_N(epochPointer, validatorId).wasCranked = wasCranked;
    }

    function harnessSetValidatorEpochHasDeposit(uint64 validatorId, int256 epochPointer, bool hasDeposit) external {
        validatorEpochPtr_N(epochPointer, validatorId).hasDeposit = hasDeposit;
    }

    function harnessSetPooledDepositActivationEpoch(
        uint64 validatorId,
        int256 epochPointer,
        uint64 activationEpoch
    )
        external
    {
        s_pooledDepositActivationEpochs[validatorId][N(epochPointer)] = activationEpoch;
    }

    function exposePooledDepositActivationEpoch(
        uint64 validatorId,
        int256 epochPointer
    )
        external
        view
        returns (uint64)
    {
        return s_pooledDepositActivationEpochs[validatorId][N(epochPointer)];
    }

    function harnessSetValidatorEpochHasWithdrawal(
        uint64 validatorId,
        int256 epochPointer,
        bool hasWithdrawal
    )
        external
    {
        validatorEpochPtr_N(epochPointer, validatorId).hasWithdrawal = hasWithdrawal;
    }

    function harnessSetValidatorEpochBoundaryPeriod(
        uint64 validatorId,
        int256 epochPointer,
        bool crankedInBoundaryPeriod
    )
        external
    {
        validatorEpochPtr_N(epochPointer, validatorId).crankedInBoundaryPeriod = crankedInBoundaryPeriod;
    }

    function harnessSetValidatorFlags(
        uint64 validatorId,
        bool isActive,
        bool inActiveSetCurrent,
        bool inActiveSetLast
    )
        external
    {
        s_validatorData[validatorId].isActive = isActive;
        s_validatorData[validatorId].inActiveSet_Current = inActiveSetCurrent;
        s_validatorData[validatorId].inActiveSet_Last = inActiveSetLast;
    }

    function harnessSetActiveValidatorCount(uint256 activeValidatorCount) external {
        s_activeValidatorCount = activeValidatorCount;
    }

    function harnessOffsetLiabilitiesWithDeposits() external {
        _offsetLiabilitiesWithDeposits();
    }

    function harnessSettleGlobalNetMONAgainstAtomicUnstaking() external {
        _settleGlobalNetMONAgainstAtomicUnstaking();
    }

    function harnessOffsetExcessQueueCapacityWithNet() external {
        _offsetExcessQueueCapacityWithNet();
    }

    function harnessRollUnassignableStakingQueue() external {
        _rollUnassignableStakingQueue();
    }

    function harnessClampQueuesToCapacityOrRoll() external {
        _clampQueuesToCapacityOrRoll();
    }

    function harnessRollDustNonTurnoverUnstakeQueue() external {
        _rollDustNonTurnoverUnstakeQueue();
    }

    function harnessRecomputeCurrentAllocationTotals() external {
        _recomputeCurrentAllocationTotals();
    }

    function harnessSetAllocationMultiplierSnapshot(int256 epochPointer, uint128 multiplierRay) external {
        s_allocationMultiplierSnapshots[N(epochPointer)] = multiplierRay;
    }

    function exposeAllocationMultiplierSnapshot(int256 epochPointer) external view returns (uint128 multiplierRay) {
        return s_allocationMultiplierSnapshots[N(epochPointer)];
    }

    function harnessSetStakingYieldDeadbandSnapshot(int256 epochPointer, uint16 deadbandBps) external {
        s_stakingYieldDeadbandBpsSnapshots[N(epochPointer)] = deadbandBps;
    }

    function exposeStakingYieldDeadbandSnapshotBps(int256 epochPointer) external view returns (uint16 deadbandBps) {
        return _stakingYieldDeadbandSnapshotBps(epochPointer);
    }

    function exposeAllocationSplitStartEpoch() external view returns (uint64 splitStartEpoch) {
        return s_stakeAllocationConfig.splitStartEpoch;
    }

    function harnessSetAllocationSplitStartEpoch(uint64 splitStartEpoch) external {
        s_stakeAllocationConfig.splitStartEpoch = splitStartEpoch;
    }

    function harnessComputeStakeDelta(
        uint64 validatorId,
        uint256 validatorUnstakableAmount
    )
        external
        view
        returns (
            uint128 nextTarget,
            uint128 netAmount,
            bool isWithdrawal,
            uint256 stakeAllocationIncrease,
            uint256 stakeAllocationDecrease,
            uint256 turnoverAllocationDecrease
        )
    {
        return _computeStakeDelta(validatorId, validatorUnstakableAmount);
    }

    function harnessInitiateStakeAllocationIncrease(
        uint64 validatorId,
        uint128 nextTargetStakeAmount,
        uint128 netAmount
    )
        external
        returns (uint128 nextTargetStakeAmountOut, uint128 netAmountOut)
    {
        return _initiateStakeAllocationIncrease(validatorId, nextTargetStakeAmount, netAmount);
    }

    function harnessGetTurnoverAmountToRequeue(
        uint256 requestedWithdrawal,
        uint256 requestedTurnoverWithdrawal,
        uint256 fulfilledWithdrawal
    )
        external
        pure
        returns (uint120 turnoverAmountToRequeue)
    {
        return
            QueueLib.getTurnoverAmountToRequeue(requestedWithdrawal, requestedTurnoverWithdrawal, fulfilledWithdrawal);
    }

    function harnessRequeueWithdrawalAmount(uint120 amount, uint120 turnoverAmount) external {
        _requeueWithdrawalAmount(amount, turnoverAmount);
    }

    function harnessHandleCompleteDecreasedAllocation(
        uint64 validatorId,
        int256 epochPointer,
        uint120 amount
    )
        external
        returns (bool settled)
    {
        return _handleCompleteDecreasedAllocation(
            validatorId,
            validatorEpochPtr_N(epochPointer, validatorId),
            validatorPendingPtr_N(epochPointer, validatorId),
            amount
        );
    }

    function harnessHandleEarnedStakingYield(uint64 validatorId, uint120 amount) external {
        _handleEarnedStakingYield(validatorId, amount);
    }

    function harnessHandleValidatorRewards(uint64 validatorId, uint256 amount, uint256 feeRate) external {
        _handleValidatorRewards(validatorId, amount, feeRate);
    }

    function harnessSettleValidatorRewardsPayable(uint64 validatorId, address coinbase) external {
        _settleValidatorRewardsPayable(validatorId, coinbase);
    }

    function harnessCarryOverAtomicUnstakeIntoQueue() external {
        _carryOverAtomicUnstakeIntoQueue();
    }

    // Force the internal crank cursor to the FIRST_VAL_ID sentinel so that
    // getNextValidatorToCrank() returns the first real validator's coinbase.
    function harnessSetNextValidatorCursorToFirst() external {
        s_nextValidatorToCrank = FIRST_VAL_ID;
    }

    // Force the internal crank cursor to the UNKNOWN_VAL_ID placeholder.
    // Used to verify that the next-to-crank view properly skips the placeholder.
    function harnessSetNextValidatorCursorToUnknown() external {
        s_nextValidatorToCrank = UNKNOWN_VAL_ID;
    }

    // Force `s_nextValidatorToCrank` to `LAST_VAL_ID` and run a global crank only (no validator loop).
    // Intended for fork-mode tests that need deterministic global-epoch effects without paying O(n_validators) runtime.
    // `_crankGlobal()` seeds the next validator round by resetting the cursor to the start of the linked list.
    // These helpers deliberately skip that validator loop, so restore the idle sentinel afterwards to avoid leaving
    // fork-mode tests in a synthetic "allocation round in progress" state.
    function harnessCrankGlobalOnly() external returns (bool complete) {
        s_nextValidatorToCrank = LAST_VAL_ID;
        complete = _crankGlobal();
        s_nextValidatorToCrank = LAST_VAL_ID;
    }

    function harnessCrankValidator(uint64 valId) external {
        _crankValidator(valId);
    }

    function harnessHandleStakeBalanceVerification(
        uint64 valId,
        int256 epochPointer
    )
        external
        returns (bool haltedByPrincipalDeficit)
    {
        return _handleStakeBalanceVerification(valId, validatorEpochPtr_N(epochPointer, valId), _getEpoch());
    }

    function harnessQueueAndInitiateIsolatedUnstake(uint64 validatorId) external {
        _queueAndInitiateIsolatedUnstake(validatorId);
    }

    function harnessApplyForcedExitStakeDelta(
        uint64 valId,
        uint256 validatorUnstakableAmount,
        uint128 nextTargetStakeAmount,
        uint128 netAmount,
        bool isWithdrawal,
        uint256 stakeAllocationIncrease,
        uint256 turnoverAllocationDecrease
    )
        external
        returns (
            uint128 nextTargetAfterOverride,
            uint128 netAmountAfterOverride,
            bool isWithdrawalAfterOverride,
            uint256 turnoverAfterOverride,
            uint128 nextTargetAfterApply,
            uint128 netAmountAfterApply
        )
    {
        nextTargetAfterOverride = nextTargetStakeAmount;
        netAmountAfterOverride = netAmount;
        isWithdrawalAfterOverride = isWithdrawal;
        turnoverAfterOverride = turnoverAllocationDecrease;
        // The production allocator returns gross stake separately, so gross withdrawal is recoverable from the net
        // direction without expanding this test helper's interface.
        uint256 stakeAllocationDecrease =
            isWithdrawal ? stakeAllocationIncrease + netAmount : stakeAllocationIncrease - netAmount;
        bool isForcedExit = _requiresForcedExit(valId, nextTargetStakeAmount);

        if (isForcedExit) {
            netAmountAfterOverride = validatorUnstakableAmount.toUint128();
            nextTargetAfterOverride = validatorEpochPtr_N(-1, valId).targetStakeAmount - netAmountAfterOverride;
            isWithdrawalAfterOverride = true;
            turnoverAfterOverride = 0;
        }

        (nextTargetAfterApply, netAmountAfterApply) = _applyStakeDelta(
            valId,
            validatorUnstakableAmount,
            nextTargetAfterOverride,
            netAmountAfterOverride,
            isWithdrawalAfterOverride,
            turnoverAfterOverride,
            !isForcedExit
        );

        if (isForcedExit) {
            _reconcileForcedExitQueues(
                netAmountAfterApply, stakeAllocationIncrease, stakeAllocationDecrease, turnoverAllocationDecrease
            );
        }
    }

    function harnessSeedGlobalPendingLast() external {
        StakingEscrow memory pending = s_globalPending;
        pending.alwaysTrue = true;
        s_globalPendingLast = pending;
        s_globalCapitalLast = s_globalCapital;
    }

    function harnessSetLegacyUnstakeRequest(address account, uint128 amountMon, uint64 completionEpoch) external {
        s_unstakeRequests[account] = UserUnstakeRequest({ amountMon: amountMon, completionEpoch: completionEpoch });
    }

    function harnessGetLegacyUnstakeRequest(address account)
        external
        view
        returns (uint128 amountMon, uint64 completionEpoch)
    {
        UserUnstakeRequest memory request = s_unstakeRequests[account];
        return (request.amountMon, request.completionEpoch);
    }

    function harnessGetUserUnstakesOccupiedBitmap(address account) external view returns (uint8 occupiedBitmap) {
        UserUnstakesState storage state = s_userUnstakesState[account];
        return state.occupiedBitmap;
    }

    function harnessGetUnstakeRequestSlot(
        address account,
        uint8 slot
    )
        external
        view
        returns (uint128 amountMon, uint64 completionEpoch)
    {
        require(slot < TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT, "slot oob");
        UserUnstakeRequest memory request = s_userUnstakesState[account].requests[slot];
        return (request.amountMon, request.completionEpoch);
    }

    function harnessSetUnstakeRequestSlot(
        address account,
        uint8 slot,
        uint128 amountMon,
        uint64 completionEpoch
    )
        external
    {
        require(slot < TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT, "slot oob");

        UserUnstakesState storage state = s_userUnstakesState[account];
        UserUnstakeRequest storage request = state.requests[slot];
        uint8 bit = uint8(1) << slot;

        if (amountMon == 0) {
            delete state.requests[slot];
            state.occupiedBitmap &= ~bit;
            return;
        }

        request.amountMon = amountMon;
        request.completionEpoch = completionEpoch;
        state.occupiedBitmap |= bit;
    }

    // Expose linked list internals for testing sentinel/placeholder placement.
    function exposeFirstAfterSentinel() external view returns (uint64) {
        return s_valLinkNext[FIRST_VAL_ID];
    }

    function exposePrevOfLast() external view returns (uint64) {
        return s_valLinkPrevious[LAST_VAL_ID];
    }

    function exposeNextId(uint64 id) external view returns (uint64) {
        return s_valLinkNext[id];
    }

    function exposePrevId(uint64 id) external view returns (uint64) {
        return s_valLinkPrevious[id];
    }

    function exposeGlobalPendingLastRaw()
        external
        view
        returns (uint120 pendingStaking, uint120 pendingUnstaking, bool alwaysTrue)
    {
        StakingEscrow memory escrow = s_globalPendingLast;
        return (escrow.pendingStaking, escrow.pendingUnstaking, escrow.alwaysTrue);
    }

    function harnessClearGlobalPendingLast() external {
        delete s_globalPendingLast;
    }

    function getGrossAndFeeFromNetAssets(uint256 netAssets)
        external
        view
        returns (uint256 grossAssets, uint256 feeAssets)
    {
        return _getGrossAndFeeFromNetAssets(netAssets);
    }

    function quoteFeeFromGrossAssetsNoLiquidityLimit(uint256 grossRequested)
        external
        view
        returns (uint256 feeAssets)
    {
        feeAssets = _quoteFeeFromGrossAssetsNoLiquidityLimit(grossRequested);
    }

    function exposePendingTargetAtomicLiquidityPercent() external view returns (uint256) {
        return s_pendingTargetAtomicLiquidityPercent;
    }

    // Fees are always on; to disable fees in tests, call setUnstakeFeeCurve(0, 0)
    function scaledTargetLiquidityPercentage() external view returns (uint256) {
        return _scaledTargetLiquidityPercentage();
    }

    function exposeGlobalCapitalRaw() external view returns (uint128 stakedAmount, uint128 reservedAmount) {
        return this.getWorkingCapital();
    }

    function exposeGlobalPendingRaw() external view returns (uint128 pendingStaking, uint128 pendingUnstaking) {
        return this.getGlobalPending();
    }

    function exposeNextValidatorToCrank() external view returns (address) {
        return this.getNextValidatorToCrank();
    }

    function harnessMarkValidatorNotInActiveSet(uint64 valId, uint256 detectionIndex) external {
        _markValidatorNotInActiveSet(valId, detectionIndex);
    }

    function harnessAdvanceActiveSetFlags(uint64 valId) external {
        // Production cranking clears this cache around each validator; mirror that isolation for direct harness calls.
        t_validatorActiveSetCheckValId = 0;
        (uint64 monadEpoch, bool inEpochDelayPeriod) = _getEpochInfo();
        _advanceActiveSetFlags(valId, monadEpoch, inEpochDelayPeriod);
        t_validatorActiveSetCheckValId = 0;
    }

    function exposeIsolatedTotals()
        external
        view
        returns (
            uint128 totalAssets,
            uint128 liquidAssets,
            uint128 idleAssets,
            uint128 totalAssetsLast,
            uint128 liquidAssetsLast
        )
    {
        return (
            s_isolatedTotalAssets,
            s_isolatedLiquidAssets,
            s_isolatedIdleAssets,
            s_isolatedTotalAssetsLast,
            s_isolatedLiquidAssetsLast
        );
    }

    function exposeIsolatedTotalShares(uint64 validatorId) external view returns (uint256) {
        return s_isolatedVTotalShares[validatorId];
    }

    function exposeHasPendingIsolatedCrankWork(uint64 validatorId) external view returns (bool) {
        return _hasPendingIsolatedCrankWork(validatorId);
    }

    function exposeHasResidualIsolatedState(uint64 validatorId) external view returns (bool) {
        return _hasResidualIsolatedState(validatorId);
    }

    function harnessSetIsolatedSnapshots(uint64 validatorId, uint120 pooledStake, uint120 isolatedStake) external {
        s_isolatedValidatorState[validatorId].snapshotPooledStake = pooledStake;
        s_isolatedValidatorState[validatorId].snapshotIsolatedStake = isolatedStake;
        s_isolatedValidatorState[validatorId].snapshotProductiveIsolatedStake = isolatedStake;
        s_isolatedValidatorState[validatorId].snapshotsInitialized = true;
    }

    function exposeIsolatedSnapshotsInitialized(uint64 validatorId) external view returns (bool) {
        return s_isolatedValidatorState[validatorId].snapshotsInitialized;
    }

    function harnessSetIsolatedStake(uint64 validatorId, uint120 activeStake, uint120 pendingStake) external {
        s_isolatedValidatorState[validatorId].activeStake = activeStake;
        s_isolatedValidatorState[validatorId].pendingStake = pendingStake;
    }

    function harnessSetIsolatedExitState(
        uint64 validatorId,
        uint120 queuedUnstake,
        uint120 redemptionsPayable
    )
        external
    {
        s_isolatedValidatorState[validatorId].queuedUnstake = queuedUnstake;
        s_isolatedValidatorState[validatorId].redemptionsPayable = redemptionsPayable;
    }

    function harnessSetPendingIsolatedWithdrawal(
        uint64 validatorId,
        uint8 withdrawalId,
        uint120 pendingUnstake
    )
        external
    {
        IsolatedValidatorState storage state = s_isolatedValidatorState[validatorId];
        state.isolatedWithdrawalId = withdrawalId;
        state.isolatedWithdrawalPending = true;
        state.pendingUnstake = pendingUnstake;
    }

    function harnessSetIsolatedUnstakeRequest(
        address account,
        uint64 validatorId,
        uint128 amountMon,
        uint64 completionEpoch
    )
        external
    {
        require(s_isolatedUnstakeRequests[account][validatorId].amountMon == 0, "isolated request already exists");
        s_isolatedUnstakeRequests[account][validatorId] =
            IsolatedUnstakeRequest({ amountMon: amountMon, completionEpoch: completionEpoch });
        ++s_isolatedUnstakeRequestCount[validatorId];
    }

    function harnessSetTerminalIsolatedRedemptionState(
        uint64 validatorId,
        uint120 idleAssets,
        uint120 queuedUnstake,
        uint120 redemptionsPayable
    )
        external
    {
        IsolatedValidatorState storage state = s_isolatedValidatorState[validatorId];
        state.activeStake = 0;
        state.pendingStake = 0;
        state.pendingUnstake = 0;
        state.queuedRestake = 0;
        state.queuedUnstake = queuedUnstake;
        state.idleAssets = idleAssets;
        state.redemptionsPayable = redemptionsPayable;
        state.isolatedWithdrawalId = 0;
        state.isolatedWithdrawalPending = false;
        delete s_isolatedPendingStakeState[validatorId];

        // The harness models the post-withdrawal state after pending activation metadata and swept dust have cleared.
        s_isolatedTotalAssets = idleAssets;
        s_isolatedLiquidAssets = idleAssets;
        s_isolatedIdleAssets = idleAssets;
    }

    function harnessRecordIsolatedPendingStake(
        uint64 validatorId,
        uint120 amount,
        uint64 monadEpoch,
        bool inEpochDelayPeriod
    )
        external
    {
        _recordIsolatedPendingStake(validatorId, amount, monadEpoch, inEpochDelayPeriod);
    }

    function harnessRefreshProductiveIsolatedPendingStake(uint64 validatorId, uint64 monadEpoch) external {
        _refreshProductiveIsolatedPendingStake(validatorId, monadEpoch);
    }

    function harnessActivateProductiveIsolatedPendingStake(
        uint64 validatorId,
        uint64 monadEpoch,
        uint64 deltaEpoch,
        uint64 nextDeltaEpoch
    )
        external
    {
        _activateProductiveIsolatedPendingStake(validatorId, monadEpoch, deltaEpoch, nextDeltaEpoch);
    }

    function harnessSyncIsolatedPendingStake(uint64 validatorId, uint256 actualPendingDeposits) external {
        _syncIsolatedPendingStake(validatorId, actualPendingDeposits);
    }

    function harnessCreditIsolatedRewards(uint64 validatorId, uint120 amount) external {
        _creditIsolatedRewards(validatorId, amount, amount, 0);
    }

    function harnessRestakeIsolatedRewards(uint64 validatorId, uint64 monadEpoch, bool inEpochDelayPeriod) external {
        _restakeIsolatedRewards(validatorId, monadEpoch, inEpochDelayPeriod);
    }

    function exposeIsolatedPendingStakeState(uint64 validatorId)
        external
        view
        returns (uint120 rewardProductiveStake, uint120[3] memory amounts, uint64[3] memory activationEpochs)
    {
        IsolatedPendingStakeState storage pendingState = s_isolatedPendingStakeState[validatorId];
        rewardProductiveStake = pendingState.rewardProductiveStake;
        for (uint256 i; i < pendingState.cohorts.length; ++i) {
            amounts[i] = pendingState.cohorts[i].amount;
            activationEpochs[i] = pendingState.cohorts[i].activationEpoch;
        }
    }

    function harnessSetIsolatedSnapshotsFromState(uint64 validatorId, uint120 pooledStake) external {
        _setIsolatedSnapshots(validatorId, pooledStake);
    }

    function harnessSetProductiveIsolatedSnapshot(uint64 validatorId, uint120 isolatedStake) external {
        s_isolatedValidatorState[validatorId].snapshotProductiveIsolatedStake = isolatedStake;
    }

    function exposeProductiveIsolatedSnapshot(uint64 validatorId) external view returns (uint120) {
        return s_isolatedValidatorState[validatorId].snapshotProductiveIsolatedStake;
    }

    function harnessSetIsolatedTotalShares(uint64 validatorId, uint256 totalShares) external {
        s_isolatedVTotalShares[validatorId] = totalShares;
    }

    function harnessConsumeWithdrawalId(uint64 validatorId, bool isolated) external returns (uint8 withdrawalId) {
        withdrawalId = _consumeWithdrawalId(validatorId, isolated);
    }

    function harnessFinalizeCompletedIsolatedWithdrawal(uint64 validatorId, uint128 amountReceived) external {
        IsolatedValidatorState storage state = s_isolatedValidatorState[validatorId];
        // Test-only escape hatch so short-settlement accounting can be exercised without depending on the mock
        // precompile's withdrawal-readiness path.
        _finalizeCompletedIsolatedWithdrawal(
            validatorId, state.isolatedWithdrawalId, state.pendingUnstake, amountReceived
        );
    }
}
