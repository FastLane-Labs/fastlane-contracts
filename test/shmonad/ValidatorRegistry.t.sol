// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { ShMonadEvents } from "../../src/shmonad/Events.sol";
import { Coinbase } from "../../src/shmonad/Coinbase.sol";
import { CoinbaseUpgradeable } from "../../src/shmonad/CoinbaseUpgradeable.sol";
import { ICoinbase } from "../../src/shmonad/interfaces/ICoinbase.sol";
import { IMonadStaking } from "../../src/shmonad/interfaces/IMonadStaking.sol";
import { ValidatorStats, Epoch } from "../../src/shmonad/Types.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import {
    RAY,
    SCALE,
    BPS_SCALE,
    UNKNOWN_VAL_ID,
    UNKNOWN_VAL_ADDRESS,
    FIRST_VAL_ID,
    LAST_VAL_ID,
    SHMONAD_VALIDATOR_DEACTIVATION_PERIOD
} from "../../src/shmonad/Constants.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { LegacyCoinbaseMock } from "../common/mocks/LegacyCoinbaseMock.sol";
import { CoinbaseUpgradeableV2 } from "../common/mocks/CoinbaseUpgradeableV2.sol";
import { CoinbaseUpgradeableBadSchema } from "../common/mocks/CoinbaseUpgradeableBadSchema.sol";

contract FakeCoinbaseInvalidValId {
    function VAL_ID() external pure returns (uint64) {
        return 0;
    }
}

contract FakeCoinbaseRevertingValId {
    function VAL_ID() external pure returns (uint64) {
        revert("VAL_ID/revert");
    }
}

contract FakeCoinbaseRevertingShMonad {
    function VAL_ID() external pure returns (uint64) {
        return 1;
    }

    function SHMONAD() external pure returns (address) {
        revert("SHMONAD/revert");
    }
}

