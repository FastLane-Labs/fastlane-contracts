// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadEpochTest } from "../base/ShMonadTestHelpers.t.sol";
import {
    TRADITIONAL_UNSTAKE_MATURED_SLOT,
    TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT,
    WITHDRAWAL_DELAY
} from "../../src/shmonad/Constants.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { UserUnstakeRequest } from "../../src/shmonad/Types.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";

contract TraditionalUnstakeMultiRequestTest is ShMonadEpochTest {
    address internal alice;

    function setUp() public override {
        alice = makeAddr("alice");
        vm.deal(alice, 1_000 ether);
        super.setUp();
    }

    function test_ShMonad_requestUnstake_compactsMaturedRequestsIntoDedicatedBucketOnNextRequest() public {
        _setUpSingleValidatorWithNoAtomicLiquidity();

        vm.prank(alice);
        shMonad.deposit{ value: 200 ether }(200 ether, alice);

        _advanceEpochAndCrank();

        vm.startPrank(alice);
        uint256 firstShares = shMonad.convertToShares(50 ether);
        uint256 firstExpected = shMonad.convertToAssets(firstShares);
        uint64 firstCompletionEpoch = shMonad.requestUnstake(firstShares);

        _advanceEpochAndCrank();

        uint256 secondShares = shMonad.convertToShares(30 ether);
        uint256 secondExpected = shMonad.convertToAssets(secondShares);
        uint64 secondCompletionEpoch = shMonad.requestUnstake(secondShares);
        vm.stopPrank();

        uint64 maturedAggregateEpoch = firstCompletionEpoch > secondCompletionEpoch ? firstCompletionEpoch : secondCompletionEpoch;
        _advanceToInternalEpoch(maturedAggregateEpoch);

        uint256 thirdShares = shMonad.convertToShares(10 ether);
        uint256 thirdExpected = shMonad.convertToAssets(thirdShares);
        vm.prank(alice);
        uint64 thirdCompletionEpoch = shMonad.requestUnstake(thirdShares);

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, 2, "matured requests should compact into a single bucket");
        assertEq(requests[0].amountMon, uint128(firstExpected + secondExpected), "matured amount should aggregate");
        assertEq(
            requests[0].completionEpoch,
            maturedAggregateEpoch,
            "matured bucket should keep the latest merged completion epoch"
        );
        assertEq(requests[1].amountMon, uint128(thirdExpected), "new request should stay separate");
        assertEq(requests[1].completionEpoch, thirdCompletionEpoch, "new request should retain its own completion epoch");

        (uint128 maturedSlotAmount, uint64 maturedSlotEpoch) =
            TestShMonad(payable(address(shMonad))).harnessGetUnstakeRequestSlot(alice, TRADITIONAL_UNSTAKE_MATURED_SLOT);
        assertEq(maturedSlotAmount, uint128(firstExpected + secondExpected), "dedicated matured slot should hold aggregate");
        assertEq(maturedSlotEpoch, maturedAggregateEpoch, "matured slot epoch should match compacted aggregate");

        (uint128 totalAmount, uint64 maxCompletionEpoch) = shMonad.getUnstakeRequest(alice);
        assertEq(totalAmount, uint128(firstExpected + secondExpected + thirdExpected), "summary amount should include every bucket");
        assertEq(maxCompletionEpoch, thirdCompletionEpoch, "summary completion should track the latest active request");
    }

    function test_ShMonad_requestUnstake_fullPendingSlotSetStillAcceptsNewRequest() public {
        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint64 currentInternalEpoch = 100;
        testShMonad.setInternalEpoch(currentInternalEpoch);

        for (uint8 slot; slot < TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT - 1; ++slot) {
            testShMonad.harnessSetUnstakeRequestSlot(alice, slot, 1 ether, currentInternalEpoch + slot + 1);
        }
        testShMonad.harnessSetUnstakeRequestSlot(alice, TRADITIONAL_UNSTAKE_MATURED_SLOT, 2 ether, currentInternalEpoch);

        uint256 sharesToUnstake = 0.25 ether;
        uint256 expectedAmount = shMonad.previewUnstake(sharesToUnstake);

        vm.prank(alice);
        uint64 completionEpoch = shMonad.requestUnstake(sharesToUnstake);

        assertTrue(
            completionEpoch == currentInternalEpoch + WITHDRAWAL_DELAY + 4
                || completionEpoch == currentInternalEpoch + WITHDRAWAL_DELAY + 6,
            "request should merge into one of the existing pending completion buckets"
        );

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT, "slot count should remain bounded");
        assertEq(
            _requestAmountForEpoch(requests, completionEpoch),
            uint128(1 ether + expectedAmount),
            "the request should merge into the matching completion bucket"
        );

        (uint128 totalAmount, uint64 maxCompletionEpoch) = shMonad.getUnstakeRequest(alice);
        assertEq(totalAmount, uint128(9 ether + expectedAmount), "summary amount should include seeded and new requests");
        assertEq(maxCompletionEpoch, currentInternalEpoch + 7, "summary max epoch should remain the latest pending bucket");
    }

    function test_ShMonad_requestUnstake_fullPendingSlotSetWithoutMatchingEpoch_reverts() public {
        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint64 currentInternalEpoch = 100;
        testShMonad.setInternalEpoch(currentInternalEpoch);

        uint64[7] memory occupiedEpochs = [uint64(101), 102, 103, 104, 106, 108, 109];
        for (uint8 slot; slot < occupiedEpochs.length; ++slot) {
            testShMonad.harnessSetUnstakeRequestSlot(alice, slot, 1 ether, occupiedEpochs[slot]);
        }

        uint256 sharesToUnstake = 0.25 ether;
        uint256 balanceBefore = shMonad.balanceOf(alice);
        (uint128 totalAmountBefore, uint64 maxCompletionEpochBefore) = shMonad.getUnstakeRequest(alice);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.NoUnstakeRequestSlotsAvailable.selector, alice, uint256(7)));
        shMonad.requestUnstake(sharesToUnstake);

        assertEq(shMonad.balanceOf(alice), balanceBefore, "share burn should roll back on slot exhaustion");

        (uint128 totalAmountAfter, uint64 maxCompletionEpochAfter) = shMonad.getUnstakeRequest(alice);
        assertEq(totalAmountAfter, totalAmountBefore, "summary amount should remain unchanged after revert");
        assertEq(maxCompletionEpochAfter, maxCompletionEpochBefore, "summary epoch should remain unchanged after revert");
        assertEq(shMonad.getUnstakeRequests(alice).length, 7, "occupied request set should remain unchanged after revert");
    }

    function test_ShMonad_previewRequestUnstake_quotesTimingEvenWhenAccountQueueCannotAccept() public {
        vm.prank(alice);
        shMonad.deposit{ value: 10 ether }(10 ether, alice);

        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint64 currentInternalEpoch = 100;
        testShMonad.setInternalEpoch(currentInternalEpoch);

        uint64[7] memory occupiedEpochs = [uint64(101), 102, 103, 104, 106, 108, 109];
        for (uint8 slot; slot < occupiedEpochs.length; ++slot) {
            testShMonad.harnessSetUnstakeRequestSlot(alice, slot, 1 ether, occupiedEpochs[slot]);
        }

        uint256 sharesToUnstake = 0.25 ether;

        vm.prank(alice);
        uint64 previewedCompletionEpoch = shMonad.previewRequestUnstake(sharesToUnstake);

        assertTrue(
            previewedCompletionEpoch == currentInternalEpoch + WITHDRAWAL_DELAY + 4
                || previewedCompletionEpoch == currentInternalEpoch + WITHDRAWAL_DELAY + 6,
            "preview should return a global timing quote"
        );

        for (uint256 i; i < occupiedEpochs.length; ++i) {
            assertTrue(
                previewedCompletionEpoch != occupiedEpochs[i],
                "previewed epoch should not have an available merge bucket"
            );
        }

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.NoUnstakeRequestSlotsAvailable.selector, alice, uint256(7)));
        shMonad.requestUnstake(sharesToUnstake);
    }

    function test_ShMonad_getUnstakeRequest_exposesLegacyOnlySummary() public {
        uint128 legacyAmount = 12 ether;
        uint64 legacyCompletionEpoch = 123;

        TestShMonad(payable(address(shMonad))).harnessSetLegacyUnstakeRequest(
            alice, legacyAmount, legacyCompletionEpoch
        );

        (uint128 summaryAmount, uint64 summaryCompletionEpoch) = shMonad.getUnstakeRequest(alice);
        assertEq(summaryAmount, legacyAmount, "summary should expose legacy-only amount");
        assertEq(summaryCompletionEpoch, legacyCompletionEpoch, "summary should expose legacy-only completion epoch");
    }

    function test_ShMonad_getUnstakeRequests_sortsUnorderedSlotsByCompletionEpoch() public {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        testShMonad.harnessSetUnstakeRequestSlot(alice, 0, 1 ether, 110);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 1, 2 ether, 105);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 2, 3 ether, 108);

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, 3, "all seeded requests should be returned");
        assertEq(requests[0].amountMon, 2 ether, "earliest request should sort first");
        assertEq(requests[0].completionEpoch, 105, "earliest epoch should sort first");
        assertEq(requests[1].amountMon, 3 ether, "middle request should sort second");
        assertEq(requests[1].completionEpoch, 108, "middle epoch should sort second");
        assertEq(requests[2].amountMon, 1 ether, "latest request should sort last");
        assertEq(requests[2].completionEpoch, 110, "latest epoch should sort last");
    }

    function test_ShMonad_completeUnstake_reportsEarliestPendingCompletionEpoch() public {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        testShMonad.setInternalEpoch(100);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 0, 1 ether, 110);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 1, 2 ether, 105);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 2, 3 ether, 108);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.CompletionEpochNotReached.selector, uint256(100), uint256(105)));
        shMonad.completeUnstake();
    }

    function test_ShMonad_completeUnstake_reportsMigratedLegacyPendingCompletionEpoch() public {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint64 currentInternalEpoch = 100;
        uint64 legacyCompletionEpoch = 106;
        uint128 legacyAmount = 1 ether;

        testShMonad.setInternalEpoch(currentInternalEpoch);
        testShMonad.harnessSetLegacyUnstakeRequest(alice, legacyAmount, legacyCompletionEpoch);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.CompletionEpochNotReached.selector,
                uint256(currentInternalEpoch),
                uint256(legacyCompletionEpoch)
            )
        );
        shMonad.completeUnstake();

        (uint128 legacyAmountAfter, uint64 legacyEpochAfter) = testShMonad.harnessGetLegacyUnstakeRequest(alice);
        assertEq(legacyAmountAfter, legacyAmount, "reverted completion should leave legacy amount unchanged");
        assertEq(legacyEpochAfter, legacyCompletionEpoch, "reverted completion should leave legacy epoch unchanged");
    }

    function test_ShMonad_completeUnstake_drainsPreparedMaturedBucketWithoutRecheckingEpoch() public {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint64 currentInternalEpoch = 100;
        uint64 pendingCompletionEpoch = 105;
        uint64 maturedBucketMetadataEpoch = 111;
        uint128 maturedAmount = 2 ether;
        uint128 pendingAmount = 1 ether;

        testShMonad.setInternalEpoch(currentInternalEpoch);
        testShMonad.harnessSetUnstakeRequestSlot(alice, 0, pendingAmount, pendingCompletionEpoch);
        // Use future epoch metadata to prove completion relies on the prepared slot, not a second epoch scan.
        testShMonad.harnessSetUnstakeRequestSlot(
            alice, TRADITIONAL_UNSTAKE_MATURED_SLOT, maturedAmount, maturedBucketMetadataEpoch
        );
        // Keep the synthetic request set fully backed without discarding live fork accounting buckets.
        _backSyntheticTraditionalRequests(testShMonad, maturedAmount, pendingAmount);

        // After preparation, slot identity is the claimability marker; the epoch is compatibility metadata.
        uint256 balanceBefore = alice.balance;
        vm.prank(alice);
        shMonad.completeUnstake();
        assertEq(alice.balance - balanceBefore, maturedAmount, "prepared matured bucket should be paid");

        (uint128 maturedSlotAmount, uint64 maturedSlotEpoch) =
            testShMonad.harnessGetUnstakeRequestSlot(alice, TRADITIONAL_UNSTAKE_MATURED_SLOT);
        assertEq(maturedSlotAmount, 0, "matured slot should be cleared");
        assertEq(maturedSlotEpoch, 0, "matured slot epoch should be cleared");

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, 1, "future pending request should remain");
        assertEq(requests[0].amountMon, pendingAmount, "future pending amount should remain");
        assertEq(requests[0].completionEpoch, pendingCompletionEpoch, "future pending epoch should remain");

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                ShMonadErrors.CompletionEpochNotReached.selector,
                uint256(currentInternalEpoch),
                uint256(pendingCompletionEpoch)
            )
        );
        shMonad.completeUnstake();
    }

    function test_ShMonad_legacyFutureRequest_migratesSeamlesslyOnNextRequest() public {
        _setUpSingleValidatorWithNoAtomicLiquidity();

        vm.prank(alice);
        shMonad.deposit{ value: 200 ether }(200 ether, alice);

        _advanceEpochAndCrank();

        uint256 firstShares = shMonad.balanceOf(alice) / 4;
        vm.prank(alice);
        uint64 firstCompletionEpoch = shMonad.requestUnstake(firstShares);
        (uint128 firstAmount,) = shMonad.getUnstakeRequest(alice);

        _rewriteSingleRequestAsLegacy(alice, firstAmount, firstCompletionEpoch);

        UserUnstakeRequest[] memory legacyView = shMonad.getUnstakeRequests(alice);
        assertEq(legacyView.length, 1, "getter should expose legacy request before migration");
        assertEq(legacyView[0].amountMon, firstAmount, "legacy request amount should remain visible");
        assertEq(legacyView[0].completionEpoch, firstCompletionEpoch, "legacy request epoch should remain visible");

        _advanceEpochAndCrank();

        uint256 secondShares = shMonad.balanceOf(alice) / 4;
        uint256 secondAmount = shMonad.convertToAssets(secondShares);
        vm.prank(alice);
        uint64 secondCompletionEpoch = shMonad.requestUnstake(secondShares);

        (uint128 legacyAmount, uint64 legacyEpoch) = TestShMonad(payable(address(shMonad))).harnessGetLegacyUnstakeRequest(alice);
        assertEq(legacyAmount, 0, "legacy storage should be cleared after migration");
        assertEq(legacyEpoch, 0, "legacy storage should be cleared after migration");

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, 2, "migrated legacy request should coexist with the new request");
        assertEq(_requestAmountForEpoch(requests, firstCompletionEpoch), firstAmount, "legacy request should survive migration");
        assertEq(
            _requestAmountForEpoch(requests, secondCompletionEpoch),
            uint128(secondAmount),
            "new request should be appended after migration"
        );

        (uint128 totalAmount, uint64 maxCompletionEpoch) = shMonad.getUnstakeRequest(alice);
        assertEq(totalAmount, firstAmount + uint128(secondAmount), "summary amount should remain seamless across migration");
        assertEq(
            maxCompletionEpoch,
            firstCompletionEpoch > secondCompletionEpoch ? firstCompletionEpoch : secondCompletionEpoch,
            "summary max epoch should remain seamless across migration"
        );
    }

    function test_ShMonad_legacyFutureRequest_mergesIntoOccupiedV12BucketOnMigration() public {
        _setUpSingleValidatorWithNoAtomicLiquidity();

        vm.prank(alice);
        shMonad.deposit{ value: 200 ether }(200 ether, alice);

        _advanceEpochAndCrank();

        uint256 legacyShares = shMonad.balanceOf(alice) / 4;
        vm.prank(alice);
        uint64 sharedCompletionEpoch = shMonad.requestUnstake(legacyShares);
        (uint128 legacyAmount,) = shMonad.getUnstakeRequest(alice);

        _rewriteSingleRequestAsLegacy(alice, legacyAmount, sharedCompletionEpoch);

        uint128 seededBucketAmount = 3 ether;
        TestShMonad(payable(address(shMonad))).harnessSetUnstakeRequestSlot(
            alice, 0, seededBucketAmount, sharedCompletionEpoch
        );

        _advanceEpochAndCrank();

        uint256 secondShares = shMonad.balanceOf(alice) / 4;
        uint256 secondAmount = shMonad.convertToAssets(secondShares);
        vm.prank(alice);
        uint64 secondCompletionEpoch = shMonad.requestUnstake(secondShares);
        assertTrue(secondCompletionEpoch != sharedCompletionEpoch, "1-epoch-later request should quote a distinct epoch");

        (uint128 legacyAmountAfter, uint64 legacyEpochAfter) =
            TestShMonad(payable(address(shMonad))).harnessGetLegacyUnstakeRequest(alice);
        assertEq(legacyAmountAfter, 0, "legacy storage should clear after same-epoch migration");
        assertEq(legacyEpochAfter, 0, "legacy storage should clear after same-epoch migration");

        UserUnstakeRequest[] memory requests = shMonad.getUnstakeRequests(alice);
        assertEq(requests.length, 2, "migration should merge into the occupied bucket instead of allocating a new slot");
        assertEq(
            _requestAmountForEpoch(requests, sharedCompletionEpoch),
            seededBucketAmount + legacyAmount,
            "legacy amount should merge into the existing v1.2 bucket"
        );
        assertEq(
            _requestAmountForEpoch(requests, secondCompletionEpoch),
            uint128(secondAmount),
            "new request should keep its own bucket after migration"
        );
    }

    function test_ShMonad_legacyMaturedRequest_migratesAndCompletesSeamlessly() public {
        _setUpSingleValidatorWithNoAtomicLiquidity();

        vm.prank(alice);
        shMonad.deposit{ value: 120 ether }(120 ether, alice);

        _advanceEpochAndCrank();

        uint256 sharesToUnstake = shMonad.balanceOf(alice) / 2;
        vm.prank(alice);
        uint64 completionEpoch = shMonad.requestUnstake(sharesToUnstake);
        (uint128 legacyAmount,) = shMonad.getUnstakeRequest(alice);

        _rewriteSingleRequestAsLegacy(alice, legacyAmount, completionEpoch);
        _advanceToInternalEpoch(completionEpoch);

        uint256 balanceBefore = alice.balance;
        vm.prank(alice);
        shMonad.completeUnstake();
        assertEq(alice.balance - balanceBefore, legacyAmount, "matured legacy request should pay out unchanged");

        (uint128 legacyAmountAfter, uint64 legacyEpochAfter) =
            TestShMonad(payable(address(shMonad))).harnessGetLegacyUnstakeRequest(alice);
        assertEq(legacyAmountAfter, 0, "legacy storage should clear after completion");
        assertEq(legacyEpochAfter, 0, "legacy storage should clear after completion");

        (uint128 summaryAmount, uint64 summaryEpoch) = shMonad.getUnstakeRequest(alice);
        assertEq(summaryAmount, 0, "summary getter should clear after completion");
        assertEq(summaryEpoch, 0, "summary getter should clear after completion");
        assertEq(shMonad.getUnstakeRequests(alice).length, 0, "request array should clear after completion");
    }

    function _rewriteSingleRequestAsLegacy(address account, uint128 amountMon, uint64 completionEpoch) internal {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        for (uint8 slot; slot < TRADITIONAL_UNSTAKE_REQUEST_SLOT_COUNT; ++slot) {
            testShMonad.harnessSetUnstakeRequestSlot(account, slot, 0, 0);
        }
        testShMonad.harnessSetLegacyUnstakeRequest(account, amountMon, completionEpoch);

        uint8 occupiedBitmap = testShMonad.harnessGetUserUnstakesOccupiedBitmap(account);
        assertEq(occupiedBitmap, 0, "new unstake bitmap should be cleared when simulating legacy-only state");
    }

    function _backSyntheticTraditionalRequests(
        TestShMonad testShMonad,
        uint128 maturedAmount,
        uint128 pendingAmount
    )
        internal
    {
        (uint128 stakedBefore, uint128 reservedBefore) = shMonad.getWorkingCapital();
        (uint128 rewardsBefore, uint128 redemptionsBefore,) = shMonad.globalLiabilities();

        uint256 backingAmount = uint256(maturedAmount) + pendingAmount;
        uint256 reservedTarget = uint256(reservedBefore) + maturedAmount;
        uint256 minimumReservedTarget = uint256(rewardsBefore) + maturedAmount;
        if (reservedTarget < minimumReservedTarget) reservedTarget = minimumReservedTarget;
        uint256 redemptionsTarget = uint256(redemptionsBefore) + backingAmount;
        require(reservedTarget <= type(uint128).max, "synthetic reserve overflow");
        require(redemptionsTarget <= type(uint128).max, "synthetic redemptions overflow");

        testShMonad.harnessSetWorkingCapital(stakedBefore, uint128(reservedTarget));
        testShMonad.harnessSetGlobalLiabilities(rewardsBefore, uint128(redemptionsTarget));
        vm.deal(address(shMonad), address(shMonad).balance + backingAmount);
    }

    function _requestAmountForEpoch(
        UserUnstakeRequest[] memory requests,
        uint64 completionEpoch
    )
        internal
        pure
        returns (uint128 amountMon)
    {
        uint256 len = requests.length;
        for (uint256 i = 0; i < len; ++i) {
            if (requests[i].completionEpoch != completionEpoch) continue;
            return requests[i].amountMon;
        }
        revert("request not found");
    }

    function _setUpSingleValidatorWithNoAtomicLiquidity() internal {
        vm.startPrank(deployer);
        shMonad.setPoolTargetLiquidityPercentage(0);
        address validator = makeAddr("validator1");
        uint64 valId = staking.registerValidator(validator);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();
        _activateValidator(validator, valId);
    }

}
