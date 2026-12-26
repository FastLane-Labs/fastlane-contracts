// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadEvents } from "../../src/shmonad/Events.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { RAY, SCALE } from "../../src/shmonad/Constants.sol";
import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";

contract AtomicUnstakePoolTest is ShMonadBaseTest, ShMonadEvents {
    address public alice;
    address public bob;
    address public charlie;
    TestShMonad internal testShMonad;

    uint256 public constant INITIAL_BALANCE = 1000 ether;

    function setUp() public override {
        alice = makeAddr("alice");
        bob = makeAddr("bob");
        charlie = makeAddr("charlie");

        vm.deal(alice, INITIAL_BALANCE);
        vm.deal(bob, INITIAL_BALANCE);
        vm.deal(charlie, INITIAL_BALANCE);

        super.setUp();
        testShMonad = TestShMonad(payable(address(shMonad)));
    }

    function _setAtomicLiquidityFixture(uint128 allocatedAmount, uint128 distributedAmount) internal {
        // Fork state can carry live current-epoch revenue. The liquidity helpers intentionally offset utilized
        // atomic liquidity by unallocated revenue, so normalize that independent input for deterministic unit checks.
        testShMonad.harnessSetGlobalRevenue(0, 0);
        testShMonad.harnessSetAtomicCapital(allocatedAmount, distributedAmount);
    }

    function test_AtomicUnstakePool_setPoolTargetLiquidityPercentage_revertAbove100() public {
        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.TargetLiquidityCannotExceed100Percent.selector);
        shMonad.setPoolTargetLiquidityPercentage(SCALE + 1);
    }

    function test_AtomicUnstakePool_setPoolTargetLiquidityPercentage_accepts100AndBelow() public {
        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(SCALE);
        shMonad.setPoolTargetLiquidityPercentage(SCALE - 1);
        vm.stopPrank();
    }

    function test_AtomicUnstakePool_baseAndSlopeAccessors() public {
        uint256 slopeRay = 12e24; // 1.2%
        uint256 interceptRay = 3e24; // 0.3%

        vm.prank(deployer);
        shMonad.setUnstakeFeeCurve(slopeRay, interceptRay);

        assertEq(shMonad.yInterceptRay(), interceptRay, "y intercept accessor must expose intercept");
        assertEq(shMonad.slopeRateRay(), slopeRay, "slope accessor must expose slope");

        (uint256 storedSlope, uint256 storedIntercept) = shMonad.getFeeCurveParams();
        assertEq(storedSlope, slopeRay, "stored slope mismatch");
        assertEq(storedIntercept, interceptRay, "stored intercept mismatch");
    }

    function test_AtomicUnstakePool_setUnstakeFeeCurve_revertsWhenInterceptExceedsRay() public {
        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.YInterceptExceedsRay.selector);
        shMonad.setUnstakeFeeCurve(0, RAY + 1);
    }

    function test_AtomicUnstakePool_setUnstakeFeeCurve_revertsWhenSlopeExceedsRay() public {
        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.SlopeRateExceedsRay.selector);
        shMonad.setUnstakeFeeCurve(RAY + 1, 0);
    }

    function test_AtomicUnstakePool_setUnstakeFeeCurve_revertsWhenFullUtilizationExceedsRay() public {
        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.FeeCurveFullUtilizationExceedsRay.selector);
        shMonad.setUnstakeFeeCurve(RAY, 1);
    }

    function test_AtomicUnstakePool_getCurrentLiquidity_returnsAvailableAllocation() public {
        _setAtomicLiquidityFixture(10 ether, 7 ether);
        assertEq(shMonad.getCurrentLiquidity(), 3 ether, "liquidity should equal allocated minus utilized");

        testShMonad.harnessSetGlobalRevenue(0, 2 ether);
        assertEq(shMonad.getCurrentLiquidity(), 5 ether, "unallocated current revenue offsets utilized liquidity");
    }

    function test_AtomicUnstakePool_getCurrentLiquidity_returnsZeroWhenUnallocated() public {
        _setAtomicLiquidityFixture(0, 0);

        assertEq(shMonad.getCurrentLiquidity(), 0, "zero allocation should expose no liquidity");
    }

    function test_AtomicUnstakePool_getCurrentUnstakeFeeRate_zeroAllocationUsesFullUtilization() public {
        uint256 slopeRay = 2e24;
        uint256 interceptRay = 1e24;

        vm.prank(deployer);
        shMonad.setUnstakeFeeCurve(slopeRay, interceptRay);
        _setAtomicLiquidityFixture(0, 0);

        assertEq(
            shMonad.getCurrentUnstakeFeeRateRay(),
            slopeRay + interceptRay,
            "zero allocation should price as full utilization"
        );
    }

    function test_AtomicUnstakePool_getPendingTargetLiquidity_scalesPendingTarget() public {
        _setAtomicLiquidityFixture(100 ether, 0);
        uint256 currentTarget = shMonad.getTargetLiquidity();
        uint256 oldScaledTarget = testShMonad.scaledTargetLiquidityPercentage();
        assertGt(oldScaledTarget, 0, "fixture should initialize a nonzero target percentage");

        assertEq(
            shMonad.getPendingTargetLiquidity(),
            currentTarget,
            "no pending update should return current target liquidity"
        );

        uint256 newScaledTarget = oldScaledTarget / 2;
        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(newScaledTarget);

        assertEq(
            shMonad.getPendingTargetLiquidity(),
            currentTarget * newScaledTarget / oldScaledTarget,
            "pending target should scale current target by new/old percent"
        );
    }

    function test_AtomicUnstakePool_getPendingTargetLiquidity_returnsZeroWhenOldTargetIsZero() public {
        vm.prank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(SCALE / 10);
        testShMonad.harnessSetTargetLiquidityPercentageBps(0);
        _setAtomicLiquidityFixture(100 ether, 0);

        assertEq(
            shMonad.getPendingTargetLiquidity(),
            0,
            "BPS down-rounding to zero old target should return zero pending liquidity"
        );
    }

    function test_AtomicUnstakePool_getGrossAndFeeFromNetAssets_clampsToLiquidity() public {
        _setAtomicLiquidityFixture(10 ether, 9 ether);

        (uint256 grossAssets, uint256 feeAssets) = testShMonad.getGrossAndFeeFromNetAssets(1 ether);
        assertEq(grossAssets - feeAssets, 1 ether, "gross minus fee should satisfy requested net liquidity");
        assertGt(feeAssets, 0, "withdrawal should include an atomic fee");

        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.InsufficientPoolLiquidity.selector, 1 ether + 1, 1 ether)
        );
        testShMonad.getGrossAndFeeFromNetAssets(1 ether + 1);
    }

    function test_AtomicUnstakePool_atomicUtilization_and_FeeRate() public {
        uint256 util = shMonad.getAtomicUtilizationWad();
        assertLe(util, 1e18, "utilization must be <= 1e18");

        (uint256 mRay, uint256 cRay) = shMonad.getFeeCurveParams();
        uint256 feeRate = shMonad.getCurrentUnstakeFeeRateRay();
        uint256 yMax = cRay + mRay;
        if (yMax > 1e27) yMax = 1e27;

        assertLe(feeRate, yMax, "fee rate must be <= capped max");
        assertGe(feeRate, cRay, "fee rate must be >= intercept");
    }

    function test_AtomicUnstakePool_atomicPoolUtilization_tuple() public {
        (uint256 utilized, uint256 allocated, uint256 available, uint256 utilWad) =
            shMonad.getAtomicPoolUtilization();

        if (allocated == 0) {
            assertEq(utilized, 0, "no allocation implies zero utilized");
            assertEq(available, 0, "no allocation implies zero available");
            assertEq(utilWad, 0, "no allocation implies zero utilization");
            return;
        }

        assertEq(allocated, utilized + available, "allocated must split into utilized + available");
        assertLe(utilWad, 1e18, "utilization must be <= 1e18");
    }
}