contract ValidatorRegistryTest is ShMonadBaseTest {
    TestShMonad internal testShMonad;

    function setUp() public override {
        super.setUp();
        testShMonad = TestShMonad(payable(address(shMonad)));
    }

    function _crankEpoch() internal {
        staking.harnessSyscallOnEpochChange(false);
        if (!useLocalMode) {
            uint64 internalEpochBefore = shMonad.getInternalEpoch();
            for (uint256 i = 0; i < 4; i++) {
                testShMonad.harnessCrankGlobalOnly();
                if (shMonad.getInternalEpoch() > internalEpochBefore) {
                    return;
                }
            }
            revert("fork: crank did not advance internal epoch");
        }
        while (!shMonad.crank()) {}
    }

    function _crankEpochForValidator(uint64 valId) internal {
        _crankEpoch();
        if (!useLocalMode) {
            testShMonad.harnessCrankValidator(valId);
        }
    }

    // -------------------------------------------------- //
    //                 Coinbase Contract                  
    // -------------------------------------------------- //

    function test_ValidatorRegistry_previewCoinbaseAddress_revertsForInvalidIds() public {
        // Goal: previewCoinbaseAddress should guard against invalid validator IDs (0 and UNKNOWN placeholder)
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(0)));
        shMonad.previewCoinbaseAddress(0);

        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(UNKNOWN_VAL_ID)));
        shMonad.previewCoinbaseAddress(uint64(UNKNOWN_VAL_ID));
    }

    function test_ValidatorRegistry_previewCoinbaseAddress_matchesAddValidatorDeployment() public {
        // Goal: Deterministic deployment via CREATE2 – addValidator(valId) returns the previewed address
        address validator = makeAddr("coinbasePredictor");
        uint64 valId = staking.registerValidator(validator);

        address predicted = shMonad.previewCoinbaseAddress(valId);

        vm.startPrank(deployer);
        address deployed = shMonad.addValidator(valId);
        vm.stopPrank();

        assertEq(deployed, predicted, "CREATE2 predicted address should match deployed");
        assertGt(deployed.code.length, 0, "coinbase should be a deployed contract");

        ICoinbase coinbase = ICoinbase(deployed);
        assertEq(coinbase.VAL_ID(), valId, "VAL_ID should decode from immutable args");
        assertEq(coinbase.SHMONAD(), address(shMonad), "SHMONAD should decode from immutable args");
        assertEq(coinbase.SELF(), deployed, "SELF should return coinbase proxy address");
    }

    function test_ValidatorRegistry_addValidator_linksMappingBothWays() public {
        // Goal: After addValidator(valId), both mappings are established:
        // - getValidatorCoinbase(valId) -> coinbase
        // - getValidatorIdForCoinbase(coinbase) -> valId
        address validator = makeAddr("coinbaseMapping");
        uint64 valId = staking.registerValidator(validator);

        vm.startPrank(deployer);
        address coinbase = shMonad.addValidator(valId);
        vm.stopPrank();

        assertEq(shMonad.getValidatorCoinbase(valId), coinbase, "valId -> coinbase mapping should be set");
        assertEq(shMonad.getValidatorIdForCoinbase(coinbase), valId, "coinbase -> valId mapping should be set");
    }

    function test_ValidatorRegistry_beaconViews_areInitialized() public view {
        address beacon = shMonad.getCoinbaseBeacon();
        address implementation = shMonad.getCoinbaseBeaconImplementation();

        assertTrue(beacon != address(0), "coinbase beacon should be initialized");
        assertTrue(implementation != address(0), "coinbase implementation should be initialized");
    }

    function test_ValidatorRegistry_upgradeCoinbaseBeaconImplementation_affectsExistingAndNewProxies() public {
        address validatorA = makeAddr("beaconUpgradeA");
        uint64 valIdA = staking.registerValidator(validatorA);

        vm.prank(deployer);
        address coinbaseA = shMonad.addValidator(valIdA);

        // Base implementation does not expose `version()`.
        (bool beforeSuccess,) = coinbaseA.staticcall(abi.encodeWithSignature("version()"));
        assertFalse(beforeSuccess, "pre-upgrade implementation should not expose version()");

        CoinbaseUpgradeableV2 implV2 = new CoinbaseUpgradeableV2();

        vm.prank(deployer);
        shMonad.upgradeCoinbaseBeaconImplementation(address(implV2));
        assertEq(
            shMonad.getCoinbaseBeaconImplementation(),
            address(implV2),
            "beacon implementation should update to new deployment"
        );

        uint256 upgradedVersionA = _coinbaseVersion(coinbaseA);
        assertEq(upgradedVersionA, 2, "existing proxy should reflect upgraded implementation");

        address validatorB = makeAddr("beaconUpgradeB");
        uint64 valIdB = staking.registerValidator(validatorB);

        vm.prank(deployer);
        address coinbaseB = shMonad.addValidator(valIdB);
        uint256 upgradedVersionB = _coinbaseVersion(coinbaseB);
        assertEq(upgradedVersionB, 2, "newly deployed proxy should also use upgraded implementation");
    }

    function test_ValidatorRegistry_upgradeCoinbaseBeaconImplementation_revertsForIncompatibleSchema() public {
        CoinbaseUpgradeableBadSchema badImpl = new CoinbaseUpgradeableBadSchema();

        vm.expectRevert(
            abi.encodeWithSelector(ShMonadErrors.IncompatibleCoinbaseImplementation.selector, address(badImpl))
        );
        vm.prank(deployer);
        shMonad.upgradeCoinbaseBeaconImplementation(address(badImpl));
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_importsLegacyConfig_butLeavesUnpaidOnLegacy() public {
        address validatorAuth = makeAddr("legacyReadableAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        address placeholderCoinbase = makeAddr("legacyReadablePlaceholder");
        vm.prank(deployer);
        shMonad.addValidator(valId, placeholderCoinbase);

        address legacyRecipient = makeAddr("legacyReadableRecipient");
        LegacyCoinbaseMock legacyCoinbase = new LegacyCoinbaseMock({
            valId: valId,
            shMonad: address(shMonad),
            authAddress: makeAddr("legacyReadableStaleAuth"),
            commissionRecipient: legacyRecipient,
            priorityCommissionRate: 15e16,
            mevCommissionRate: 8e16,
            donationRate: 5e16,
            unpaidCommission: 0.3 ether,
            unpaidRewards: 0.7 ether,
            revertOnRead: false
        });

        vm.prank(deployer);
        testShMonad.harnessForceSetValidatorCoinbase(valId, address(legacyCoinbase));

        address preview = shMonad.previewCoinbaseAddress(valId);
        vm.expectEmit(false, false, false, true, address(shMonad));
        emit ShMonadEvents.CoinbaseMigrationConfigImported(valId, address(legacyCoinbase), preview);
        vm.prank(deployer);
        address migratedCoinbase = shMonad.updateCoinbaseForExistingValidator(valId);

        assertEq(migratedCoinbase, preview, "migration should deploy/link the deterministic proxy address");
        assertEq(shMonad.getValidatorCoinbase(valId), migratedCoinbase, "validator mapping should point to new proxy");
        assertEq(shMonad.getValidatorIdForCoinbase(address(legacyCoinbase)), 0, "legacy coinbase should be unlinked");

        ICoinbase newCoinbase = ICoinbase(migratedCoinbase);
        assertEq(newCoinbase.AUTH_ADDRESS(), validatorAuth, "auth should be sourced from precompile");
        assertEq(newCoinbase.getCommissionRecipient(), legacyRecipient, "commission recipient should migrate");
        assertEq(newCoinbase.getPriorityCommissionRate(), 15e16, "priority commission should migrate");
        assertEq(newCoinbase.getMEVCommissionRate(), 8e16, "MEV commission should migrate");
        assertEq(newCoinbase.getShMonadDonationRate(), 5e16, "donation rate should migrate");
        (uint256 unpaidCommission, uint256 unpaidRewards) = newCoinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "new coinbase should not import legacy unpaid commission");
        assertEq(unpaidRewards, 0, "new coinbase should not import legacy unpaid rewards");

        vm.deal(address(this), 1 ether);
        (bool funded,) = address(legacyCoinbase).call{ value: 1 ether }("");
        assertTrue(funded, "legacy coinbase funding should succeed");
        uint256 recipientBefore = legacyRecipient.balance;

        vm.prank(deployer);
        shMonad.processCoinbaseByAuth(address(legacyCoinbase));

        assertEq(legacyRecipient.balance - recipientBefore, 1 ether, "legacy coinbase should remain processable by address");
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_reusesCleanProxyAndImportsLegacyConfig() public {
        if (!useLocalMode) vm.skip(true);

        address validatorAuth = makeAddr("legacyReuseAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address deterministicCoinbase = shMonad.addValidator(valId);

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        _completeValidatorRemoval(valId);

        address temporaryCoinbase = makeAddr("legacyReuseTemporaryCoinbase");
        vm.prank(deployer);
        shMonad.addValidator(valId, temporaryCoinbase);

        address legacyRecipient = makeAddr("legacyReuseRecipient");
        LegacyCoinbaseMock legacyCoinbase = new LegacyCoinbaseMock({
            valId: valId,
            shMonad: address(shMonad),
            authAddress: makeAddr("legacyReuseStaleAuth"),
            commissionRecipient: legacyRecipient,
            priorityCommissionRate: 18e16,
            mevCommissionRate: 9e16,
            donationRate: 4e16,
            unpaidCommission: 0.2 ether,
            unpaidRewards: 0.4 ether,
            revertOnRead: false
        });

        vm.prank(deployer);
        testShMonad.harnessForceSetValidatorCoinbase(valId, address(legacyCoinbase));

        vm.prank(deployer);
        address migratedCoinbase = shMonad.updateCoinbaseForExistingValidator(valId);

        assertEq(migratedCoinbase, deterministicCoinbase, "migration should reuse deterministic proxy");
        assertEq(shMonad.getValidatorCoinbase(valId), deterministicCoinbase, "mapping should point to reused proxy");
        assertEq(shMonad.getValidatorIdForCoinbase(address(legacyCoinbase)), 0, "legacy coinbase should be unlinked");

        ICoinbase reusedCoinbase = ICoinbase(migratedCoinbase);
        assertEq(reusedCoinbase.AUTH_ADDRESS(), validatorAuth, "auth should still come from precompile");
        assertEq(reusedCoinbase.getCommissionRecipient(), legacyRecipient, "recipient should migrate on proxy reuse");
        assertEq(reusedCoinbase.getPriorityCommissionRate(), 18e16, "priority rate should migrate on proxy reuse");
        assertEq(reusedCoinbase.getMEVCommissionRate(), 9e16, "MEV rate should migrate on proxy reuse");
        assertEq(reusedCoinbase.getShMonadDonationRate(), 4e16, "donation rate should migrate on proxy reuse");
        (uint256 unpaidCommission, uint256 unpaidRewards) = reusedCoinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "reused proxy should not import legacy unpaid commission");
        assertEq(unpaidRewards, 0, "reused proxy should not import legacy unpaid rewards");
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_fallsBackToDefaults_whenLegacyReadFails() public {
        address validatorAuth = makeAddr("legacyUnreadableAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        address placeholderCoinbase = makeAddr("legacyUnreadablePlaceholder");
        vm.prank(deployer);
        shMonad.addValidator(valId, placeholderCoinbase);

        LegacyCoinbaseMock legacyCoinbase = new LegacyCoinbaseMock({
            valId: valId,
            shMonad: address(shMonad),
            authAddress: validatorAuth,
            commissionRecipient: makeAddr("legacyUnreadableRecipient"),
            priorityCommissionRate: 33e16,
            mevCommissionRate: 44e16,
            donationRate: 11e16,
            unpaidCommission: 0.5 ether,
            unpaidRewards: 0.6 ether,
            revertOnRead: true
        });

        vm.prank(deployer);
        testShMonad.harnessForceSetValidatorCoinbase(valId, address(legacyCoinbase));

        address preview = shMonad.previewCoinbaseAddress(valId);
        vm.expectEmit(false, false, false, true, address(shMonad));
        emit ShMonadEvents.CoinbaseMigrationConfigImportFailed(valId, address(legacyCoinbase), preview);
        vm.prank(deployer);
        address migratedCoinbase = shMonad.updateCoinbaseForExistingValidator(valId);

        ICoinbase newCoinbase = ICoinbase(migratedCoinbase);
        assertEq(newCoinbase.AUTH_ADDRESS(), validatorAuth, "fallback auth should be sourced from precompile");
        assertEq(newCoinbase.getCommissionRecipient(), validatorAuth, "fallback recipient should remain default auth");
        assertEq(newCoinbase.getShMonadDonationRate(), 0, "fallback donation rate should remain default");
        (uint256 unpaidCommission, uint256 unpaidRewards) = newCoinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "fallback migration should keep unpaid commission at zero");
        assertEq(unpaidRewards, 0, "fallback migration should keep unpaid rewards at zero");
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_emitsResidualBalance_whenLegacySettlementFails()
        public
    {
        address validatorAuth = makeAddr("legacyResidualAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        address placeholderCoinbase = makeAddr("legacyResidualPlaceholder");
        vm.prank(deployer);
        shMonad.addValidator(valId, placeholderCoinbase);

        LegacyCoinbaseMock legacyCoinbase = new LegacyCoinbaseMock({
            valId: valId,
            shMonad: address(shMonad),
            authAddress: validatorAuth,
            commissionRecipient: validatorAuth,
            priorityCommissionRate: 10e16,
            mevCommissionRate: 10e16,
            donationRate: 0,
            unpaidCommission: 0,
            unpaidRewards: 0,
            revertOnRead: false
        });
        legacyCoinbase.setForceProcessFailure(true);

        vm.prank(deployer);
        testShMonad.harnessForceSetValidatorCoinbase(valId, address(legacyCoinbase));

        vm.deal(address(this), 2 ether);
        (bool funded,) = address(legacyCoinbase).call{ value: 2 ether }("");
        assertTrue(funded, "legacy coinbase funding should succeed");

        vm.expectEmit(true, true, false, true, address(shMonad));
        emit ShMonadEvents.CoinbaseMigrationResidualBalance(valId, address(legacyCoinbase), 2 ether);

        vm.prank(deployer);
        shMonad.updateCoinbaseForExistingValidator(valId);

        assertEq(address(legacyCoinbase).balance, 2 ether, "failed legacy processing should leave residual balance");
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_revertsForValidatorNotTrackedByShMonad() public {
        address validatorAuth = makeAddr("untrackedMigrationAuth");
        uint64 valId = staking.registerValidator(validatorAuth);
        address preview = shMonad.previewCoinbaseAddress(valId);

        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.ValidatorNotActive.selector, valId));
        vm.prank(deployer);
        shMonad.updateCoinbaseForExistingValidator(valId);

        assertEq(preview.code.length, 0, "failed migration must not deploy the deterministic coinbase");
        assertEq(shMonad.getValidatorCoinbase(valId), address(0), "untracked validator should remain unmapped");
    }

    function test_ValidatorRegistry_updateCoinbaseForExistingValidator_revertsWhenCurrentCoinbaseMissing() public {
        address validatorAuth = makeAddr("missingCoinbaseMigrationAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        shMonad.addValidator(valId, makeAddr("missingCoinbasePlaceholder"));

        address preview = shMonad.previewCoinbaseAddress(valId);
        vm.prank(deployer);
        testShMonad.harnessForceSetValidatorCoinbase(valId, address(0));

        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(valId)));
        vm.prank(deployer);
        shMonad.updateCoinbaseForExistingValidator(valId);

        assertEq(preview.code.length, 0, "failed migration must not deploy the deterministic coinbase");
    }

    function test_ValidatorRegistry_addValidator_explicitZeroAddressReverts() public {
        // Goal: addValidator(valId, coinbase) rejects zero address via ZeroAddress()
        address validator = makeAddr("coinbaseZero");
        uint64 valId = staking.registerValidator(validator);

        vm.startPrank(deployer);
        vm.expectRevert(ShMonadErrors.ZeroAddress.selector);
        shMonad.addValidator(valId, address(0));
        vm.stopPrank();
    }

    function test_ValidatorRegistry_deactivateValidator_fullyRemovesMappingAfterDelay() public {
        // Goal: After deactivation and required epochs, mapping is unlinked (valId->0 and coinbase->0)
        address validator = makeAddr("coinbaseDeactivate");
        uint64 valId = staking.registerValidator(validator);

        vm.startPrank(deployer);
        address coinbase = shMonad.addValidator(valId);
        shMonad.deactivateValidator(valId);
        vm.stopPrank();

        // See SHMONAD_VALIDATOR_DEACTIVATION_PERIOD in Constants.sol, currently set to 7

        // Advance 1 less than enough epochs and fully crank to trigger _completeDeactivatingValidator
        for (uint256 i = 0; i < 6; ++i) {
            _crankEpochForValidator(valId);
        }

        assertEq(shMonad.getValidatorCoinbase(valId), coinbase, "valId -> coinbase should still be set");
        assertEq(shMonad.getValidatorIdForCoinbase(coinbase), valId, "coinbase -> valId should still be set");

        // Crank 1 more time to complete deactivation
        _crankEpochForValidator(valId);

        // Mapping should be cleared in both directions
        assertEq(shMonad.getValidatorCoinbase(valId), address(0), "valId -> coinbase should be cleared");
        assertEq(shMonad.getValidatorIdForCoinbase(coinbase), 0, "coinbase -> valId should be cleared");
    }

    function test_ValidatorRegistry_deactivationWaitsForLivePooledStakeBeforeReuse() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("pooledResidualStake");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint128 stakeAmount = 100 ether;
        vm.deal(address(shMonad), stakeAmount);
        vm.prank(address(shMonad));
        staking.delegate{ value: stakeAmount }(valId);
        testShMonad.harnessSetWorkingCapital(stakeAmount, 0);

        uint64 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        testShMonad.setInternalEpoch(deactivationEpoch + uint64(SHMONAD_VALIDATOR_DEACTIVATION_PERIOD));

        // A zero local target must not erase a still-pending native delegation and its already-counted global assets.
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertTrue(shMonad.isValidatorActive(valId), "pending pooled stake should defer registry removal");

        staking.harnessSyscallOnEpochChange(false);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);

        assertTrue(shMonad.isValidatorActive(valId), "active pooled stake should defer registry removal");
        assertEq(shMonad.getValidatorCoinbase(valId), validator, "coinbase link should remain available for cleanup");
        (uint128 stakedBeforeCleanup,) = shMonad.getWorkingCapital();
        assertEq(stakedBeforeCleanup, stakeAmount, "deferred removal should preserve global staked accounting");

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.ValidatorAlreadyAdded.selector);
        shMonad.addValidator(valId, validator);

        uint8 withdrawalId = 128;
        vm.prank(address(shMonad));
        staking.undelegate(valId, stakeAmount, withdrawalId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallOnEpochChange(false);
        vm.prank(address(shMonad));
        staking.withdraw(valId, withdrawalId);

        testShMonad.harnessSetWorkingCapital(0, 0);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertFalse(shMonad.isValidatorActive(valId), "empty pooled position should allow registry removal");

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        (uint128 stakedBeforeVerification,) = shMonad.getWorkingCapital();
        bool halted = testShMonad.harnessHandleStakeBalanceVerification(valId, -1);
        (uint128 stakedAfterVerification,) = shMonad.getWorkingCapital();
        assertFalse(halted, "clean validator reuse should pass balance verification");
        assertEq(stakedAfterVerification, stakedBeforeVerification, "clean reuse must not create a pooled windfall");
    }

    function test_ValidatorRegistry_deactivationWaitsForTrackedPooledEdges() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("pooledResidualEdges");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint64 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        testShMonad.setInternalEpoch(deactivationEpoch + uint64(SHMONAD_VALIDATOR_DEACTIVATION_PERIOD));

        testShMonad.harnessRollValidatorEpochForwards(validator, 1 ether);
        assertTrue(shMonad.isValidatorActive(valId), "nonzero pooled target should defer removal");

        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, true);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertTrue(shMonad.isValidatorActive(valId), "pending pooled deposit should defer removal");

        testShMonad.harnessSetValidatorEpochHasDeposit(valId, -1, false);
        testShMonad.harnessSetValidatorEpochHasWithdrawal(valId, -2, true);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertTrue(shMonad.isValidatorActive(valId), "pending pooled withdrawal should defer removal");

        testShMonad.harnessSetValidatorEpochHasWithdrawal(valId, -2, false);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertFalse(shMonad.isValidatorActive(valId), "settled pooled edges should allow removal");
    }

    function test_ValidatorRegistry_deactivationTreatsUnreadablePooledPositionAsResidual() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("pooledPositionReadFailure");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        uint64 deactivationEpoch = testShMonad.exposeInternalEpoch();
        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        testShMonad.setInternalEpoch(deactivationEpoch + uint64(SHMONAD_VALIDATOR_DEACTIVATION_PERIOD));

        bytes memory getDelegatorCall =
            abi.encodeWithSelector(IMonadStaking.getDelegator.selector, valId, address(shMonad));
        vm.mockCallRevert(address(staking), getDelegatorCall, bytes("getDelegator failed"));
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertTrue(shMonad.isValidatorActive(valId), "failed position read should defer destructive cleanup");

        vm.clearMockedCalls();
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);
        assertFalse(shMonad.isValidatorActive(valId), "confirmed empty position should allow removal");
    }

    function test_ValidatorRegistry_readdingDeterministicCoinbase_resetsLifecycleConfig() public {
        if (!useLocalMode) vm.skip(true);

        address oldAuth = makeAddr("deterministicReuseOldAuth");
        uint64 valId = staking.registerValidator(oldAuth);

        vm.prank(oldAuth);
        staking.changeCommission(valId, 12e16);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        ICoinbase coinbase = ICoinbase(coinbaseAddr);

        address oldRecipient = makeAddr("deterministicReuseOldRecipient");
        vm.startPrank(oldAuth);
        coinbase.updatePriorityCommissionRate(30e16);
        coinbase.updateMEVCommissionRate(40e16);
        coinbase.updateShMonadDonationRate(10e16);
        coinbase.updateCommissionRecipient(oldRecipient);
        vm.stopPrank();

        vm.deal(address(shMonad), address(shMonad).balance + 1 ether);
        vm.prank(address(shMonad));
        coinbase.handleMEVPayable{ value: 1 ether }();
        (uint256 staleCommission, uint256 staleRewards) = coinbase.getUnpaidBalances();
        assertGt(staleCommission + staleRewards, 0, "setup should create stale unpaid balances");
        vm.deal(coinbaseAddr, 0);

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        _completeValidatorRemoval(valId);

        address newAuth = makeAddr("deterministicReuseNewAuth");
        _setValidatorAuthAndCommission(valId, newAuth, 22e16);

        vm.prank(deployer);
        address reusedCoinbase = shMonad.addValidator(valId);

        assertEq(reusedCoinbase, coinbaseAddr, "deterministic proxy address should be reused");
        assertEq(coinbase.AUTH_ADDRESS(), newAuth, "auth should refresh from current precompile state");
        assertEq(coinbase.getCommissionRecipient(), newAuth, "recipient should reset to current auth");
        assertEq(coinbase.getPriorityCommissionRate(), 22e16, "priority rate should reset to current commission");
        assertEq(coinbase.getMEVCommissionRate(), 22e16, "MEV rate should reset to current commission");
        assertEq(coinbase.getShMonadDonationRate(), 0, "donation rate should reset");
        (uint256 unpaidCommission, uint256 unpaidRewards) = coinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "unpaid commission should reset");
        assertEq(unpaidRewards, 0, "unpaid rewards should reset");

        vm.prank(oldAuth);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.OnlyCoinbaseAuth.selector, valId, oldAuth));
        shMonad.processCoinbaseByAuth(valId);
    }

    function test_ValidatorRegistry_readdingDeterministicCoinbase_revertsWithResidualBalance() public {
        if (!useLocalMode) vm.skip(true);

        address auth = makeAddr("deterministicReuseResidualAuth");
        uint64 valId = staking.registerValidator(auth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);
        _completeValidatorRemoval(valId);

        vm.deal(address(this), 1 ether);
        (bool funded,) = coinbaseAddr.call{ value: 1 ether }("");
        assertTrue(funded, "coinbase funding should succeed");

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.CoinbaseReuseRequiresZeroBalance.selector, 1 ether));
        shMonad.addValidator(valId);
    }

    function test_ValidatorRegistry_addValidator_revertsForZeroValidatorId() public {
        address validator = makeAddr("validatorZeroId");

        vm.startPrank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(0)));
        shMonad.addValidator(0, validator);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForUnknownValidatorId() public {
        address validator = makeAddr("validatorUnknown");
        uint64 valId = 999_999;

        vm.startPrank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.ValidatorNotFoundInPrecompile.selector, valId));
        shMonad.addValidator(valId, validator);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForDuplicateActiveValidator() public {
        address validator = makeAddr("duplicateActiveValidator");
        uint64 valId = staking.registerValidator(validator);

        vm.startPrank(deployer);
        shMonad.addValidator(valId, validator);

        vm.expectRevert(ShMonadErrors.ValidatorAlreadyAdded.selector);
        shMonad.addValidator(valId, makeAddr("duplicateActiveValidatorCoinbase"));
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForDuplicateCoinbaseOnDifferentValidator() public {
        address sharedCoinbase = makeAddr("duplicateCoinbase");
        uint64 firstValId = staking.registerValidator(makeAddr("duplicateCoinbaseFirst"));
        uint64 secondValId = staking.registerValidator(makeAddr("duplicateCoinbaseSecond"));

        vm.startPrank(deployer);
        shMonad.addValidator(firstValId, sharedCoinbase);

        vm.expectRevert(ShMonadErrors.ValidatorAlreadyAdded.selector);
        shMonad.addValidator(secondValId, sharedCoinbase);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForContractCoinbase() public {
        uint64 valId = staking.registerValidator(makeAddr("contractCoinbaseValidator"));
        FakeCoinbaseInvalidValId contractCoinbase = new FakeCoinbaseInvalidValId();

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.CustomCoinbaseCantBeContract.selector, valId));
        shMonad.addValidator(valId, address(contractCoinbase));
    }

    function test_ValidatorRegistry_adminMutationsRevertDuringActiveAllocationRound() public {
        uint64 activeValId = staking.registerValidator(makeAddr("roundGuardActive"));

        vm.prank(deployer);
        shMonad.addValidator(activeValId);

        testShMonad.harnessSetNextValidatorCursorToFirst();

        uint64 nextValId = staking.registerValidator(makeAddr("roundGuardNext"));
        address nextCoinbase = makeAddr("roundGuardNextCoinbase");

        vm.startPrank(deployer);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.addValidator(nextValId);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.addValidator(nextValId, nextCoinbase);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.deactivateValidator(activeValId);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateCoinbaseForExistingValidator(activeValId);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateNonStakingRevenueMultiplierRay(3 * RAY);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateStakingYieldDeadbandBps(5000);

        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        shMonad.updateIncludeIsolatedRewardsInStakeAllocation(true);

        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForReservedUnknownAddress() public {
        uint64 valId = 1;

        vm.startPrank(deployer);
        // When the UNKNOWN placeholder is active, reusing its address should revert.
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, UNKNOWN_VAL_ADDRESS));
        shMonad.addValidator(valId, UNKNOWN_VAL_ADDRESS);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForFirstSentinel() public {
        address validator = makeAddr("sentinelFirst");
        vm.startPrank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, FIRST_VAL_ID));
        shMonad.addValidator(FIRST_VAL_ID, validator);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_revertsForLastSentinel() public {
        address validator = makeAddr("sentinelLast");

        vm.startPrank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, LAST_VAL_ID));
        shMonad.addValidator(LAST_VAL_ID, validator);
        vm.stopPrank();
    }

    function test_ValidatorRegistry_addValidator_initializesRingBuffersAndRewards() public {
        address validator = makeAddr("validatorInit");
        uint64 valId = staking.registerValidator(validator);

        uint64 internalEpochBefore = testShMonad.exposeInternalEpoch();

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        ValidatorStats memory stats = shMonad.getValidatorStats(valId);
        assertTrue(stats.isActive, "validator should be active after add");
        assertEq(stats.coinbase, validator, "coinbase should match");
        assertEq(stats.rewardsPayableCurrent, 0, "current rewards should be zeroed");
        assertEq(stats.rewardsPayableLast, 0, "last rewards should be zeroed");
        assertEq(stats.earnedRevenueCurrent, 0, "current revenue should be zeroed");
        assertEq(stats.earnedRevenueLast, 0, "last revenue should be zeroed");

        // Epoch ring buffer for -1/-2 should trail the current internal epoch when possible.
        Epoch memory epochMinusOne = testShMonad.exposeValidatorEpochLast(validator);
        Epoch memory epochMinusTwo = testShMonad.exposeValidatorEpochLastLast(validator);
        Epoch memory epochCurrent = testShMonad.exposeValidatorEpochCurrent(validator);

        uint64 expectedMinusOne = internalEpochBefore > 0 ? internalEpochBefore - 1 : 0;
        uint64 expectedMinusTwo = internalEpochBefore > 1 ? internalEpochBefore - 2 : 0;

        assertEq(epochMinusOne.epoch, expectedMinusOne, "epoch -1 should trail internal epoch");
        assertEq(epochMinusTwo.epoch, expectedMinusTwo, "epoch -2 should trail internal epoch twice");
        assertEq(epochMinusOne.withdrawalId, 1, "withdrawal id should be initialized");
        assertEq(epochMinusTwo.withdrawalId, 1, "withdrawal id should be initialized for older slot");
        assertFalse(epochMinusOne.hasDeposit, "hasDeposit should default false");
        assertFalse(epochMinusTwo.hasDeposit, "hasDeposit should default false");
        assertFalse(epochMinusOne.hasWithdrawal, "hasWithdrawal should default false");
        assertFalse(epochMinusTwo.hasWithdrawal, "hasWithdrawal should default false");
        assertFalse(epochCurrent.wasCranked, "registered validator onboarding epoch should remain settleable");
        assertTrue(epochMinusOne.wasCranked, "wasCranked should default true for past epochs");
        assertTrue(epochMinusTwo.wasCranked, "wasCranked should default true for older epochs");
    }

    // -------------------------------------------------- //
    //            processCoinbaseByAuth() Tests           //
    // -------------------------------------------------- //

    function test_ValidatorRegistry_processCoinbaseByAuth_revertsWhenFrozen() public {
        address validatorAuth = makeAddr("processFrozenAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        shMonad.addValidator(valId);

        vm.prank(deployer);
        shMonad.setFrozenStatus(true);

        vm.prank(validatorAuth);
        vm.expectRevert(ShMonadErrors.NotWhenFrozen.selector);
        shMonad.processCoinbaseByAuth(valId);
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_revertsForInvalidValidatorIds() public {
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(0)));
        shMonad.processCoinbaseByAuth(0);

        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(UNKNOWN_VAL_ID)));
        shMonad.processCoinbaseByAuth(uint64(UNKNOWN_VAL_ID));
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_revertsWhenValidatorNotAdded() public {
        address validatorAuth = makeAddr("processMissingAuth");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(validatorAuth);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(valId)));
        shMonad.processCoinbaseByAuth(valId);
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_revertsForNonContractCoinbase() public {
        address validatorAuth = makeAddr("processEOAAuth");
        address eoaCoinbase = makeAddr("processEOACoinbase");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        shMonad.addValidator(valId, eoaCoinbase);

        vm.prank(validatorAuth);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, eoaCoinbase));
        shMonad.processCoinbaseByAuth(valId);
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_revertsForNonAuthCaller() public {
        address validatorAuth = makeAddr("processAuth");
        address attacker = makeAddr("processAttacker");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        shMonad.addValidator(valId);

        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.OnlyCoinbaseAuth.selector, valId, attacker));
        shMonad.processCoinbaseByAuth(valId);
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_processesCoinbase() public {
        address validatorAuth = makeAddr("processSuccessAuth");
        address recipient = makeAddr("processRecipient");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        Coinbase coinbase = Coinbase(payable(coinbaseAddr));

        // Force all proceeds to the recipient to make the effects easy to assert.
        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(SCALE);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        uint256 amount = 2 ether;
        vm.deal(address(this), amount);
        (bool ok,) = coinbaseAddr.call{ value: amount }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 recipientBefore = recipient.balance;

        vm.prank(validatorAuth);
        shMonad.processCoinbaseByAuth(valId);

        assertEq(recipient.balance - recipientBefore, amount, "commission should be paid out");
        assertEq(coinbaseAddr.balance, 0, "coinbase balance should be cleared");
    }

    function test_ValidatorRegistry_processCoinbaseByAuthUsesCurrentAuthAfterRotation() public {
        address previousAuth = makeAddr("processPreviousAuth");
        address currentAuth = makeAddr("processCurrentAuth");
        address recipient = makeAddr("processRotationRecipient");
        uint64 valId = staking.registerValidator(previousAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        Coinbase coinbase = Coinbase(payable(coinbaseAddr));

        vm.startPrank(previousAuth);
        coinbase.updatePriorityCommissionRate(SCALE);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        _setValidatorAuthAndCommission(valId, currentAuth, 0);
        assertEq(coinbase.AUTH_ADDRESS(), previousAuth, "cached auth should remain stale during the test");

        uint256 amount = 2 ether;
        vm.deal(coinbaseAddr, amount);

        vm.prank(previousAuth);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.OnlyCoinbaseAuth.selector, valId, previousAuth));
        shMonad.processCoinbaseByAuth(valId);
        assertEq(coinbaseAddr.balance, amount, "previous auth should not trigger settlement");

        uint256 recipientBefore = recipient.balance;
        vm.prank(currentAuth);
        shMonad.processCoinbaseByAuth(valId);

        assertEq(recipient.balance - recipientBefore, amount, "current auth should trigger settlement");
        assertEq(coinbaseAddr.balance, 0, "coinbase balance should be cleared");
    }

    function test_ValidatorRegistry_processCoinbaseByAuth_allowsOwner() public {
        address validatorAuth = makeAddr("processOwnerAuth");
        address recipient = makeAddr("processOwnerRecipient");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        Coinbase coinbase = Coinbase(payable(coinbaseAddr));

        // Route all proceeds to the recipient so the owner-triggered process is easy to assert.
        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(SCALE);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        uint256 amount = 1 ether;
        vm.deal(address(this), amount);
        (bool ok,) = coinbaseAddr.call{ value: amount }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 recipientBefore = recipient.balance;

        vm.prank(deployer);
        shMonad.processCoinbaseByAuth(valId);

        assertEq(recipient.balance - recipientBefore, amount, "commission should be paid out by owner");
        assertEq(coinbaseAddr.balance, 0, "coinbase balance should be cleared");
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsWhenFrozen() public {
        address validatorAuth = makeAddr("processFrozenAuthByAddress");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);

        vm.prank(deployer);
        shMonad.setFrozenStatus(true);

        vm.prank(deployer);
        vm.expectRevert(ShMonadErrors.NotWhenFrozen.selector);
        shMonad.processCoinbaseByAuth(coinbaseAddr);
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsForZeroAddress() public {
        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, address(0)));
        shMonad.processCoinbaseByAuth(address(0));
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsForNonContract() public {
        address coinbase = makeAddr("nonContractCoinbase");
        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, coinbase));
        shMonad.processCoinbaseByAuth(coinbase);
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsForInvalidValId() public {
        FakeCoinbaseInvalidValId fake = new FakeCoinbaseInvalidValId();

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorId.selector, uint256(0)));
        shMonad.processCoinbaseByAuth(address(fake));
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsWhenValIdReadReverts() public {
        FakeCoinbaseRevertingValId fake = new FakeCoinbaseRevertingValId();

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, address(fake)));
        shMonad.processCoinbaseByAuth(address(fake));
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsForWrongShMonad() public {
        // Deploy a Coinbase from this test contract to force SHMONAD != address(shMonad).
        address validatorAuth = makeAddr("processWrongShMonadAuth");
        uint64 valId = staking.registerValidator(validatorAuth);
        Coinbase rogue = new Coinbase(valId);

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, address(rogue)));
        shMonad.processCoinbaseByAuth(address(rogue));
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsWhenShMonadReadReverts() public {
        FakeCoinbaseRevertingShMonad fake = new FakeCoinbaseRevertingShMonad();

        vm.prank(deployer);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, address(fake)));
        shMonad.processCoinbaseByAuth(address(fake));
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_allowsUnlinkedCoinbase() public {
        address validatorAuth = makeAddr("processUnlinkedAuth");
        address recipient = makeAddr("processUnlinkedRecipient");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        Coinbase coinbase = Coinbase(payable(coinbaseAddr));

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(SCALE);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        vm.prank(deployer);
        shMonad.deactivateValidator(valId);

        // Advance epochs to complete deactivation so the registry unlinks the coinbase.
        for (uint256 i = 0; i < 7; ++i) {
            _crankEpochForValidator(valId);
        }

        assertEq(shMonad.getValidatorCoinbase(valId), address(0), "coinbase should be unlinked");

        uint256 amount = 1 ether;
        vm.deal(address(this), amount);
        (bool ok,) = coinbaseAddr.call{ value: amount }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 recipientBefore = recipient.balance;

        // Owner can still process unlinked coinbases by address
        vm.prank(deployer);
        shMonad.processCoinbaseByAuth(coinbaseAddr);

        assertEq(recipient.balance - recipientBefore, amount, "commission should be paid out");
        assertEq(coinbaseAddr.balance, 0, "coinbase balance should be cleared");
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_allowsOwner() public {
        address validatorAuth = makeAddr("processOwnerByAddressAuth");
        address recipient = makeAddr("processOwnerByAddressRecipient");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);
        Coinbase coinbase = Coinbase(payable(coinbaseAddr));

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(SCALE);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        uint256 amount = 1 ether;
        vm.deal(address(this), amount);
        (bool ok,) = coinbaseAddr.call{ value: amount }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 recipientBefore = recipient.balance;

        vm.prank(deployer);
        shMonad.processCoinbaseByAuth(coinbaseAddr);

        assertEq(recipient.balance - recipientBefore, amount, "commission should be paid out by owner");
        assertEq(coinbaseAddr.balance, 0, "coinbase balance should be cleared");
    }

    function test_ValidatorRegistry_processCoinbaseByAuthByAddress_revertsForNonOwner() public {
        address validatorAuth = makeAddr("processNonOwnerByAddressAuth");
        address attacker = makeAddr("processNonOwnerAttacker");
        uint64 valId = staking.registerValidator(validatorAuth);

        vm.prank(deployer);
        address coinbaseAddr = shMonad.addValidator(valId);

        // Non-owner (including the validator's auth address) cannot call this function
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", attacker));
        shMonad.processCoinbaseByAuth(coinbaseAddr);

        // Even the validator's own auth address cannot call this function
        vm.prank(validatorAuth);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", validatorAuth));
        shMonad.processCoinbaseByAuth(coinbaseAddr);
    }

    // --------------------------------------------- //
    //               View Function Tests             //
    // --------------------------------------------- //
    function test_ValidatorRegistry_getEpochInfo_returnsPrecompileEpochAndZeroStartBlock() public {
        staking.harnessSetEpoch(777, true);

        (uint256 epochNumber, uint256 epochStartBlock) = shMonad.getEpochInfo();

        assertEq(epochNumber, 777, "epoch number should mirror precompile epoch");
        assertEq(epochStartBlock, 0, "precompile does not expose epoch start block");
    }

    function test_ValidatorRegistry_validatorViews_basic() public {
        address validator = makeAddr("validatorView");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        // getActiveValidatorCount and listActiveValidators
        uint256 count = shMonad.getActiveValidatorCount();
        (uint64[] memory ids, address[] memory coinbases) = shMonad.listActiveValidators();
        assertEq(ids.length, coinbases.length, "ids and coinbases length mismatch");
        assertEq(count, ids.length, "active count should equal list length");

        // getValidatorData
        (
            , uint64 id, bool isPlaceholder, bool isActive, , , address cb
        ) = shMonad.getValidatorData(valId);
        assertEq(id, valId, "id should match");
        assertFalse(isPlaceholder, "real validator should not be placeholder");
        assertTrue(isActive, "validator should be active");
        assertEq(cb, validator, "coinbase should match");

        // Epochs view: last/current should be readable; current >= last
        (uint64 lastEpoch, , uint64 currEpoch, ) = shMonad.getValidatorEpochs(valId);
        assertGe(currEpoch, lastEpoch, "current epoch should be >= last");

        // Pending escrow (likely zero in fresh state)
        (uint120 lastPS, uint120 lastPU, uint120 currPS, uint120 currPU) = shMonad.getValidatorPendingEscrow(valId);
        assertTrue(lastPS >= 0 && lastPU >= 0 && currPS >= 0 && currPU >= 0, "escrow values readable");

        // Rewards (likely zero in fresh state)
        (uint120 lastRP, uint120 lastER, uint120 currRP, uint120 currER) = shMonad.getValidatorRewards(valId);
        assertTrue(lastRP >= 0 && lastER >= 0 && currRP >= 0 && currER >= 0, "reward values readable");

        // Neighbors and next crank cursor are readable
        shMonad.getValidatorNeighbors(valId);
        shMonad.getNextValidatorToCrank();
    }

    // Scenario: On addValidator (not in delay), we seed inActiveSet_Current from consensusStake>0.
    // We pre-delegate to the valId in the precompile so getValidator() reports a positive consensus stake.
    function test_ValidatorRegistry_addValidator_setsActiveFlagFromConsensus() public {
        address validator = makeAddr("activeFlagConsensus");
        uint64 valId = staking.registerValidator(validator);

        // Delegate a small amount so consensusStake > 0 after epoch change
        vm.deal(address(this), 1 ether);
        staking.delegate{ value: 0.5 ether }(valId);
        // Activate scheduled stake; no delay period
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        (, , , , bool inActiveSet_Current, ,) = shMonad.getValidatorData(valId);
        Epoch memory epochCurrent = testShMonad.exposeValidatorEpochCurrent(validator);
        assertTrue(inActiveSet_Current, "consensus>0 -> inActiveSet_Current = true");
        assertFalse(epochCurrent.wasCranked, "active-set onboarding epoch should remain settleable");
    }

    // Scenario: During the delay window, addValidator seeds `inActiveSet_Current` from snapshot stake.
    // We fund and delegate enough to cross the mock's ACTIVE_VALIDATOR_STAKE threshold (50,000,000 ether),
    // activate the stake, take a snapshot, and then enter delay. The seeded flag should be true.
    function test_ValidatorRegistry_addValidator_setsActiveFlagFromSnapshotDuringDelay() public {
        address validator = makeAddr("activeFlagSnapshot");
        uint64 valId = staking.registerValidator(validator);

        // Ensure delegation exceeds consensus activation threshold in the mock (50,000,000 ether)
        vm.deal(address(this), 100_000_000 ether);
        staking.delegate{ value: 51_000_000 ether }(valId);

        // Activate scheduled stake and snapshot the validator set
        staking.harnessSyscallOnEpochChange(false); // not in delay; promotes scheduled stake to active
        staking.harnessSyscallSnapshot(); // sets snapshotStake = consensusStake for current set

        // Enter the delay window to force the helper to read snapshotStake
        staking.harnessSyscallOnEpochChange(true);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        (, , , , bool inActiveSet_Current, ,) = shMonad.getValidatorData(valId);
        assertTrue(inActiveSet_Current, "snapshot>0 during delay -> inActiveSet_Current = true");
    }

    function test_ValidatorRegistry_markValidatorNotInActiveSet_skipsWhenValidatorStillActive() public {
        (, uint64 valId) = _addActiveValidator("hotPathSkip");

        (, , , , bool inActiveSet_Current,,) = shMonad.getValidatorData(valId);
        assertTrue(inActiveSet_Current, "validator should start marked active");

        vm.prank(deployer);
        testShMonad.harnessMarkValidatorNotInActiveSet(valId, 1);

        (, , , , bool inActiveSetAfter,,) = shMonad.getValidatorData(valId);
        assertTrue(inActiveSetAfter, "active validator must remain active after false positive detection");
    }

    function test_ValidatorRegistry_nativeRemovalDeactivatesAfterSuccessfulZeroRewardClaims() public {
        if (!useLocalMode) vm.skip(true);

        (address validator, uint64 valId) = _removeFromNativeSetWithDelegation("successfulZeroRewardClaim");
        uint256 activeValidatorCountBefore = shMonad.getActiveValidatorCount();

        vm.prank(address(shMonad));
        assertTrue(staking.claimRewards(valId), "zero-reward claim should still succeed");

        testShMonad.harnessAdvanceActiveSetFlags(valId);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);

        (, , , bool isActiveAfterFirst, bool currentAfterFirst, bool lastAfterFirst,) =
            shMonad.getValidatorData(valId);
        assertTrue(isActiveAfterFirst, "one inactive observation must not deactivate");
        assertFalse(currentAfterFirst, "current native membership should be inactive");
        assertTrue(lastAfterFirst, "previous native membership should remain active");

        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSetConsensusMembership(valId, false);

        vm.prank(address(shMonad));
        assertTrue(staking.claimRewards(valId), "removed delegator should retain zero-reward claim access");

        testShMonad.harnessAdvanceActiveSetFlags(valId);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);

        (, , , bool isActiveAfterSecond, bool currentAfterSecond, bool lastAfterSecond,) =
            shMonad.getValidatorData(valId);
        assertFalse(isActiveAfterSecond, "two inactive native observations should begin deactivation");
        assertFalse(currentAfterSecond, "current native membership should remain inactive");
        assertFalse(lastAfterSecond, "previous native membership should advance to inactive");
        assertEq(
            shMonad.getActiveValidatorCount(),
            activeValidatorCountBefore - 1,
            "automatic deactivation should remove the validator from allocation"
        );
    }

    function test_ValidatorRegistry_activeSetObservationAdvancesOncePerMonadEpoch() public {
        if (!useLocalMode) vm.skip(true);

        (address validator, uint64 valId) = _removeFromNativeSetWithDelegation("sameEpochRetry");

        testShMonad.harnessAdvanceActiveSetFlags(valId);
        testShMonad.harnessAdvanceActiveSetFlags(valId);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);

        (, , , bool isActive, bool current, bool last,) = shMonad.getValidatorData(valId);
        assertTrue(isActive, "same-epoch retry must not begin deactivation");
        assertFalse(current, "the inactive observation should be retained");
        assertTrue(last, "same-epoch retry must not shift the previous active observation");
    }

    function test_ValidatorRegistry_inactiveRegistrationNeedsLaterEpochObservationToDeactivate() public {
        if (!useLocalMode) vm.skip(true);

        address validator = makeAddr("sameEpochInactiveRegistration");
        uint64 valId = staking.registerValidator(validator);

        vm.prank(deployer);
        shMonad.addValidator(valId, validator);

        testShMonad.harnessAdvanceActiveSetFlags(valId);
        testShMonad.harnessRollValidatorEpochForwards(validator, 0);

        (, , , bool isActive, bool current, bool last,) = shMonad.getValidatorData(valId);
        assertTrue(isActive, "registration and same-epoch roll are one inactive observation");
        assertFalse(current, "registration should retain the initial inactive view");
        assertTrue(last, "registration should not invent a prior inactive observation");
    }

    function test_ValidatorRegistry_activeSetObservationUsesSnapshotDuringDelay() public {
        if (!useLocalMode) vm.skip(true);

        (, uint64 valId) = _removeFromNativeSetWithDelegation("delaySnapshot");
        (uint64 monadEpoch,) = staking.getEpoch();
        staking.harnessSetEpoch(monadEpoch, true);

        testShMonad.harnessAdvanceActiveSetFlags(valId);

        (, , , , bool current, bool last,) = shMonad.getValidatorData(valId);
        assertTrue(current, "delay-period observation should use the active snapshot");
        assertTrue(last, "previous active observation should be preserved");
    }

    function _completeValidatorRemoval(uint64 valId) internal {
        for (uint256 i; i < SHMONAD_VALIDATOR_DEACTIVATION_PERIOD; ++i) {
            _crankEpochForValidator(valId);
        }
        assertFalse(shMonad.isValidatorActive(valId), "validator should be fully removed");
    }

    function _setValidatorAuthAndCommission(uint64 validatorId, address newAuthAddress, uint256 newCommission) internal {
        (
            ,
            ,
            ,
            uint256 executionAccumulator,
            ,
            uint256 executionUnclaimedRewards,
            uint256 consensusStake,
            ,
            uint256 snapshotStake,
            ,
            bytes memory secpPubkey,
            bytes memory blsPubkey
        ) = staking.getValidator(validatorId);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validators = new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validators[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: validatorId,
            authAddress: newAuthAddress,
            consensusStake: consensusStake,
            consensusCommission: newCommission,
            snapshotStake: snapshotStake,
            snapshotCommission: newCommission,
            executionAccumulator: executionAccumulator,
            executionUnclaimedRewards: executionUnclaimedRewards,
            secpPubkey: secpPubkey,
            blsPubkey: blsPubkey
        });
        staking.harnessUpsertValidators(validators);
    }

    function _addActiveValidator(
        string memory label
    )
        internal
        returns (address validator, uint64 valId)
    {
        validator = makeAddr(label);
        valId = staking.registerValidator(validator);

        uint256 stakeAmount = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;
        vm.deal(validator, stakeAmount);
        vm.prank(validator);
        staking.delegate{ value: stakeAmount }(valId);

        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(false);

        vm.startPrank(deployer);
        shMonad.addValidator(valId, validator);
        vm.stopPrank();
    }

    function _removeFromNativeSetWithDelegation(
        string memory label
    )
        internal
        returns (address validator, uint64 valId)
    {
        (validator, valId) = _addActiveValidator(label);
        uint256 authStake = staking.ACTIVE_VALIDATOR_STAKE() + 1 ether;

        uint256 pooledStake = 10 ether;
        vm.deal(address(shMonad), address(shMonad).balance + pooledStake);
        vm.prank(address(shMonad));
        staking.delegate{ value: pooledStake }(valId);
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(validator);
        staking.undelegate(valId, authStake, 1);

        // Monad removes the flagged validator while preserving third-party delegator records.
        staking.harnessSetConsensusMembership(valId, false);
        (uint256 remainingStake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        assertEq(remainingStake, pooledStake, "third-party delegation should remain after native removal");
    }

    function _coinbaseVersion(address coinbase) internal view returns (uint256 version) {
        (bool success, bytes memory data) = coinbase.staticcall(abi.encodeWithSignature("version()"));
        require(success, "version() unavailable");
        version = abi.decode(data, (uint256));
    }

    // -------------------------------------------------- //
    //           Linked List (ID-based) Semantics         //
    // -------------------------------------------------- //

    function test_ValidatorRegistry_linkedListById_neighborsAndListing() public {
        // Goal: After adding validators, the ID-based crank list preserves insertion order
        // and getValidatorNeighbors returns coinbase addresses for real neighbors, and
        // address(0) when the neighbor is a sentinel (FIRST/LAST).

        (address coinbaseA, uint64 idA) = _addActiveValidator("valA");
        (address coinbaseB, uint64 idB) = _addActiveValidator("valB");
        (address coinbaseC, uint64 idC) = _addActiveValidator("valC");

        // listActiveValidators returns ids and coinbases in crank order (FIRST -> A -> B -> C -> LAST)
        (uint64[] memory ids, address[] memory coinbases) = shMonad.listActiveValidators();
        // Do not assume a clean slate; Setup may have pre-added validators.
        // Instead, assert that the tail of the list contains our 3 new validators in order.
        require(ids.length >= 3, "insufficient active validators for test");
        uint256 n = ids.length;
        assertEq(ids[n - 3], idA, "tail[0] should be A");
        assertEq(ids[n - 2], idB, "tail[1] should be B");
        assertEq(ids[n - 1], idC, "tail[2] should be C");
        assertEq(coinbases[n - 3], coinbaseA, "tail[0] coinbase should be A");
        assertEq(coinbases[n - 2], coinbaseB, "tail[1] coinbase should be B");
        assertEq(coinbases[n - 1], coinbaseC, "tail[2] coinbase should be C");

        // A is at the head (previous sentinel), C is at the tail (next sentinel)
        (, address nextA) = shMonad.getValidatorNeighbors(idA);
        // Do not assert on prevA (there may be pre-existing validators).
        assertEq(nextA, coinbaseB, "A.next should be B");

        (address prevB, address nextB) = shMonad.getValidatorNeighbors(idB);
        assertEq(prevB, coinbaseA, "B.prev should be A");
        assertEq(nextB, coinbaseC, "B.next should be C");

        (address prevC, ) = shMonad.getValidatorNeighbors(idC);
        assertEq(prevC, coinbaseB, "C.prev should be B");
        // Do not assert on nextC (tail may not be sentinel if other tests append later).
    }

    function test_ValidatorRegistry_getNextValidatorToCrank_peeksFirstRealCoinbase() public {
        // Goal: When the internal cursor is set to the FIRST_VAL_ID sentinel, the view should
        // return the first real validator's coinbase instead of a sentinel placeholder.
        _addActiveValidator("firstVal");
        _addActiveValidator("secondVal");

        // Put the cursor at the FIRST_VAL_ID sentinel; view should return A's coinbase
        vm.prank(deployer);
        TestShMonad(payable(address(shMonad))).harnessSetNextValidatorCursorToFirst();

        (, address[] memory coinbases) = shMonad.listActiveValidators();
        address expectedFirst = coinbases[0];
        address nextCoinbase = shMonad.getNextValidatorToCrank();
        assertEq(nextCoinbase, expectedFirst, "next to crank should be first active validator's coinbase");
    }

    function test_ValidatorRegistry_unknownIsFirstAfterSentinel_andSkippedInViews() public {
        // UNKNOWN placeholder must always be immediately after FIRST_VAL_ID and should
        // not appear in the active validators list or as next-to-crank.
        TestShMonad viewC = TestShMonad(payable(address(shMonad)));

        // Verify UNKNOWN sits immediately after FIRST_VAL_ID
        uint64 firstAfterSentinel = viewC.exposeFirstAfterSentinel();
        assertEq(firstAfterSentinel, UNKNOWN_VAL_ID, "UNKNOWN should be first after FIRST_VAL_ID");
        assertEq(viewC.exposePrevId(UNKNOWN_VAL_ID), FIRST_VAL_ID, "prev(UNKNOWN) must be FIRST_VAL_ID");

        // UNKNOWN must not appear in listActiveValidators results
        (uint64[] memory ids, ) = shMonad.listActiveValidators();
        for (uint256 i = 0; i < ids.length; ++i) {
            assertTrue(ids[i] != UNKNOWN_VAL_ID, "UNKNOWN must be excluded from active validators list");
        }

        // getValidatorCoinbase(UNKNOWN_VAL_ID) should equal the reserved UNKNOWN address
        assertEq(shMonad.getValidatorCoinbase(UNKNOWN_VAL_ID), UNKNOWN_VAL_ADDRESS, "coinbase(UNKNOWN) mismatch");

        // When the internal cursor is explicitly set to UNKNOWN, next-to-crank must skip it
        vm.prank(deployer);
        viewC.harnessSetNextValidatorCursorToUnknown();

        address nextCoinbase = shMonad.getNextValidatorToCrank();
        // If there are no active validators, address(0) is expected; otherwise some real coinbase
        // should be returned (non-zero).
        if (ids.length > 0) {
            assertTrue(nextCoinbase != address(0), "should return a real validator coinbase when available");
        }
    }
}
