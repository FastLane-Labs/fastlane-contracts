// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { FixedPointMathLib as Math } from "@solady/utils/FixedPointMathLib.sol";

import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { SCALE, SHMONAD_VALIDATOR_DEACTIVATION_PERIOD } from "../../src/shmonad/Constants.sol";
import { CircuitBreakerLib as CBLib } from "../../src/shmonad/libraries/CircuitBreakerLib.sol";
import { ShMonadValidatorTest } from "../base/ShMonadTestHelpers.t.sol";

contract PooledShareRateCircuitBreakerTest is ShMonadValidatorTest {
    uint256 internal constant VIRTUAL_SHARES = 1;

    address internal alice;
    address internal bob;

    function setUp() public override {
        super.setUp();

        alice = makeAddr("alice");
        bob = makeAddr("bob");

        vm.deal(alice, 1_000 ether);
        vm.deal(bob, 1_000 ether);
        vm.coinbase(address(0));

        vm.prank(deployer);
        shMonad.setUnstakeFeeCurve(0, 0);
    }

    function test_PooledShareRateBreaker_allowsUndefinedRateWhenSupplyIsZero() public {
        if (!useLocalMode) vm.skip(true);

        uint256 deployerShares = shMonad.balanceOf(deployer);

        shMonad.harnessPooledShareRateUnsafeBurn(deployer, deployerShares);

        assertEq(shMonad.totalSupply(), 0, "precondition: empty pooled share supply");
        uint256 equityBefore = shMonad.exposeTotalAssets(false);

        vm.prank(alice);
        shMonad.deposit{ value: 1 ether }(1 ether, alice);

        assertGe(shMonad.exposeTotalAssets(false), equityBefore, "zero-supply operation should not reduce equity");
    }

    function test_PooledShareRateBreaker_revertsOnGuardedDilution() public {
        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        uint256 previousEquity = shMonad.exposeTotalAssets(false);
        uint256 previousSupply = shMonad.totalSupply();
        uint256 unsafeShares = 1 ether;

        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.CBPooledShareRate.selector,
                previousEquity,
                previousSupply,
                previousEquity,
                previousSupply + unsafeShares
            )
        );
        shMonad.harnessPooledShareRateUnsafeMint(bob, unsafeShares);
    }

    function test_PooledShareRateBreaker_allowsSubWeiVirtualRoundingDust() public pure {
        assertTrue(
            CBLib.isNonDecreasingRate({
                previousAssets: 3 ether,
                previousShares: 1 ether,
                nextAssets: 103 ether,
                nextShares: 34_333_333_333_333_333_355,
                virtualShares: VIRTUAL_SHARES
            })
        );
    }

    function test_PooledShareRateBreaker_allowsVirtualRatePreservingDepositThatLowersRealRate() public pure {
        uint256 previousEquity = 120 ether;
        uint256 previousSupply = 20 ether;
        uint256 depositAmount = 1000 ether;
        uint256 mintedShares = Math.mulDiv(depositAmount, previousSupply + VIRTUAL_SHARES, previousEquity + 1);
        uint256 nextEquity = previousEquity + depositAmount;
        uint256 nextSupply = previousSupply + mintedShares;

        assertEq(mintedShares, 166_666_666_666_666_666_673);
        assertFalse(
            _isRealNonDecreasingRate(previousEquity, previousSupply, nextEquity, nextSupply),
            "precondition: old real-rate breaker would reject"
        );
        assertTrue(
            CBLib.isNonDecreasingRate({
                previousAssets: previousEquity,
                previousShares: previousSupply,
                nextAssets: nextEquity,
                nextShares: nextSupply,
                virtualShares: VIRTUAL_SHARES
            }),
            "virtual-offset rate is preserved"
        );
    }

    function test_PooledShareRateBreaker_saturatesPayablePreSnapshotWhenPooledEquityIsZero() public {
        shMonad.harnessSetIsolatedTotalAssets(type(uint128).max);
        assertEq(shMonad.exposeTotalAssets(false), 0, "precondition: pooled equity is saturated to zero");

        vm.prank(alice);
        shMonad.harnessPooledShareRateNoopPayable{ value: 1 ether }();
    }

    function testFuzz_PooledShareRateBreaker_depositKeepsRate(uint96 amountRaw) public {
        uint256 amount = bound(uint256(amountRaw), 1 wei, 1_000 ether);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(alice);
        shMonad.deposit{ value: amount }(amount, alice);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function testFuzz_PooledShareRateBreaker_mintKeepsRate(uint96 sharesRaw) public {
        uint256 shares = bound(uint256(sharesRaw), 1 wei, 1_000 ether);
        uint256 assets = shMonad.previewMint(shares);
        vm.assume(assets <= alice.balance);

        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(alice);
        shMonad.mint{ value: assets }(shares, alice);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function testFuzz_PooledShareRateBreaker_withdrawKeepsRate(uint96 depositRaw, uint96 withdrawRaw) public {
        uint256 depositAmount = bound(uint256(depositRaw), 1 ether, 1_000 ether);

        vm.prank(alice);
        shMonad.deposit{ value: depositAmount }(depositAmount, alice);

        _seedAtomicLiquidity(depositAmount);

        uint256 maxWithdraw = shMonad.maxWithdraw(alice);
        uint256 withdrawAmount = bound(uint256(withdrawRaw), 1 wei, maxWithdraw);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(alice);
        shMonad.withdraw(withdrawAmount, alice, alice);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function testFuzz_PooledShareRateBreaker_redeemKeepsRate(uint96 depositRaw, uint96 redeemRaw) public {
        uint256 depositAmount = bound(uint256(depositRaw), 1 ether, 1_000 ether);

        vm.prank(alice);
        shMonad.deposit{ value: depositAmount }(depositAmount, alice);

        _seedAtomicLiquidity(depositAmount);

        uint256 redeemShares = bound(uint256(redeemRaw), 1 wei, shMonad.maxRedeem(alice));
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(alice);
        shMonad.redeem(redeemShares, alice, alice);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function testFuzz_PooledShareRateBreaker_requestUnstakeKeepsRate(uint96 amountRaw, uint96 sharesRaw) public {
        uint256 amount = bound(uint256(amountRaw), 1 ether, 1_000 ether);

        vm.prank(alice);
        shMonad.deposit{ value: amount }(amount, alice);

        uint256 shares = bound(uint256(sharesRaw), 1 wei, shMonad.balanceOf(alice));
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(alice);
        shMonad.requestUnstake(shares);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function testFuzz_PooledShareRateBreaker_zeroYieldConversionKeepsRate(
        uint96 depositRaw,
        uint96 zeroYieldRaw
    )
        public
    {
        uint256 depositAmount = bound(uint256(depositRaw), 1 ether, 1_000 ether);
        uint256 zeroYieldAmount = bound(uint256(zeroYieldRaw), 1 wei, 1_000 ether);

        vm.prank(alice);
        shMonad.deposit{ value: depositAmount }(depositAmount, alice);

        vm.prank(bob);
        shMonad.depositToZeroYieldTranche{ value: zeroYieldAmount }(zeroYieldAmount, bob);

        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.convertZeroYieldTrancheToShares(zeroYieldAmount, bob);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_nativeBoostYieldKeepsRate() public {
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.boostYield{ value: 3 ether }(bob);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_validatorRewardsKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = _activeValidatorId("share-rate-validator-rewards");
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.sendValidatorRewards{ value: 4 ether }(validatorId, SCALE / 4);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_zeroYieldDepositKeepsRate() public {
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.depositToZeroYieldTranche{ value: 5 ether }(5 ether, bob);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_completeUnstakeKeepsRate() public {
        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        uint256 shares = shMonad.balanceOf(alice) / 2;
        uint256 amount = shMonad.previewUnstake(shares);
        vm.prank(alice);
        uint64 completionEpoch = shMonad.requestUnstake(shares);

        shMonad.setInternalEpoch(completionEpoch);
        // Keep fork-mode state intact: back the matured request with atomic liquidity instead of replacing live
        // working-capital buckets that may already include mainnet liabilities.
        _seedAtomicLiquidity(amount);

        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 balanceBefore = alice.balance;

        vm.prank(alice);
        shMonad.completeUnstake();

        assertEq(alice.balance - balanceBefore, amount, "traditional completion should pay matured amount");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_depositIsolatedKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = _activeValidatorId("share-rate-isolated-deposit");
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.depositIsolated{ value: 6 ether }(validatorId, 6 ether, bob);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_requestUnstakeIsolatedKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        uint64 validatorId = _activeValidatorId("share-rate-isolated-request");
        vm.prank(bob);
        uint256 shares = shMonad.depositIsolated{ value: 6 ether }(validatorId, 6 ether, bob);

        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        shMonad.requestUnstakeIsolated(validatorId, shares);

        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_completeUnstakeIsolatedKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        (uint64 validatorId, uint256 amount) = _prepareIsolatedCompletion("share-rate-isolated-complete", bob, 6 ether);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 balanceBefore = bob.balance;

        vm.prank(bob);
        shMonad.completeUnstakeIsolated(validatorId);

        assertEq(bob.balance - balanceBefore, amount, "isolated completion should pay locked amount");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_completeUnstakeIsolatedForKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        (uint64 validatorId, uint256 amount) =
            _prepareIsolatedCompletion("share-rate-isolated-complete-for", bob, 6 ether);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 bobBalanceBefore = bob.balance;
        uint256 aliceBalanceBefore = alice.balance;

        vm.prank(alice);
        uint256 completed = shMonad.completeUnstakeIsolatedFor(validatorId, bob);

        assertEq(completed, amount, "permissionless completion should return locked amount");
        assertEq(bob.balance - bobBalanceBefore, amount, "permissionless completion should pay owner");
        assertEq(alice.balance - aliceBalanceBefore, 0, "permissionless completion should not pay caller");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_claimDeactivatedIsolatedKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        (uint64 validatorId, uint256 shares, uint256 amount) =
            _prepareDeactivatedIsolatedClaim("share-rate-isolated-claim", bob, 6 ether);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 balanceBefore = bob.balance;

        vm.prank(bob);
        uint256 claimed = shMonad.claimDeactivatedIsolated(validatorId, shares, bob);

        assertEq(claimed, amount, "deactivated isolated claim should return idle amount");
        assertEq(bob.balance - balanceBefore, amount, "deactivated isolated claim should pay receiver");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_claimDeactivatedIsolatedForKeepsRate() public {
        if (!useLocalMode) vm.skip(true);

        (uint64 validatorId, uint256 shares, uint256 amount) =
            _prepareDeactivatedIsolatedClaim("share-rate-isolated-claim-for", bob, 6 ether);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 bobBalanceBefore = bob.balance;
        uint256 aliceBalanceBefore = alice.balance;

        vm.prank(alice);
        uint256 claimed = shMonad.claimDeactivatedIsolatedFor(validatorId, shares, bob);

        assertEq(claimed, amount, "permissionless isolated claim should return idle amount");
        assertEq(bob.balance - bobBalanceBefore, amount, "permissionless isolated claim should pay owner");
        assertEq(alice.balance - aliceBalanceBefore, 0, "permissionless isolated claim should not pay caller");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_depositAllowsLargeVirtualPricedDepositAfterBoost() public {
        if (!useLocalMode) vm.skip(true);

        _seedProductionStyleBootstrapState();
        vm.deal(bob, 1_200 ether);
        vm.prank(bob);
        shMonad.boostYield{ value: 100 ether }(bob);

        uint256 depositAmount = 1000 ether;
        uint256 expectedShares = shMonad.previewDeposit(depositAmount);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();
        uint256 nextEquity = previousEquity + depositAmount;
        uint256 nextSupply = previousSupply + expectedShares;

        assertEq(previousEquity, 120 ether, "precondition: boosted equity");
        assertEq(previousSupply, 20 ether, "precondition: production-style bootstrap supply");
        assertEq(expectedShares, 166_666_666_666_666_666_673);
        assertEq(shMonad.maxDeposit(bob), type(uint128).max);
        assertFalse(
            _isRealNonDecreasingRate(previousEquity, previousSupply, nextEquity, nextSupply),
            "precondition: old real-rate breaker would reject"
        );

        vm.prank(bob);
        uint256 mintedShares = shMonad.deposit{ value: depositAmount }(depositAmount, bob);

        assertEq(mintedShares, expectedShares, "deposit should use existing virtual-offset pricing");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function test_PooledShareRateBreaker_depositAndCommitAllowsLargeVirtualPricedDepositAfterBoost() public {
        if (!useLocalMode) vm.skip(true);

        vm.prank(bob);
        uint64 policyId = shMonad.createPolicy(0);

        _seedProductionStyleBootstrapState();
        vm.deal(bob, 1_200 ether);
        vm.prank(bob);
        shMonad.boostYield{ value: 100 ether }(bob);

        uint256 depositAmount = 1000 ether;
        uint256 expectedShares = shMonad.previewDeposit(depositAmount);
        (uint256 previousEquity, uint256 previousSupply) = _pooledRateSnapshot();

        vm.prank(bob);
        uint256 mintedShares = shMonad.depositAndCommit{ value: depositAmount }(policyId, bob, type(uint256).max);

        assertEq(mintedShares, expectedShares, "depositAndCommit should use existing virtual-offset pricing");
        assertEq(shMonad.balanceOfCommitted(policyId, bob), expectedShares, "new shares should be committed");
        _assertPooledVirtualShareRateNotDecreased(previousEquity, previousSupply);
    }

    function _seedAtomicLiquidity(uint256 amount) internal {
        uint256 allocated = Math.min(address(shMonad).balance, amount);
        shMonad.harnessSetAtomicCapital(uint128(allocated), 0);
    }

    function _activeValidatorId(string memory tag) internal returns (uint64 validatorId) {
        (, validatorId) = _ensureActiveValidatorWithId(address(0), tag);
        _advanceUntilValidatorSnapshotReady(validatorId);
    }

    function _advanceUntilValidatorSnapshotReady(uint64 validatorId) internal {
        for (uint256 i = 0; i < 8; ++i) {
            (uint64 validatorDataEpoch,,,,,,) = shMonad.getValidatorData(validatorId);
            if (validatorDataEpoch != 0) return;
            _advanceEpochAndCrank();
        }

        revert("validator snapshot did not initialize");
    }

    function _prepareIsolatedCompletion(
        string memory tag,
        address account,
        uint256 assets
    )
        internal
        returns (uint64 validatorId, uint256 amount)
    {
        validatorId = _activeValidatorId(tag);
        vm.prank(account);
        uint256 shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, account);
        _advanceUntilIsolatedActive(validatorId, assets);

        amount = shMonad.previewRedeemIsolated(validatorId, shares);
        vm.prank(account);
        uint64 completionEpoch = shMonad.requestUnstakeIsolated(validatorId, shares);
        _advanceUntilIsolatedLiquidityReady(validatorId, completionEpoch, amount);
    }

    function _prepareDeactivatedIsolatedClaim(
        string memory tag,
        address account,
        uint256 assets
    )
        internal
        returns (uint64 validatorId, uint256 shares, uint256 amount)
    {
        validatorId = _activeValidatorId(tag);
        vm.prank(account);
        shares = shMonad.depositIsolated{ value: assets }(validatorId, assets, account);
        _advanceUntilIsolatedActive(validatorId, assets);

        vm.prank(deployer);
        shMonad.deactivateValidator(validatorId);
        _advanceUntilIsolatedFullyIdle(validatorId);

        amount = shMonad.previewRedeemIsolated(validatorId, shares);
    }

    function _advanceUntilIsolatedActive(uint64 validatorId, uint256 expectedActiveStake) internal {
        for (uint256 i; i < 8; ++i) {
            (uint120 activeStake, uint120 pendingStake,,,,,,,,,,,) = shMonad.getIsolatedValidatorState(validatorId);
            if (activeStake >= expectedActiveStake && pendingStake == 0) return;
            _advanceEpochAndCrank();
        }
        revert("isolated stake did not activate");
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

    function _pooledRateSnapshot() internal view returns (uint256 equity, uint256 supply) {
        equity = shMonad.exposeTotalAssets(false);
        supply = shMonad.totalSupply();
    }

    function _seedProductionStyleBootstrapState() internal {
        uint256 targetBootstrap = 20 ether;
        uint256 currentEquity = shMonad.exposeTotalAssets(false);
        uint256 currentSupply = shMonad.totalSupply();

        assertEq(currentEquity, currentSupply, "fixture should start at a 1:1 pooled rate");
        assertLe(currentSupply, targetBootstrap, "fixture supply exceeds target bootstrap");

        uint256 topUpAmount = targetBootstrap - currentSupply;
        if (topUpAmount != 0) {
            vm.prank(alice);
            shMonad.deposit{ value: topUpAmount }(topUpAmount, alice);
        }

        assertEq(shMonad.exposeTotalAssets(false), targetBootstrap, "bootstrap equity");
        assertEq(shMonad.totalSupply(), targetBootstrap, "bootstrap supply");
    }

    function _assertPooledVirtualShareRateNotDecreased(uint256 previousEquity, uint256 previousSupply) internal view {
        uint256 nextSupply = shMonad.totalSupply();
        if (previousSupply == 0 || nextSupply == 0) return;

        uint256 nextEquity = shMonad.exposeTotalAssets(false);
        assertTrue(
            CBLib.isNonDecreasingRate(previousEquity, previousSupply, nextEquity, nextSupply, VIRTUAL_SHARES),
            "pooled virtual share rate must not decrease"
        );
    }

    function _isRealNonDecreasingRate(
        uint256 previousEquity,
        uint256 previousSupply,
        uint256 nextEquity,
        uint256 nextSupply
    )
        internal
        pure
        returns (bool)
    {
        if (previousSupply == 0 || nextSupply == 0) return true;

        uint256 normalizedNextEquity = Math.mulDivUp(nextEquity, previousSupply, nextSupply);
        return normalizedNextEquity >= previousEquity || previousEquity - normalizedNextEquity <= 1;
    }
}
