// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Epoch } from "src/shmonad/Types.sol";
import { MockMonadStakingPrecompile } from "src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { MONAD_EPOCH_LENGTH, SCALE } from "src/shmonad/Constants.sol";

import { ComplexScenariosBase } from "./ComplexScenariosBase.sol";

contract ComplexScenariosStaking is ComplexScenariosBase {
    function setUp() public override {
        _determineTestMode();
        if (!useLocalMode) vm.skip(true);
        super.setUp();
    }

    function test_ShMonad_DelayWindowDelegationSchedulesTwoEpochsOut() public {
        uint64 valId = validatorIds[0];

        _advanceEpoch(false);
        stakingMock.harnessSyscallSnapshot();
        _advanceEpoch(true);

        (uint64 epochBefore,) = stakingMock.getEpoch();

        address delegator = users[0];
        uint256 amount = 25 ether;
        uint256 additionalAmount = 5 ether;
        vm.deal(delegator, START_BAL);
        vm.prank(delegator);
        stakingMock.delegate{ value: amount }(valId);
        vm.prank(delegator);
        stakingMock.delegate{ value: additionalAmount }(valId);

        (,,, uint256 deltaStake, uint256 nextDeltaStake, uint64 deltaEpoch, uint64 nextDeltaEpoch) =
            stakingMock.getDelegator(valId, delegator);
        assertEq(deltaStake, 0, "delay-window delegation must not use the next-epoch bucket");
        assertEq(deltaEpoch, 0, "empty next-epoch bucket must not retain an epoch");
        assertEq(nextDeltaStake, amount + additionalAmount, "same-epoch delay-window delegations should merge");
        assertEq(nextDeltaEpoch, epochBefore + 2, "delay window must use the two-epoch bucket");
    }

    function test_ShMonad_DelayWindowUndelegateRequiresExtraEpochs() public {
        uint64 valId = validatorIds[1];
        address delegator = users[1];
        uint256 amount = 18 ether;

        vm.deal(delegator, START_BAL);
        vm.prank(delegator);
        stakingMock.delegate{ value: amount }(valId);
        _advanceEpoch(false);

        stakingMock.harnessSyscallSnapshot();
        _advanceEpoch(true);
        (uint64 delayEpoch,) = stakingMock.getEpoch();

        uint8 withdrawalId = 7;
        vm.prank(delegator);
        stakingMock.undelegate(valId, amount, withdrawalId);

        (uint256 wAmount,, uint64 wEpoch) = stakingMock.getWithdrawalRequest(valId, delegator, withdrawalId);
        assertEq(wAmount, amount, "withdrawal request should capture full position");
        assertEq(wEpoch, delayEpoch + 2, "deactivation epoch should skip an extra round during delay");

        vm.prank(delegator);
        vm.expectRevert(MockMonadStakingPrecompile.WithdrawalNotReady.selector);
        stakingMock.withdraw(valId, withdrawalId);

        _advanceEpoch(false);
        vm.prank(delegator);
        vm.expectRevert(MockMonadStakingPrecompile.WithdrawalNotReady.selector);
        stakingMock.withdraw(valId, withdrawalId);

        _advanceEpoch(false);
        vm.prank(delegator);
        vm.expectRevert(MockMonadStakingPrecompile.WithdrawalNotReady.selector);
        stakingMock.withdraw(valId, withdrawalId);

        _advanceEpoch(false);
        vm.prank(delegator);
        stakingMock.withdraw(valId, withdrawalId);
    }

    function test_ShMonad_ScheduledStakeDoesNotEarnPriorRewards() public {
        if (!useLocalMode) vm.skip(true);

        uint64 valId = validatorIds[2];
        address delegator = users[2];
        uint256 baseAmount = 12 ether;

        vm.deal(delegator, START_BAL);
        vm.prank(delegator);
        stakingMock.delegate{ value: baseAmount }(valId);
        _advanceEpoch(false);

        uint256 reward = 6 ether;
        vm.deal(address(this), reward);
        stakingMock.harnessSyscallReward{ value: reward }(valId, reward);

        (,,,,,, uint256 consensusStake,,,,,) = stakingMock.getValidator(valId);
        uint256 expectedReward = reward * baseAmount / consensusStake;

        uint256 scheduledAmount = 4 ether;
        vm.deal(delegator, START_BAL);
        vm.prank(delegator);
        stakingMock.delegate{ value: scheduledAmount }(valId);

        uint256 balanceBefore = delegator.balance;
        vm.prank(delegator);
        stakingMock.claimRewards(valId);
        uint256 realized = delegator.balance - balanceBefore;
        assertEq(realized, expectedReward, "scheduled stake should not dilute prior rewards");
    }

    function test_ShMonad_ExternalRewardRequiresConsensus() public {
        address coinbase = makeAddr("ScenarioNoStake");
        uint64 valId = stakingMock.registerValidator(coinbase);

        uint256 rewardUnit = 1 ether;
        vm.deal(address(this), rewardUnit);
        vm.expectRevert(MockMonadStakingPrecompile.NotInValidatorSet.selector);
        stakingMock.externalReward{ value: rewardUnit }(valId);

        uint256 stakeAmount = stakingMock.ACTIVE_VALIDATOR_STAKE();
        vm.deal(coinbase, stakeAmount);
        vm.prank(coinbase);
        stakingMock.delegate{ value: stakeAmount }(valId);
        _advanceEpoch(false);

        vm.deal(address(this), rewardUnit);
        stakingMock.externalReward{ value: rewardUnit }(valId);
    }

    function test_ShMonad_AuthWithdrawnClearsNextEpoch() public {
        address coinbase = makeAddr("ScenarioAuth");
        uint64 valId = stakingMock.registerValidator(coinbase);

        (, uint64 flags,, , , , , , , , ,) = stakingMock.getValidator(valId);
        assertEq(flags & 2, 2, "new validator starts withdrawn");

        uint256 authStake = stakingMock.MIN_VALIDATE_STAKE();
        vm.deal(coinbase, authStake);
        vm.prank(coinbase);
        stakingMock.delegate{ value: authStake }(valId);

        _advanceEpoch(false);
        (, flags,, , , , , , , , ,) = stakingMock.getValidator(valId);
        assertEq(flags & 2, 0, "flag stays cleared after activation");
    }

    function test_ShMonad_CompoundSettlesRewardsBeforeRedelegation() public {
        uint64 valId = validatorIds[3];
        address delegator = users[3];
        uint256 amount = 9 ether;

        vm.deal(delegator, START_BAL);
        vm.prank(delegator);
        stakingMock.delegate{ value: amount }(valId);
        _advanceEpoch(false);

        uint256 reward = 3 ether;
        vm.deal(address(this), reward);
        stakingMock.harnessSyscallReward{ value: reward }(valId, reward);

        (uint64 epochBefore,) = stakingMock.getEpoch();

        vm.prank(delegator);
        stakingMock.compound(valId);

        (uint256 stake, , , uint256 deltaStake2, , uint64 deltaEpoch2,) = stakingMock.getDelegator(valId, delegator);
        assertEq(stake, amount, "principal should remain while rewards are scheduled");
        assertGt(deltaStake2, 0, "redelegated rewards should be scheduled");
        assertEq(deltaEpoch2, epochBefore + 1, "compound should target the next epoch");
    }

    function test_ShMonad_PartialCrank_MixedRewards_AtomicAndTraditionalUnstake() public {
        if (!useLocalMode) vm.skip(true);

        address A = users[0];
        address B = users[1];
        address C = users[2];

        uint256 aDeposit = 6_500 ether;
        uint256 bDeposit = 3_000 ether;
        uint256 cDeposit = 500 ether;
        uint256 aShares = _deposit(A, aDeposit);
        uint256 bShares = _deposit(B, bDeposit);
        uint256 cShares = _deposit(C, cDeposit);

        uint256 supply = scenarioShMonad.totalSupply();
        assertApproxEqRel(aShares * 1e18 / supply, 0.65e18, 1e15, "A ~65% of shares");
        assertApproxEqRel(bShares * 1e18 / supply, 0.30e18, 1e15, "B ~30% of shares");
        assertApproxEqRel(cShares * 1e18 / supply, 0.05e18, 1e15, "C ~5% of shares");

        uint256[5] memory weights = [uint256(60), 20, 10, 8, 2];
        uint256 unit = 5 ether;
        for (uint256 epochBoost = 0; epochBoost < 2; ++epochBoost) {
            for (uint256 i = 0; i < 5; ++i) {
                uint256 amt = weights[i] * unit;
                uint256 feeRate = 1e17;
                address coinbase = validatorCoinbases[i];
                vm.coinbase(coinbase);
                if (users[0].balance < amt) vm.deal(users[0], amt);
                vm.prank(users[0]);
                scenarioShMonad.sendValidatorRewards{ value: amt }(validatorIds[i], feeRate);
                vm.coinbase(address(0));
            }
            vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
            stakingMock.harnessSyscallOnEpochChange(false);
            while (!scenarioShMonad.crank()) {}
        }

        vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
        stakingMock.harnessSyscallOnEpochChange(false);
        while (!scenarioShMonad.crank()) {}

        (uint128 stakedBefore,) = scenarioShMonad.getWorkingCapital();
        assertGt(stakedBefore, 0, "expect non-zero staked capital before partial-crank scenario");

        {
            uint256[5] memory weightsCheck = [uint256(60), 20, 10, 8, 2];
            uint256 totalWeight = 100;
            uint256 totalTarget;
            uint256[5] memory targets;
            for (uint256 i = 0; i < 5; i++) {
                Epoch memory eLast = scenarioShMonad.exposeValidatorEpochLast(validatorCoinbases[i]);
                targets[i] = eLast.targetStakeAmount;
                totalTarget += eLast.targetStakeAmount;
            }

            assertGt(totalTarget, 0, "total target stake should be positive");

            for (uint256 i = 0; i < 5; i++) {
                uint256 ratioScaled = targets[i] * 1e18 / totalTarget;
                uint256 expectedScaled = weightsCheck[i] * 1e18 / totalWeight;
                assertApproxEqRel(ratioScaled, expectedScaled, 5e16, "stake ratio should follow weighted rewards");
            }
        }

        _ensureExactlyFirstNCrankedAmongFirstFive(5);

        uint256 boost1 = 0.9 ether;
        uint256 boost5 = 0.7 ether;
        uint256 reward2 = 1.1 ether;
        uint256 reward6 = 0.6 ether;

        (uint128 liabRewardsBefore,,) = scenarioShMonad.globalLiabilities();
        (, uint128 reservedBeforeRewardsSnapshot) = scenarioShMonad.getWorkingCapital();

        _boostYieldTo(boost1, A);
        _boostYieldTo(boost5, C);

        vm.deal(address(this), reward2 + reward6);
        _sendValidatorRewards(1, reward2, address(this));
        _sendValidatorRewards(5, reward6, address(this));

        (uint128 liabRewardsAfterInj,,) = scenarioShMonad.globalLiabilities();
        (, uint128 reservedAfterRewardsSnapshot) = scenarioShMonad.getWorkingCapital();
        uint256 deltaLiab = uint256(liabRewardsAfterInj) - uint256(liabRewardsBefore);
        uint256 deltaRes = uint256(reservedAfterRewardsSnapshot) - uint256(reservedBeforeRewardsSnapshot);

        (, , , , uint16 boostCommissionBps,) = scenarioShMonad.getAdminValues();
        uint256 fee1 = reward2 * VALIDATOR_FEE_RATE / SCALE;
        uint256 com1 = fee1 * boostCommissionBps / 10_000;
        uint256 payout1 = reward2 - fee1 - com1;
        uint256 fee6 = reward6 * VALIDATOR_FEE_RATE / SCALE;
        uint256 com6 = fee6 * boostCommissionBps / 10_000;
        uint256 payout6 = reward6 - fee6 - com6;
        uint256 expectedLiabDelta = payout1 + payout6;

        assertApproxEqAbs(deltaLiab, expectedLiabDelta, 1e12, "rewards payable should reflect injected payouts");
        assertEq(deltaLiab, deltaRes, "reserved amount tracks rewards payable 1:1 immediately");

        uint256 liqBefore = scenarioShMonad.getCurrentLiquidity();
        uint256 maxNetForB = scenarioShMonad.maxWithdraw(B);
        require(maxNetForB > 0, "atomic pool must expose some liquidity for B");
        uint256 targetNet = maxNetForB;
        uint256 bBalBefore = B.balance;
        vm.prank(B);
        scenarioShMonad.withdraw(targetNet, B, B);
        assertEq(B.balance - bBalBefore, targetNet, "B receives the requested net assets");

        (uint128 stakedBeforeRequest,) = scenarioShMonad.getWorkingCapital();
        uint256 tvlNow = scenarioShMonad.totalAssets();
        uint256 aRequestedNet = tvlNow * 30 / 100;
        uint256 aRequestedShares = scenarioShMonad.convertToShares(aRequestedNet);
        aRequestedNet = scenarioShMonad.convertToAssets(aRequestedShares);
        (, uint128 creditsBefore) = scenarioShMonad.exposeGlobalAssetsCurrent();
        (, uint128 redemptionsBefore,) = scenarioShMonad.globalLiabilities();

        vm.prank(A);
        uint64 completionEpoch = scenarioShMonad.requestUnstake(aRequestedShares);

        uint64 internalEpochAfterRequest = scenarioShMonad.getInternalEpoch();
        assertGe(completionEpoch, internalEpochAfterRequest + 1, "completion epoch should be in the future");
        (, uint128 creditsAfter) = scenarioShMonad.exposeGlobalAssetsCurrent();
        (, uint128 redemptionsAfter,) = scenarioShMonad.globalLiabilities();
        assertEq(
            uint256(creditsAfter) - creditsBefore,
            aRequestedNet,
            "queueForUnstake increases by requested net"
        );
        assertEq(
            uint256(redemptionsAfter) - uint256(redemptionsBefore),
            aRequestedNet,
            "redemptions payable increases by requested net"
        );

        while (!scenarioShMonad.crank()) {}

        (uint128 liabRewardsAfterFinish,,) = scenarioShMonad.globalLiabilities();
        (, uint128 reservedAfterFinish) = scenarioShMonad.getWorkingCapital();
        assertEq(liabRewardsAfterFinish, liabRewardsAfterInj, "rewards payable should not change within same epoch");
        assertEq(reservedAfterFinish, reservedAfterRewardsSnapshot, "reserved unchanged within same epoch");

        _advanceEpoch(false);
        uint256 liqAfter = scenarioShMonad.getCurrentLiquidity();
        assertLt(liqAfter, liqBefore, "atomic pool liquidity should decrease after Bs withdraw");

        while (scenarioShMonad.getInternalEpoch() < completionEpoch) {
            _advanceEpoch(false);
        }

        (uint128 stakedAtCompletion, uint128 reservedAtCompletion) = scenarioShMonad.getWorkingCapital();
        (, uint128 redemptionsAtCompletion,) = scenarioShMonad.globalLiabilities();
        assertGe(
            reservedAtCompletion,
            redemptionsAtCompletion,
            "reserves should be sufficient to cover pending redemptions at completion"
        );
        assertLe(stakedAtCompletion, stakedBeforeRequest, "stake should not exceed pre-request level at completion");

        uint256 aBalBefore = A.balance;
        vm.prank(A);
        scenarioShMonad.completeUnstake();

        uint256 aNetOut = A.balance - aBalBefore;
        assertEq(aNetOut, aRequestedNet, "A receives the requested net assets upon completion");

        (uint128 stakedAfter, uint128 reservedAfter) = scenarioShMonad.getWorkingCapital();
        (, uint128 redemptionsAfterFinal,) = scenarioShMonad.globalLiabilities();
        assertEq(redemptionsAfterFinal, redemptionsAtCompletion - uint128(aRequestedNet), "liabilities reduced");
        assertEq(reservedAtCompletion - reservedAfter, aRequestedNet, "reserves consumed by redemption");
        assertLt(stakedAfter, stakedBeforeRequest, "staked capital should decrease net after large withdrawal");

        assertEq(scenarioShMonad.balanceOf(C), cShares, "Cs shares unchanged");
        assertLt(scenarioShMonad.balanceOf(A), aShares, "A burned shares on requestUnstake");
        assertLt(scenarioShMonad.balanceOf(B), bShares, "B burned shares on atomic withdraw");
    }
}
