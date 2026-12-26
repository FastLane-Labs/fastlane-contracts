// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { Coinbase } from "../../src/shmonad/Coinbase.sol";
import { CoinbaseUpgradeable } from "../../src/shmonad/CoinbaseUpgradeable.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";
import { IMonadStaking } from "../../src/shmonad/interfaces/IMonadStaking.sol";
import {
    SCALE,
    BPS_SCALE,
    MIN_VALIDATOR_DEPOSIT,
    MAX_EXTERNAL_REWARD,
    OWNER_COMMISSION_ACCOUNT,
    UNKNOWN_VAL_ID,
    COINBASE_IMMUTABLE_ARGS_VERSION
} from "../../src/shmonad/Constants.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { UpgradeableBeacon } from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import { LibClone } from "@solady/utils/LibClone.sol";
import { LegacyCoinbaseMock } from "../common/mocks/LegacyCoinbaseMock.sol";

/// @notice Helper recipient that always reverts on receiving ETH to simulate transfer failure
contract RevertingRecipient {
    receive() external payable {
        revert("nope");
    }
}

/// @notice Commission recipient that triggers recovery of another coinbase's unpaid rewards during settlement.
contract CoinbaseDonationCallback {
    CoinbaseUpgradeable internal immutable i_recoveryCoinbase;

    constructor(CoinbaseUpgradeable recoveryCoinbase) {
        i_recoveryCoinbase = recoveryCoinbase;
    }

    receive() external payable {
        i_recoveryCoinbase.donateUnpaidRewardsToShMonad();
    }
}

contract CoinbaseTest is ShMonadBaseTest {
    // Primary validator/auth for the default deployed Coinbase in setUp
    address internal validatorAuth;
    uint64 internal valId;
    Coinbase internal coinbase;

    function setUp() public override {
        super.setUp();

        // Mirror ValidatorRegistry.addValidator() flow to deploy a per-validator coinbase proxy via CREATE2.
        // 1) Register a validator in the staking precompile mock
        validatorAuth = makeAddr("validatorAuth_Main");
        valId = staking.registerValidator(validatorAuth);

        // 2) Deploy the coinbase proxy using ShMonad's addValidator(validatorId) entrypoint
        address predicted = shMonad.previewCoinbaseAddress(valId);
        vm.startPrank(deployer);
        address deployed = shMonad.addValidator(valId);
        vm.stopPrank();

        // 3) Sanity: deterministic address matches prediction. We cast to the legacy Coinbase ABI because the
        // upgradeable proxy intentionally preserves the same external selectors for the runtime surface.
        assertEq(deployed, predicted, "CREATE2 address should match preview");
        coinbase = Coinbase(payable(deployed));

        // 4) Minimal stake so the validator has non-zero epoch stake after one epoch change
        vm.deal(validatorAuth, 2 ether);
        vm.prank(validatorAuth);
        staking.delegate{ value: 2 ether }(valId);
        staking.harnessSyscallOnEpochChange(false);
    }

    // -------------------------------------------------- //
    //                    Constructor                      
    // -------------------------------------------------- //

    function test_CoinbaseProxy_addValidator_emitsInitialEventsAndSetsState() public {
        // Goal: Deploy a fresh coinbase proxy via addValidator and validate its initialized runtime behavior:
        // - Emits PriorityCommissionRateUpdated(0, initial)
        // - Emits MEVCommissionRateUpdated(0, initial)
        // - Emits CommissionRecipientUpdated(0, authAddress)
        // - Sets SHMONAD, VAL_ID, AUTH_ADDRESS, and initial config correctly

        address newAuth = makeAddr("validatorAuth_New");
        uint64 newValId = staking.registerValidator(newAuth);

        // Set a non-zero commission in the precompile so initialization picks it up
        vm.prank(newAuth);
        staking.changeCommission(newValId, 20e16); // 20%

        address predicted = shMonad.previewCoinbaseAddress(newValId);

        // Expect the initialization events from the soon-to-be-deployed coinbase proxy
        vm.expectEmit(true, true, false, true, predicted);
        emit Coinbase.PriorityCommissionRateUpdated(0, 20e16);

        vm.expectEmit(true, true, false, true, predicted);
        emit Coinbase.MEVCommissionRateUpdated(0, 20e16);

        vm.expectEmit(true, true, false, true, predicted);
        emit Coinbase.CommissionRecipientUpdated(address(0), newAuth);

        vm.startPrank(deployer);
        address deployed = shMonad.addValidator(newValId);
        vm.stopPrank();

        Coinbase c = Coinbase(payable(deployed));

        // State checks
        assertEq(address(c.SHMONAD()), address(shMonad), "SHMONAD should be ShMonad");
        assertEq(c.VAL_ID(), newValId, "VAL_ID should match");
        assertEq(c.AUTH_ADDRESS(), newAuth, "AUTH_ADDRESS should match precompile auth");
        assertEq(c.getPriorityCommissionRate(), 20e16, "initial commission should come from precompile");
        assertEq(c.getMEVCommissionRate(), 20e16, "initial MEV commission should come from precompile");
        assertEq(c.getCommissionRecipient(), newAuth, "initial recipient should be validator auth");
    }

    function test_Coinbase_constructor_revertsForUnknownValidator() public {
        // Goal: Constructor should revert if validatorId is not found in precompile
        uint64 unknownValId = 999_999;
        vm.expectRevert(abi.encodeWithSelector(Coinbase.ValidatorNotFoundInPrecompile.selector, unknownValId));
        new Coinbase(unknownValId);
    }

    function test_CoinbaseUpgradeable_initialize_withReadableLegacyCoinbase_migratesOperationalConfig_butKeepsPrecompileAuth()
        public
    {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        vm.prank(standaloneAuth);
        staking.changeCommission(standaloneValId, 22e16);

        address legacyRecipient = makeAddr("legacyReadableRecipient");
        LegacyCoinbaseMock legacy = new LegacyCoinbaseMock({
            valId: standaloneValId,
            shMonad: address(this),
            authAddress: makeAddr("legacyStaleAuth"),
            commissionRecipient: legacyRecipient,
            priorityCommissionRate: 15e16,
            mevCommissionRate: 8e16,
            donationRate: 5e16,
            unpaidCommission: 0.3 ether,
            unpaidRewards: 0.7 ether,
            revertOnRead: false
        });

        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId, address(legacy));

        assertEq(standalone.AUTH_ADDRESS(), standaloneAuth, "auth should be sourced from precompile");
        assertEq(standalone.getCommissionRecipient(), legacyRecipient, "commission recipient should migrate");
        assertEq(standalone.getPriorityCommissionRate(), 15e16, "priority commission should migrate");
        assertEq(standalone.getMEVCommissionRate(), 8e16, "MEV commission should migrate");
        assertEq(standalone.getShMonadDonationRate(), 5e16, "donation rate should migrate");
        (uint256 unpaidCommission, uint256 unpaidRewards) = standalone.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "unpaid commission should remain on legacy coinbase");
        assertEq(unpaidRewards, 0, "unpaid rewards should remain on legacy coinbase");
    }

    function test_CoinbaseUpgradeable_initialize_withUnreadableLegacyCoinbase_fallsBackToPrecompileDefaults() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth2");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        vm.prank(standaloneAuth);
        staking.changeCommission(standaloneValId, 21e16);

        LegacyCoinbaseMock legacy = new LegacyCoinbaseMock({
            valId: standaloneValId,
            shMonad: address(this),
            authAddress: makeAddr("legacyUnreadableAuth"),
            commissionRecipient: makeAddr("legacyUnreadableRecipient"),
            priorityCommissionRate: 15e16,
            mevCommissionRate: 8e16,
            donationRate: 5e16,
            unpaidCommission: 0.3 ether,
            unpaidRewards: 0.7 ether,
            revertOnRead: true
        });

        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId, address(legacy));

        assertEq(standalone.AUTH_ADDRESS(), standaloneAuth, "fallback auth should be sourced from precompile");
        assertEq(standalone.getCommissionRecipient(), standaloneAuth, "fallback recipient should remain precompile auth");
        assertEq(standalone.getPriorityCommissionRate(), 21e16, "fallback priority rate should remain precompile rate");
        assertEq(standalone.getMEVCommissionRate(), 21e16, "fallback MEV rate should remain precompile rate");
        assertEq(standalone.getShMonadDonationRate(), 0, "fallback donation rate should remain default");
        (uint256 unpaidCommission, uint256 unpaidRewards) = standalone.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "fallback should keep unpaid commission at zero");
        assertEq(unpaidRewards, 0, "fallback should keep unpaid rewards at zero");
    }

    function test_CoinbaseUpgradeable_initialize_withMismatchedLegacyValId_fallsBackToPrecompileDefaults() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuthMismatchedLegacy");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        vm.prank(standaloneAuth);
        staking.changeCommission(standaloneValId, 19e16);

        LegacyCoinbaseMock legacy = new LegacyCoinbaseMock({
            valId: standaloneValId + 1,
            shMonad: address(this),
            authAddress: makeAddr("legacyMismatchedAuth"),
            commissionRecipient: makeAddr("legacyMismatchedRecipient"),
            priorityCommissionRate: 15e16,
            mevCommissionRate: 8e16,
            donationRate: 5e16,
            unpaidCommission: 0,
            unpaidRewards: 0,
            revertOnRead: false
        });

        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId, address(legacy));

        assertEq(standalone.AUTH_ADDRESS(), standaloneAuth, "fallback auth should come from precompile");
        assertEq(standalone.getCommissionRecipient(), standaloneAuth, "recipient should not import mismatched legacy");
        assertEq(standalone.getPriorityCommissionRate(), 19e16, "priority rate should remain precompile default");
        assertEq(standalone.getMEVCommissionRate(), 19e16, "MEV rate should remain precompile default");
        assertEq(standalone.getShMonadDonationRate(), 0, "donation should remain default");
    }

    function test_CoinbaseUpgradeable_initialize_withInvalidLegacyRecipient_fallsBackToPrecompileDefaults() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuthZeroLegacyRecipient");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        vm.prank(standaloneAuth);
        staking.changeCommission(standaloneValId, 18e16);

        LegacyCoinbaseMock legacy = new LegacyCoinbaseMock({
            valId: standaloneValId,
            shMonad: address(this),
            authAddress: makeAddr("legacyZeroRecipientAuth"),
            commissionRecipient: address(0),
            priorityCommissionRate: 15e16,
            mevCommissionRate: 8e16,
            donationRate: 5e16,
            unpaidCommission: 0,
            unpaidRewards: 0,
            revertOnRead: false
        });

        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId, address(legacy));

        assertEq(standalone.AUTH_ADDRESS(), standaloneAuth, "fallback auth should come from precompile");
        assertEq(standalone.getCommissionRecipient(), standaloneAuth, "zero legacy recipient should not import");
        assertEq(standalone.getPriorityCommissionRate(), 18e16, "priority rate should remain precompile default");
        assertEq(standalone.getMEVCommissionRate(), 18e16, "MEV rate should remain precompile default");
        assertEq(standalone.getShMonadDonationRate(), 0, "donation should remain default");
    }

    function test_CoinbaseUpgradeable_initialize_withInvalidLegacyRateSum_fallsBackToPrecompileDefaults() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuthInvalidLegacyRates");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        vm.prank(standaloneAuth);
        staking.changeCommission(standaloneValId, 17e16);

        LegacyCoinbaseMock legacy = new LegacyCoinbaseMock({
            valId: standaloneValId,
            shMonad: address(this),
            authAddress: makeAddr("legacyInvalidRatesAuth"),
            commissionRecipient: makeAddr("legacyInvalidRatesRecipient"),
            priorityCommissionRate: 80e16,
            mevCommissionRate: 8e16,
            donationRate: 21e16,
            unpaidCommission: 0,
            unpaidRewards: 0,
            revertOnRead: false
        });

        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId, address(legacy));

        assertEq(standalone.AUTH_ADDRESS(), standaloneAuth, "fallback auth should come from precompile");
        assertEq(standalone.getCommissionRecipient(), standaloneAuth, "invalid legacy rates should not import");
        assertEq(standalone.getPriorityCommissionRate(), 17e16, "priority rate should remain precompile default");
        assertEq(standalone.getMEVCommissionRate(), 17e16, "MEV rate should remain precompile default");
        assertEq(standalone.getShMonadDonationRate(), 0, "donation should remain default");
    }

    function test_CoinbaseUpgradeable_identityGetters_readFromImmutableArgs() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth3");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);
        CoinbaseUpgradeable standalone = _deployStandaloneUpgradeableCoinbase(standaloneValId);

        assertEq(standalone.VAL_ID(), standaloneValId, "VAL_ID should decode from immutable args");
        assertEq(standalone.SHMONAD(), address(this), "SHMONAD should decode from immutable args");
        assertEq(standalone.SELF(), address(standalone), "SELF should always be proxy address");
    }

    function test_CoinbaseUpgradeable_initialize_revertsForWrongValidatorId() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth4");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon),
            _buildCoinbaseImmutableArgs(COINBASE_IMMUTABLE_ARGS_VERSION, standaloneValId, address(this)),
            keccak256(abi.encodePacked("standalone-no-init", standaloneValId))
        );
        CoinbaseUpgradeable standalone = CoinbaseUpgradeable(payable(proxy));

        vm.expectRevert(
            abi.encodeWithSelector(
                CoinbaseUpgradeable.CoinbaseInitializerValidatorIdMismatch.selector, standaloneValId, standaloneValId + 1
            )
        );
        standalone.initialize(standaloneValId + 1, address(0));
    }

    function test_CoinbaseUpgradeable_initialize_revertsForNonShMonadCaller() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth5");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon),
            _buildCoinbaseImmutableArgs(COINBASE_IMMUTABLE_ARGS_VERSION, standaloneValId, address(this)),
            keccak256(abi.encodePacked("standalone-non-shmonad", standaloneValId))
        );
        CoinbaseUpgradeable standalone = CoinbaseUpgradeable(payable(proxy));

        address nonShMonadCaller = makeAddr("nonShMonadCaller");
        vm.prank(nonShMonadCaller);
        vm.expectRevert(CoinbaseUpgradeable.OnlyShMonadCaller.selector);
        standalone.initialize(standaloneValId, address(0));
    }

    function test_CoinbaseUpgradeable_initialize_revertsForUnknownValidator() public {
        uint64 unknownValId = 999_999;

        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon),
            _buildCoinbaseImmutableArgs(COINBASE_IMMUTABLE_ARGS_VERSION, unknownValId, address(this)),
            keccak256(abi.encodePacked("standalone-unknown-validator", unknownValId))
        );
        CoinbaseUpgradeable standalone = CoinbaseUpgradeable(payable(proxy));

        vm.expectRevert(
            abi.encodeWithSelector(CoinbaseUpgradeable.ValidatorNotFoundInPrecompile.selector, unknownValId)
        );
        standalone.initialize(unknownValId, address(0));
    }

    function test_CoinbaseUpgradeable_revertsForMalformedImmutableArgsLength() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth6");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        bytes memory malformedArgs = abi.encodePacked(
            COINBASE_IMMUTABLE_ARGS_VERSION, standaloneValId, address(this), uint8(0x99)
        );
        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon), malformedArgs, keccak256(abi.encodePacked("standalone-malformed", standaloneValId))
        );
        CoinbaseUpgradeable standalone = CoinbaseUpgradeable(payable(proxy));

        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.CoinbaseImmutableArgsLengthMismatch.selector, 30));
        standalone.VAL_ID();
    }

    function test_CoinbaseUpgradeable_revertsForImmutableArgsVersionMismatch() public {
        address standaloneAuth = makeAddr("standaloneUpgradeableAuth7");
        uint64 standaloneValId = staking.registerValidator(standaloneAuth);

        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon),
            _buildCoinbaseImmutableArgs(2, standaloneValId, address(this)),
            keccak256(abi.encodePacked("standalone-version-mismatch", standaloneValId))
        );
        CoinbaseUpgradeable standalone = CoinbaseUpgradeable(payable(proxy));

        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.CoinbaseImmutableArgsVersionMismatch.selector, 2));
        standalone.VAL_ID();
    }

    function _deployStandaloneUpgradeableCoinbase(uint64 validatorId) internal returns (CoinbaseUpgradeable standalone) {
        bytes memory args = _buildCoinbaseImmutableArgs(COINBASE_IMMUTABLE_ARGS_VERSION, validatorId, address(this));
        return _deployStandaloneUpgradeableCoinbase(validatorId, args, address(0));
    }

    function _deployStandaloneUpgradeableCoinbase(uint64 validatorId, address legacyCoinbase)
        internal
        returns (CoinbaseUpgradeable standalone)
    {
        bytes memory args = _buildCoinbaseImmutableArgs(COINBASE_IMMUTABLE_ARGS_VERSION, validatorId, address(this));
        return _deployStandaloneUpgradeableCoinbase(validatorId, args, legacyCoinbase);
    }

    function _buildCoinbaseImmutableArgs(uint8 version, uint64 validatorId, address shMonadAddress)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(version, validatorId, shMonadAddress);
    }

    function _deployStandaloneUpgradeableCoinbase(uint64 validatorId, bytes memory immutableArgs, address legacyCoinbase)
        internal
        returns (CoinbaseUpgradeable standalone)
    {
        CoinbaseUpgradeable implementation = new CoinbaseUpgradeable();
        UpgradeableBeacon beacon = new UpgradeableBeacon(address(implementation), address(this));
        address proxy = LibClone.deployDeterministicERC1967BeaconProxy(
            address(beacon), immutableArgs, keccak256(abi.encodePacked("standalone", validatorId, immutableArgs))
        );
        standalone = CoinbaseUpgradeable(payable(proxy));
        standalone.initialize(validatorId, legacyCoinbase);
    }

    // -------------------------------------------------- //
    //                      Process()                     
    // -------------------------------------------------- //

    function test_Coinbase_process_success_DistributesRewardsAndPaysCommission() public {
        // Goal: process() should pay commission, then forward the remainder via externalReward
        // Steps:
        // 1) Set commission rate and recipient by AUTH_ADDRESS
        // 2) Fund coinbase > 1 MON to satisfy precompile minimum
        // 3) Call process() as ShMonad and validate balances + unclaimedRewards

        address recipient = makeAddr("commissionRecipient");

        uint256 commissionRate = 10e16; // 10%
        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(commissionRate);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        // Fund the coinbase contract with 11 ETH
        vm.deal(address(this), 11 ether);
        (bool ok,) = address(coinbase).call{ value: 11 ether }("");
        assertTrue(ok, "funding coinbase should succeed");

        // Process as ShMonad (onlyShMonad)
        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed");

        // Commission = 10% of 11 ETH = 1.1 ETH
        assertEq(recipient.balance, 1.1 ether, "commission recipient should receive 10%");

        // Remainder (9.9 ETH) is sent to precompile and tracked as unclaimed rewards
        (
            ,
            ,
            ,
            ,
            ,
            uint256 unclaimedRewards,
            ,
            ,
            ,
            ,
            ,
            
        ) = staking.getValidator(valId);
        assertEq(unclaimedRewards, 9.9 ether, "unclaimed rewards should equal the remainder");

        // Coinbase should be emptied
        assertEq(address(coinbase).balance, 0, "coinbase should forward all funds");
    }

    function test_Coinbase_process_emitsCoinbaseSettled_onFullSuccess() public {
        // Goal: process() emits an exact settlement breakdown for a full-success payout.
        uint256 commissionRate = 10e16; // 10%
        uint256 donationRate = 5e16; // 5%
        uint256 funded = 20 ether;

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(commissionRate);
        coinbase.updateShMonadDonationRate(donationRate);
        vm.stopPrank();

        vm.deal(address(this), funded);
        (bool ok,) = address(coinbase).call{ value: funded }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 expectedPriorityCommission = funded * commissionRate / SCALE;
        uint256 expectedDonation = funded * donationRate / SCALE;
        uint256 expectedPriorityStakers = funded - expectedPriorityCommission - expectedDonation;

        vm.expectEmit(false, false, false, true, address(coinbase));
        emit Coinbase.CoinbaseSettled(
            funded,
            expectedPriorityCommission,
            expectedDonation,
            expectedPriorityStakers,
            expectedPriorityStakers,
            expectedPriorityCommission,
            expectedDonation,
            0,
            0
        );

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed");
    }

    function test_Coinbase_handleMEVPayable_revertsWhenZero() public {
        // Goal: handleMEVPayable should reject zero-value MEV transfers
        vm.prank(address(shMonad));
        vm.expectRevert(Coinbase.MEVMustExceedZero.selector);
        coinbase.handleMEVPayable();
    }

    function test_Coinbase_handleMEVPayable_splitsCommissionAndRewards() public {
        // Goal: MEV payables should be split by mevCommissionRate and paid out on process()
        address recipient = makeAddr("mevRecipient");
        uint256 mevCommissionRate = 25e16; // 25%
        uint256 mevAmount = 4 ether;

        vm.startPrank(validatorAuth);
        coinbase.updateMEVCommissionRate(mevCommissionRate);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        // Fund ShMonad so it can forward MEV to the coinbase contract.
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        coinbase.handleMEVPayable{ value: mevAmount }();

        uint256 recipientBefore = recipient.balance;
        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed");

        uint256 expectedCommission = mevAmount * mevCommissionRate / SCALE;
        uint256 expectedRewards = mevAmount - expectedCommission;

        assertEq(recipient.balance - recipientBefore, expectedCommission, "MEV commission should be paid");
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);
        assertEq(afterUnclaimed - beforeUnclaimed, expectedRewards, "MEV rewards should be applied");
        assertEq(address(coinbase).balance, 0, "coinbase should be emptied after process");
    }

    function test_Coinbase_handleMEVPayable_emitsMEVReceived() public {
        // Goal: handleMEVPayable emits exact MEV split values used for unpaid accounting.
        uint256 mevCommissionRate = 25e16; // 25%
        uint256 mevAmount = 4 ether;
        uint256 expectedCommission = mevAmount * mevCommissionRate / SCALE;
        uint256 expectedRewards = mevAmount - expectedCommission;

        vm.prank(validatorAuth);
        coinbase.updateMEVCommissionRate(mevCommissionRate);

        vm.expectEmit(false, false, false, true, address(coinbase));
        emit Coinbase.MEVReceived(mevAmount, expectedCommission, expectedRewards);

        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        coinbase.handleMEVPayable{ value: mevAmount }();
    }

    function test_Coinbase_process_returnsFalseWhenRewardBelowMinPayout() public {
        // Goal: If rewardPortion < MIN_VALIDATOR_DEPOSIT, process returns false and pays no commission
        // Steps:
        // 1) Set commission to zero so rewardPortion == balance
        // 2) Fund just below MIN_VALIDATOR_DEPOSIT and call process()

        // Ensure recipient unchanged
        address beforeRecipient = coinbase.getCommissionRecipient();

        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(0);

        // Fund with just below the payout floor
        uint256 tiny = MIN_VALIDATOR_DEPOSIT - 1;
        vm.deal(address(this), tiny);
        (bool ok,) = address(coinbase).call{ value: tiny }("");
        assertTrue(ok, "funding coinbase with tiny amount should succeed");

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertFalse(success, "process should return false for dust");

        // No commission should be paid
        assertEq(coinbase.getCommissionRecipient(), beforeRecipient, "recipient unchanged");
        assertEq(beforeRecipient.balance, 0, "no commission should be paid for dust");
        // Funds remain in coinbase (no transfers)
        assertEq(address(coinbase).balance, tiny, "coinbase keeps dust on failed process");
    }

    function test_Coinbase_process_tracksUnpaidRewardsWhenExternalRewardReverts() public {
        address inactiveAuth = makeAddr("inactiveRewardAuth");
        uint64 inactiveValId = staking.registerValidator(inactiveAuth);

        vm.prank(deployer);
        Coinbase inactiveCoinbase = Coinbase(payable(shMonad.addValidator(inactiveValId)));

        vm.prank(inactiveAuth);
        inactiveCoinbase.updatePriorityCommissionRate(0);

        uint256 funded = MIN_VALIDATOR_DEPOSIT;
        vm.deal(address(this), funded);
        (bool ok,) = address(inactiveCoinbase).call{ value: funded }("");
        assertTrue(ok, "funding inactive coinbase should succeed");

        vm.expectEmit(false, false, false, true, address(inactiveCoinbase));
        emit Coinbase.CoinbaseSettled(funded, 0, 0, funded, 0, 0, 0, funded, 0);

        vm.prank(address(shMonad));
        bool success = inactiveCoinbase.process();
        assertFalse(success, "failed externalReward should return false");

        (uint256 unpaidCommission, uint256 unpaidRewards) = inactiveCoinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "no commission should be unpaid");
        assertEq(unpaidRewards, funded, "reward payout failure should be tracked as unpaid");
        assertEq(address(inactiveCoinbase).balance, funded, "failed reward should remain on coinbase");
    }

    function test_Coinbase_donateUnpaidRewardsToShMonad_donatesOnlyDelegateRewardsWhenNotRewardable() public {
        address inactiveAuth = makeAddr("donateInactiveAuth");
        uint64 inactiveValId = staking.registerValidator(inactiveAuth);

        vm.prank(deployer);
        Coinbase inactiveCoinbase = Coinbase(payable(shMonad.addValidator(inactiveValId)));
        CoinbaseUpgradeable inactiveUpgradeable = CoinbaseUpgradeable(payable(address(inactiveCoinbase)));

        uint256 mevAmount = 5 ether;
        uint256 mevCommissionRate = 2e17; // 20%
        vm.prank(inactiveAuth);
        inactiveCoinbase.updateMEVCommissionRate(mevCommissionRate);

        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        inactiveCoinbase.handleMEVPayable{ value: mevAmount }();

        address proposerAuth = makeAddr("donationProposerAuth");
        uint64 proposerValId = staking.registerValidator(proposerAuth);
        uint256 activeStake = staking.ACTIVE_VALIDATOR_STAKE();
        vm.deal(proposerAuth, activeStake);
        vm.prank(proposerAuth);
        staking.delegate{ value: activeStake }(proposerValId);
        staking.harnessSyscallOnEpochChange(false);

        vm.prank(deployer);
        shMonad.addValidator(proposerValId);
        staking.harnessSetProposerValId(proposerValId);

        vm.prank(deployer);
        shMonad.updateBoostCommission(2_500); // 25%

        (uint64 epoch,) = staking.getEpoch();
        staking.harnessSetEpoch(epoch, true);
        (,,,,,, uint256 consensusStake,, uint256 snapshotStake,,,) = staking.getValidator(inactiveValId);
        assertEq(consensusStake, 0, "inactive validator should not be in the upcoming set");
        assertEq(snapshotStake, 0, "inactive validator should not be in the current reward set");

        uint256 expectedCommission = mevAmount * mevCommissionRate / SCALE;
        uint256 expectedRewards = mevAmount - expectedCommission;
        (uint120 queueToStakeBefore,) = shMonad.getGlobalCashFlows(0);
        uint256 shMonadBalanceBefore = address(shMonad).balance;
        uint256 ownerZeroYieldBefore = shMonad.balanceOfZeroYieldTranche(OWNER_COMMISSION_ACCOUNT);
        (,, uint128 totalZeroYieldBefore) = shMonad.globalLiabilities();
        (uint120 globalAllocatedBefore, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (, uint120 proposerNonStakingBefore) = shMonad.getValidatorAllocationRevenue(proposerValId, 0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);

        vm.expectEmit(true, false, false, true, address(inactiveCoinbase));
        emit CoinbaseUpgradeable.UnpaidRewardsDonated(inactiveValId, expectedRewards);

        vm.prank(makeAddr("rewardDonationKeeper"));
        uint256 donatedAmount = inactiveUpgradeable.donateUnpaidRewardsToShMonad();

        (uint256 unpaidCommission, uint256 unpaidRewards) = inactiveCoinbase.getUnpaidBalances();
        (uint120 queueToStakeAfter,) = shMonad.getGlobalCashFlows(0);
        (uint120 globalAllocatedAfter, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);

        assertEq(donatedAmount, expectedRewards, "donation should return delegate reward amount");
        assertEq(unpaidCommission, expectedCommission, "validator commission should remain unpaid");
        assertEq(unpaidRewards, 0, "delegate rewards should clear");
        assertEq(address(inactiveCoinbase).balance, expectedCommission, "coinbase should retain only commission");
        assertEq(address(shMonad).balance - shMonadBalanceBefore, expectedRewards, "ShMonad should receive rewards");
        assertEq(queueToStakeAfter - queueToStakeBefore, expectedRewards, "donated rewards should become yield");
        assertEq(globalEarnedAfter - globalEarnedBefore, expectedRewards, "donated rewards should be smoothed");
        assertEq(globalAllocatedAfter, globalAllocatedBefore, "donation should not allocate current revenue");
        assertEq(
            shMonad.balanceOfZeroYieldTranche(OWNER_COMMISSION_ACCOUNT),
            ownerZeroYieldBefore,
            "donation should not charge boost commission"
        );

        (,, uint128 totalZeroYieldAfter) = shMonad.globalLiabilities();
        (, uint120 proposerNonStakingAfter) = shMonad.getValidatorAllocationRevenue(proposerValId, 0);
        (, uint120 globalNonStakingAfter) = shMonad.getGlobalAllocationRevenue(0);

        assertEq(totalZeroYieldAfter, totalZeroYieldBefore, "donation should not increase zero-yield liability");
        assertEq(
            proposerNonStakingAfter, proposerNonStakingBefore, "donation should not credit proposer allocation revenue"
        );
        assertEq(globalNonStakingAfter, globalNonStakingBefore, "donation should not credit global allocation revenue");
    }

    function test_ShMonad_donateRecoveredCoinbaseRewards_revertsForNonCoinbaseCaller() public {
        uint256 donationAmount = 1 ether;
        address caller = makeAddr("recoveredRewardNonCoinbaseCaller");

        vm.deal(caller, donationAmount);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.InvalidValidatorAddress.selector, caller));
        vm.prank(caller);
        shMonad.donateRecoveredCoinbaseRewards{ value: donationAmount }(valId);
    }

    function test_CoinbaseSettlement_smoothsCallbackRecoveryDonationWithoutAttribution() public {
        address recoveryAuth = makeAddr("callbackRecoveryAuth");
        uint64 recoveryValId = staking.registerValidator(recoveryAuth);

        vm.prank(deployer);
        Coinbase recoveryCoinbase = Coinbase(payable(shMonad.addValidator(recoveryValId)));
        CoinbaseUpgradeable recoveryUpgradeable = CoinbaseUpgradeable(payable(address(recoveryCoinbase)));

        uint256 recoveryMEV = 5 ether;
        uint256 recoveryCommissionRate = 2e17; // 20%
        vm.prank(recoveryAuth);
        recoveryCoinbase.updateMEVCommissionRate(recoveryCommissionRate);

        vm.deal(address(shMonad), recoveryMEV);
        vm.prank(address(shMonad));
        recoveryCoinbase.handleMEVPayable{ value: recoveryMEV }();

        // Keep the callback focused on ShMonad accounting rather than mock precompile gas consumption.
        vm.mockCall(address(staking), abi.encodeCall(IMonadStaking.getEpoch, ()), abi.encode(uint64(1), false));
        vm.mockCall(
            address(staking),
            abi.encodeWithSelector(IMonadStaking.getValidator.selector, recoveryValId),
            abi.encode(
                address(0),
                uint64(0),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                uint256(0),
                bytes(""),
                bytes("")
            )
        );

        CoinbaseDonationCallback callback = new CoinbaseDonationCallback(recoveryUpgradeable);

        uint256 funded = 10 ether;
        uint256 priorityCommissionRate = 2e17; // 20%
        uint256 donationRate = 1e17; // 10%
        uint16 boostCommissionRate = 2_500; // 25%

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(priorityCommissionRate);
        coinbase.updateShMonadDonationRate(donationRate);
        coinbase.updateCommissionRecipient(address(callback));
        vm.stopPrank();

        vm.prank(deployer);
        shMonad.updateBoostCommission(boostCommissionRate);

        uint256 expectedRecoveryCommission = recoveryMEV * recoveryCommissionRate / SCALE;
        uint256 expectedRecoveryDonation = recoveryMEV - expectedRecoveryCommission;
        uint256 expectedCurrentCommission = funded * priorityCommissionRate / SCALE;
        uint256 expectedCurrentDonation = funded * donationRate / SCALE;
        uint256 expectedCurrentBoostCommission = expectedCurrentDonation * boostCommissionRate / BPS_SCALE;
        uint256 expectedCurrentPooledRevenue = expectedCurrentDonation - expectedCurrentBoostCommission;

        (uint120 queueToStakeBefore,) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 validatorEarnedBefore) = shMonad.getValidatorRewards(valId);
        (, uint120 validatorNonStakingBefore) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (,,, uint120 unknownEarnedBefore) = shMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 unknownNonStakingBefore) = shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);
        (uint120 globalAllocatedBefore, uint120 globalEarnedBefore) = shMonad.getGlobalRevenue(0);
        (, uint120 globalNonStakingBefore) = shMonad.getGlobalAllocationRevenue(0);
        (,, uint128 totalZeroYieldBefore) = shMonad.globalLiabilities();
        uint256 ownerZeroYieldBefore = shMonad.balanceOfZeroYieldTranche(OWNER_COMMISSION_ACCOUNT);
        uint256 shMonadBalanceBefore = address(shMonad).balance;

        vm.deal(address(this), funded);
        (bool ok,) = address(coinbase).call{ value: funded }("");
        assertTrue(ok, "funding coinbase should succeed");

        vm.prank(validatorAuth);
        shMonad.processCoinbaseByAuth(valId);

        (uint256 recoveryUnpaidCommission, uint256 recoveryUnpaidRewards) = recoveryCoinbase.getUnpaidBalances();
        (uint120 queueToStakeAfter,) = shMonad.getGlobalCashFlows(0);
        (,,, uint120 validatorEarnedAfter) = shMonad.getValidatorRewards(valId);
        (, uint120 validatorNonStakingAfter) = shMonad.getValidatorAllocationRevenue(valId, 0);
        (,,, uint120 unknownEarnedAfter) = shMonad.getValidatorRewards(UNKNOWN_VAL_ID);
        (, uint120 unknownNonStakingAfter) = shMonad.getValidatorAllocationRevenue(UNKNOWN_VAL_ID, 0);
        (uint120 globalAllocatedAfter, uint120 globalEarnedAfter) = shMonad.getGlobalRevenue(0);
        (, uint120 globalNonStakingAfter) = shMonad.getGlobalAllocationRevenue(0);
        (,, uint128 totalZeroYieldAfter) = shMonad.globalLiabilities();
        uint256 ownerZeroYieldAfter = shMonad.balanceOfZeroYieldTranche(OWNER_COMMISSION_ACCOUNT);

        assertEq(recoveryUnpaidCommission, expectedRecoveryCommission, "recovery commission should remain unpaid");
        assertEq(recoveryUnpaidRewards, 0, "recovery rewards should clear");
        assertEq(address(recoveryCoinbase).balance, expectedRecoveryCommission, "recovery coinbase keeps commission");
        assertEq(address(callback).balance, expectedCurrentCommission, "callback should keep current commission");
        assertEq(
            address(shMonad).balance - shMonadBalanceBefore,
            expectedRecoveryDonation + expectedCurrentDonation,
            "ShMonad should receive recovery and current donations"
        );

        assertEq(
            queueToStakeAfter - queueToStakeBefore,
            expectedRecoveryDonation + expectedCurrentDonation,
            "recovery and current donation should queue to stake"
        );
        assertEq(
            validatorEarnedAfter - validatorEarnedBefore,
            0,
            "native-inactive donation should not credit validator revenue"
        );
        assertEq(
            validatorNonStakingAfter - validatorNonStakingBefore,
            0,
            "native-inactive donation should not credit validator allocation"
        );
        assertEq(
            unknownEarnedAfter - unknownEarnedBefore,
            expectedCurrentPooledRevenue,
            "current donation should credit placeholder revenue"
        );
        assertEq(
            unknownNonStakingAfter - unknownNonStakingBefore,
            expectedCurrentPooledRevenue,
            "current donation should credit placeholder allocation"
        );
        assertEq(
            globalEarnedAfter - globalEarnedBefore,
            expectedRecoveryDonation + expectedCurrentPooledRevenue,
            "recovery and current donation should enter global revenue"
        );
        assertEq(globalAllocatedAfter, globalAllocatedBefore, "settlement should not allocate revenue");
        assertEq(
            globalNonStakingAfter - globalNonStakingBefore,
            0,
            "native-inactive donation should not credit global allocation"
        );
        assertEq(
            ownerZeroYieldAfter - ownerZeroYieldBefore,
            expectedCurrentBoostCommission,
            "only current donation should charge boost commission"
        );
        assertEq(
            totalZeroYieldAfter - totalZeroYieldBefore,
            expectedCurrentBoostCommission,
            "only current donation should increase zero-yield liability"
        );
    }

    function test_Coinbase_donateUnpaidRewardsToShMonad_revertsWhileValidatorRewardable() public {
        vm.prank(validatorAuth);
        coinbase.updateMEVCommissionRate(0);

        uint256 mevAmount = 3 ether;
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        coinbase.handleMEVPayable{ value: mevAmount }();

        CoinbaseUpgradeable upgradeable = CoinbaseUpgradeable(payable(address(coinbase)));
        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.ValidatorStillRewardable.selector, valId));
        upgradeable.donateUnpaidRewardsToShMonad();

        (uint256 unpaidCommission, uint256 unpaidRewards) = coinbase.getUnpaidBalances();
        assertEq(unpaidCommission, 0, "commission should remain unchanged");
        assertEq(unpaidRewards, mevAmount, "rewardable validator should keep unpaid rewards");
        assertEq(address(coinbase).balance, mevAmount, "coinbase balance should remain unchanged");
    }

    function test_Coinbase_donateUnpaidRewardsToShMonad_revertsWhenValidatorViewUnavailable() public {
        address inactiveAuth = makeAddr("unreadableValidatorAuth");
        uint64 inactiveValId = staking.registerValidator(inactiveAuth);

        vm.prank(deployer);
        Coinbase inactiveCoinbase = Coinbase(payable(shMonad.addValidator(inactiveValId)));
        CoinbaseUpgradeable inactiveUpgradeable = CoinbaseUpgradeable(payable(address(inactiveCoinbase)));

        vm.prank(inactiveAuth);
        inactiveCoinbase.updateMEVCommissionRate(0);

        uint256 mevAmount = 3 ether;
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        inactiveCoinbase.handleMEVPayable{ value: mevAmount }();

        vm.mockCallRevert(
            address(staking),
            abi.encodeWithSelector(IMonadStaking.getValidator.selector, inactiveValId),
            bytes("getValidator failed")
        );

        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.ValidatorStillRewardable.selector, inactiveValId));
        inactiveUpgradeable.donateUnpaidRewardsToShMonad();

        (, uint256 unpaidRewards) = inactiveCoinbase.getUnpaidBalances();
        assertEq(unpaidRewards, mevAmount, "unreadable validator should keep unpaid rewards");
        assertEq(address(inactiveCoinbase).balance, mevAmount, "coinbase balance should remain unchanged");
    }

    function test_Coinbase_donateUnpaidRewardsToShMonad_preservesUpcomingValidatorRewardsDuringDelay() public {
        address incomingAuth = makeAddr("incomingRewardableAuth");
        uint64 incomingValId = staking.registerValidator(incomingAuth);

        vm.prank(deployer);
        Coinbase incomingCoinbase = Coinbase(payable(shMonad.addValidator(incomingValId)));
        CoinbaseUpgradeable incomingUpgradeable = CoinbaseUpgradeable(payable(address(incomingCoinbase)));

        uint256 activeStake = staking.ACTIVE_VALIDATOR_STAKE();
        vm.deal(incomingAuth, activeStake);
        vm.prank(incomingAuth);
        staking.delegate{ value: activeStake }(incomingValId);

        // Snapshot the current set before the scheduled stake enters the upcoming consensus set.
        staking.harnessSyscallSnapshot();
        staking.harnessSyscallOnEpochChange(true);

        (,,,,,, uint256 consensusStake,, uint256 snapshotStake,,,) = staking.getValidator(incomingValId);
        assertEq(consensusStake, activeStake, "validator should be selected for the upcoming set");
        assertEq(snapshotStake, 0, "validator should not yet be in the current reward snapshot");

        vm.prank(incomingAuth);
        incomingCoinbase.updateMEVCommissionRate(0);

        uint256 mevAmount = 3 ether;
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        incomingCoinbase.handleMEVPayable{ value: mevAmount }();

        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.ValidatorStillRewardable.selector, incomingValId));
        incomingUpgradeable.donateUnpaidRewardsToShMonad();

        (, uint256 unpaidRewardsDuringDelay) = incomingCoinbase.getUnpaidBalances();
        assertEq(unpaidRewardsDuringDelay, mevAmount, "upcoming validator should keep unpaid rewards");
        assertEq(address(incomingCoinbase).balance, mevAmount, "coinbase balance should remain unchanged");

        // Once the delay ends, consensus stake becomes the reward basis and the buffered payment can succeed.
        (uint64 epoch,) = staking.getEpoch();
        staking.harnessSetEpoch(epoch, false);
        (,,,,, uint256 unclaimedRewardsBefore,,,,,,) = staking.getValidator(incomingValId);

        vm.prank(address(shMonad));
        bool success = incomingCoinbase.process();

        (,,,,, uint256 unclaimedRewardsAfter,,,,,,) = staking.getValidator(incomingValId);
        (, uint256 unpaidRewardsAfterDelay) = incomingCoinbase.getUnpaidBalances();
        assertTrue(success, "processing should succeed after the delay");
        assertEq(unclaimedRewardsAfter - unclaimedRewardsBefore, mevAmount, "buffered rewards should reach staking");
        assertEq(unpaidRewardsAfterDelay, 0, "paid rewards should clear");
        assertEq(address(incomingCoinbase).balance, 0, "coinbase should forward the buffered rewards");
    }

    function test_Coinbase_donateUnpaidRewardsToShMonad_revertsDuringDelaySnapshotRewardability() public {
        address delayAuth = makeAddr("delayRewardableAuth");
        uint64 delayValId = staking.registerValidator(delayAuth);

        vm.prank(deployer);
        Coinbase delayCoinbase = Coinbase(payable(shMonad.addValidator(delayValId)));
        CoinbaseUpgradeable delayUpgradeable = CoinbaseUpgradeable(payable(address(delayCoinbase)));

        uint256 activeStake = staking.ACTIVE_VALIDATOR_STAKE();
        vm.deal(delayAuth, activeStake);
        vm.prank(delayAuth);
        staking.delegate{ value: activeStake }(delayValId);
        staking.harnessSyscallOnEpochChange(false);
        staking.harnessSyscallSnapshot();

        vm.prank(delayAuth);
        staking.undelegate(delayValId, activeStake, 1);
        staking.harnessSyscallOnEpochChange(true);

        (,,,,,, uint256 consensusStake,, uint256 snapshotStake,,,) = staking.getValidator(delayValId);
        assertEq(consensusStake, 0, "consensus stake should be zero during delay test");
        assertEq(snapshotStake, activeStake, "snapshot stake should remain rewardable during delay");

        uint256 mevAmount = 3 ether;
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        delayCoinbase.handleMEVPayable{ value: mevAmount }();

        vm.expectRevert(abi.encodeWithSelector(CoinbaseUpgradeable.ValidatorStillRewardable.selector, delayValId));
        delayUpgradeable.donateUnpaidRewardsToShMonad();

        (, uint256 unpaidRewards) = delayCoinbase.getUnpaidBalances();
        assertEq(unpaidRewards, mevAmount, "snapshot-rewardable validator should keep unpaid rewards");
        assertEq(address(delayCoinbase).balance, mevAmount, "coinbase balance should remain unchanged");

        // A stale snapshot no longer represents rewardability after the delay, so recovery remains available.
        (uint64 epoch,) = staking.getEpoch();
        staking.harnessSetEpoch(epoch, false);
        uint256 shMonadBalanceBefore = address(shMonad).balance;

        uint256 donatedAmount = delayUpgradeable.donateUnpaidRewardsToShMonad();

        (, unpaidRewards) = delayCoinbase.getUnpaidBalances();
        assertEq(donatedAmount, mevAmount, "recovery should return the delegate reward amount");
        assertEq(unpaidRewards, 0, "recovered rewards should clear");
        assertEq(address(delayCoinbase).balance, 0, "coinbase should release recovered rewards");
        assertEq(address(shMonad).balance - shMonadBalanceBefore, mevAmount, "ShMonad should receive recovered rewards");
    }

    function test_Coinbase_process_capsRewardBelowExternalLimitAndSucceeds() public {
        // Goal: If available rewards exceed MAX_EXTERNAL_REWARD, process caps the payout to limit-1 MON,
        // sends exactly one externalReward call, and leaves the remainder unpaid for next process.

        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(0);

        // Snapshot unclaimed rewards before
        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);

        // Fund above the precompile limit
        uint256 funded = MAX_EXTERNAL_REWARD + 5 * MIN_VALIDATOR_DEPOSIT;
        vm.deal(address(this), funded);
        (bool ok,) = address(coinbase).call{ value: funded }("");
        assertTrue(ok, "funding coinbase should succeed");

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed when capping reward");

        uint256 expectedPayout = MAX_EXTERNAL_REWARD - MIN_VALIDATOR_DEPOSIT;
        uint256 expectedRemainder = funded - expectedPayout;

        // Unclaimed rewards should increase by the capped payout
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);
        assertEq(afterUnclaimed - beforeUnclaimed, expectedPayout, "applied rewards should match capped payout");

        // Remainder stays on coinbase for next cycle
        assertEq(address(coinbase).balance, expectedRemainder, "remainder should stay in coinbase");
    }

    function test_Coinbase_process_returnsFalseWhenCommissionTransferFails() public {
        // Goal: If commission recipient cannot receive ETH, process returns false and keeps funds
        // Steps:
        // 1) Set commission rate and recipient to a reverting contract
        // 2) Fund coinbase sufficiently large
        // 3) Call process() as ShMonad and expect partial success: rewards paid, commission withheld/unpaid

        RevertingRecipient badRecipient = new RevertingRecipient();

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(50e16); // 50%
        coinbase.updateCommissionRecipient(address(badRecipient));
        vm.stopPrank();

        // Snapshot unclaimed rewards before
        (
            ,
            ,
            ,
            ,
            ,
            uint256 beforeUnclaimed,
            ,
            ,
            ,
            ,
            ,
            
        ) = staking.getValidator(valId);

        vm.deal(address(this), 2 ether);
        (bool ok,) = address(coinbase).call{ value: 2 ether }("");
        assertTrue(ok, "funding coinbase should succeed");

        vm.expectEmit(false, false, false, true, address(coinbase));
        emit Coinbase.CoinbaseSettled(2 ether, 1 ether, 0, 1 ether, 1 ether, 0, 0, 0, 1 ether);

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertFalse(success, "commission transfer failure should return false");

        // Rewards applied, commission kept as unpaid (1 ether each)
        assertEq(address(coinbase).balance, 1 ether, "commission retained on failure");
        assertEq(address(badRecipient).balance, 0, "recipient should not receive funds");

        // Rewards should still be applied even when commission fails
        (
            ,
            ,
            ,
            ,
            ,
            uint256 afterUnclaimed,
            ,
            ,
            ,
            ,
            ,
            
        ) = staking.getValidator(valId);
        assertEq(afterUnclaimed - beforeUnclaimed, 1 ether, "rewards should still be applied");
    }

    function test_Coinbase_process_capsRewardAndStillPaysCommission() public {
        // Goal: When rewards exceed the precompile limit, we cap the payout but still pay commission once.
        address recipient = makeAddr("commissionRecipient2");

        uint256 commissionRate = 10e16; // 10%
        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(commissionRate);
        coinbase.updateCommissionRecipient(recipient);
        vm.stopPrank();

        // Balance large enough to exceed MAX_EXTERNAL_REWARD once commission is applied
        uint256 targetReward = MAX_EXTERNAL_REWARD + 1;
        uint256 funded = (targetReward * SCALE) / (SCALE - commissionRate) + 1;
        vm.deal(address(this), funded);
        (bool ok,) = address(coinbase).call{ value: funded }("");
        assertTrue(ok, "funding coinbase should succeed");

        // Snapshot before
        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);
        uint256 recipientBefore = recipient.balance;

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed when capping reward");

        // Commission paid once
        uint256 expectedCommission = funded * commissionRate / SCALE;
        assertEq(recipient.balance - recipientBefore, expectedCommission, "commission should be paid");

        // Rewards applied only up to capped amount
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);
        uint256 expectedPayout = MAX_EXTERNAL_REWARD - MIN_VALIDATOR_DEPOSIT;
        assertEq(afterUnclaimed - beforeUnclaimed, expectedPayout, "rewards should be capped payout");
    }

    function test_Coinbase_process_paysAccumulatedRewardsWithoutDoubleCounting() public {
        // Goal: unpaid rewards from prior shortfall are added once and not double-counted in payout math
        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(0);

        // Step 1: fund below MIN_VALIDATOR_DEPOSIT; process should fail and keep funds as unpaid
        uint256 first = MIN_VALIDATOR_DEPOSIT / 2;
        vm.deal(address(this), first);
        (bool ok1,) = address(coinbase).call{ value: first }("");
        assertTrue(ok1, "funding coinbase should succeed");

        vm.prank(address(shMonad));
        bool success1 = coinbase.process();
        assertFalse(success1, "process should return false for dust");
        assertEq(address(coinbase).balance, first, "dust retained as unpaid");

        // Step 2: add more to cross the threshold; expect single payout of total first+second
        uint256 second = MIN_VALIDATOR_DEPOSIT - first + 0.1 ether; // small extra over the minimum
        vm.deal(address(this), second);
        (bool ok2,) = address(coinbase).call{ value: second }("");
        assertTrue(ok2, "second funding should succeed");

        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);

        vm.prank(address(shMonad));
        bool success2 = coinbase.process();
        assertTrue(success2, "process should succeed when total exceeds minimum");

        uint256 totalFunded = first + second;
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);
        assertEq(afterUnclaimed - beforeUnclaimed, totalFunded, "all funds applied once");
        assertEq(address(coinbase).balance, 0, "coinbase emptied after payout");
    }

    function test_Coinbase_process_paysUnpaidCommissionOnNextRun() public {
        // Goal: commission that failed previously is tracked as unpaid and paid out on the next process()
        RevertingRecipient badRecipient = new RevertingRecipient();
        address goodRecipient = makeAddr("goodRecipient");
        uint256 commissionRate = 50e16; // 50%

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(commissionRate);
        coinbase.updateCommissionRecipient(address(badRecipient));
        vm.stopPrank();

        vm.deal(address(this), 2 ether);
        (bool ok1,) = address(coinbase).call{ value: 2 ether }("");
        assertTrue(ok1, "funding coinbase should succeed");

        vm.prank(address(shMonad));
        bool success1 = coinbase.process();
        assertFalse(success1, "commission failure should make process return false");
        // Rewards paid (1 ether) but commission kept unpaid (1 ether)
        assertEq(address(coinbase).balance, 1 ether, "commission retained for retry");

        // Switch to good recipient and add new revenue so rewards path also succeeds
        vm.prank(validatorAuth);
        coinbase.updateCommissionRecipient(goodRecipient);

        uint256 before = goodRecipient.balance;
        uint256 rewardsBefore;
        uint256 rewardsAfter;
        (, , , , , rewardsBefore, , , , , , ) = staking.getValidator(valId);

        // Add fresh revenue to trigger rewards success on next process
        // Need enough new revenue so rewards after commission exceed MIN_VALIDATOR_DEPOSIT
        uint256 topUp = 2 ether;
        vm.deal(address(this), topUp);
        (bool ok2,) = address(coinbase).call{ value: topUp }("");
        assertTrue(ok2, "topping up coinbase should succeed");

        vm.prank(address(shMonad));
        bool success2 = coinbase.process();
        assertTrue(success2, "process should succeed after commission recipient fixed");

        // Commission includes unpaid (1 ether) + new commission (1 ether on 2 ether top-up)
        assertEq(goodRecipient.balance - before, 2 ether, "unpaid + new commission should be paid");

        (, , , , , rewardsAfter, , , , , , ) = staking.getValidator(valId);
        assertEq(rewardsAfter - rewardsBefore, 1 ether, "rewards from top-up should be applied");

        assertEq(address(coinbase).balance, 0, "coinbase cleared after payout");
    }

    function test_Coinbase_process_donationFailureDoesNotDoublePayCommission() public {
        // Goal: If donation transfer to ShMonad fails after commission succeeds, we must not re-pay commission on retry.
        address recipient = makeAddr("donationTestRecipient");
        uint256 commissionRate = 20e16; // 20%
        uint256 donationRate = 10e16; // 10%

        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(commissionRate);
        coinbase.updateCommissionRecipient(recipient);
        coinbase.updateShMonadDonationRate(donationRate);
        vm.stopPrank();

        // Snapshot original ShMonad runtime code and replace with a reverting receiver to force donation failure.
        bytes memory originalCode = address(shMonad).code;
        RevertingRecipient badDonationReceiver = new RevertingRecipient();
        vm.etch(address(shMonad), address(badDonationReceiver).code);

        uint256 funded = 10 ether;
        vm.deal(address(this), funded);
        (bool ok,) = address(coinbase).call{ value: funded }("");
        assertTrue(ok, "funding coinbase should succeed");

        uint256 recipientBefore = recipient.balance;
        (, , , , , uint256 beforeUnclaimed, , , , , , ) = staking.getValidator(valId);

        vm.prank(address(shMonad));
        bool success1 = coinbase.process();
        assertFalse(success1, "donation failure should return false");

        uint256 expectedCommission = funded * commissionRate / SCALE;
        uint256 expectedDonation = funded * donationRate / SCALE;
        uint256 expectedRewards = funded - expectedCommission - expectedDonation;

        // Commission paid once, rewards applied, and the failed donation remains as raw coinbase balance.
        // Donations are best-effort; they are not tracked in the unpaid accounting buffers.
        assertEq(recipient.balance - recipientBefore, expectedCommission, "commission should be paid once");
        (, , , , , uint256 afterUnclaimed, , , , , , ) = staking.getValidator(valId);
        assertEq(afterUnclaimed - beforeUnclaimed, expectedRewards, "rewards should be applied");
        assertEq(address(coinbase).balance, expectedDonation, "failed donation should remain on coinbase balance");

        // Restore ShMonad code.
        vm.etch(address(shMonad), originalCode);

        // Disable donation so the leftover amount is treated as normal accrual on retry.
        vm.prank(validatorAuth);
        coinbase.updateShMonadDonationRate(0);

        uint256 recipientMid = recipient.balance;

        vm.prank(address(shMonad));
        bool success2 = coinbase.process();
        assertFalse(success2, "retry on leftover donation alone should return false");

        // Commission is only charged on the leftover amount, not re-paid on the original accrual.
        uint256 expectedCommission2 = expectedDonation * commissionRate / SCALE;
        assertEq(recipient.balance - recipientMid, expectedCommission2, "commission on leftover only");

        // Leftover after commission is below MIN_VALIDATOR_DEPOSIT, so it remains as unpaid rewards.
        assertEq(
            address(coinbase).balance,
            expectedDonation - expectedCommission2,
            "leftover treated as unpaid rewards"
        );
    }

    function test_Coinbase_process_success_WithZeroCommission() public {
        // Goal: With 0% commission, rewards should still be applied and process returns true
        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(0);

        vm.deal(address(this), 2 ether);
        (bool ok,) = address(coinbase).call{ value: 2 ether }("");
        assertTrue(ok, "funding coinbase should succeed");

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed with zero commission");

        // Unclaimed rewards should increase by full amount
        (
            ,
            ,
            ,
            ,
            ,
            uint256 unclaimedRewards,
            ,
            ,
            ,
            ,
            ,
            
        ) = staking.getValidator(valId);
        assertEq(unclaimedRewards, 2 ether, "all funds should be applied as rewards");
        assertEq(address(coinbase).balance, 0, "coinbase should be emptied");
    }

    function test_Coinbase_sendCommissionAndDonation_revertsForExternalCaller() public {
        // Goal: sendCommissionAndRewards is internal-only via onlySelf and must revert for external calls
        vm.expectRevert(Coinbase.OnlySelfCaller.selector);
        coinbase.sendCommissionAndDonation(address(0xBEEF), 1, 1);
    }

    function test_Coinbase_sendRewardsToDelegates_revertsForExternalCaller() public {
        // Goal: sendCommissionAndRewards is internal-only via onlySelf and must revert for external calls
        vm.expectRevert(Coinbase.OnlySelfCaller.selector);
        coinbase.sendRewardsToDelegates(1);
    }

    function test_Coinbase_process_revertsForNonShMonadCaller() public {
        // Goal: onlyShMonad modifier should block external callers
        vm.expectRevert(Coinbase.OnlyShMonadCaller.selector);
        coinbase.process();
    }

    // -------------------------------------------------- //
    //               Commission Configuration             
    // -------------------------------------------------- //

    function test_Coinbase_updateCommissionRate_succeedsAndEmits() public {
        // Goal: AUTH_ADDRESS can update commission rate within [0, SCALE]
        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.PriorityCommissionRateUpdated(0, 15e16);

        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(15e16); // 15%

        assertEq(coinbase.getPriorityCommissionRate(), 15e16, "commission rate should be updated");
    }

    function test_Coinbase_updateCommissionRate_allowsExactRemainingAfterDonation() public {
        vm.startPrank(validatorAuth);
        coinbase.updateShMonadDonationRate(25e16);
        coinbase.updatePriorityCommissionRate(SCALE - 25e16);
        vm.stopPrank();

        assertEq(coinbase.getPriorityCommissionRate(), 75e16, "commission can fill exactly remaining rate");
        assertEq(_getDonationRate(), 25e16, "donation should remain unchanged");
    }

    function test_Coinbase_updateMEVCommissionRate_succeedsAndEmits() public {
        // Goal: AUTH_ADDRESS can update MEV commission rate within [0, SCALE]
        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.MEVCommissionRateUpdated(0, 12e16);

        vm.prank(validatorAuth);
        coinbase.updateMEVCommissionRate(12e16); // 12%

        assertEq(coinbase.getMEVCommissionRate(), 12e16, "MEV commission rate should be updated");
    }

    function test_Coinbase_updateCommissionRate_revertsWhenOverScale() public {
        // Goal: New commission must be <= SCALE
        vm.prank(validatorAuth);
        vm.expectRevert(Coinbase.InvalidCommissionRate.selector);
        coinbase.updatePriorityCommissionRate(SCALE + 1);
    }

    function test_Coinbase_updateMEVCommissionRate_revertsWhenOverScale() public {
        // Goal: New MEV commission must be <= SCALE
        vm.prank(validatorAuth);
        vm.expectRevert(Coinbase.InvalidCommissionRate.selector);
        coinbase.updateMEVCommissionRate(SCALE + 1);
    }

    function test_Coinbase_updateCommissionRate_revertsWhenUnauthorized() public {
        // Goal: Only AUTH_ADDRESS may change the commission rate
        address notAuth = makeAddr("notAuth");
        vm.prank(notAuth);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updatePriorityCommissionRate(5e16);
    }

    function test_Coinbase_updateMEVCommissionRate_revertsWhenUnauthorized() public {
        // Goal: Only AUTH_ADDRESS may change the MEV commission rate
        address notAuth = makeAddr("notAuthMEV");
        vm.prank(notAuth);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateMEVCommissionRate(5e16);
    }

    function test_Coinbase_updateShMonadDonationRate_succeedsAndEmits() public {
        // Goal: AUTH_ADDRESS can update donation rate within [0, SCALE - commission]
        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.DonationRateUpdated(0, 5e16);

        vm.prank(validatorAuth);
        coinbase.updateShMonadDonationRate(5e16); // 5%

        assertEq(_getDonationRate(), 5e16, "donation rate should be updated");
    }

    function test_Coinbase_updateShMonadDonationRate_allowsExactRemainingAfterCommission() public {
        vm.startPrank(validatorAuth);
        coinbase.updatePriorityCommissionRate(30e16);
        coinbase.updateShMonadDonationRate(SCALE - 30e16);
        vm.stopPrank();

        assertEq(coinbase.getPriorityCommissionRate(), 30e16, "commission should remain unchanged");
        assertEq(_getDonationRate(), 70e16, "donation can fill exactly remaining rate");
    }

    function test_Coinbase_updateShMonadDonationRate_revertsWhenCombinedRatesExceedScale() public {
        vm.prank(validatorAuth);
        coinbase.updatePriorityCommissionRate(80e16);

        vm.prank(validatorAuth);
        vm.expectRevert(Coinbase.InvalidDonationRate.selector);
        coinbase.updateShMonadDonationRate(21e16);
    }

    function test_Coinbase_updateCommissionRecipient_succeedsAndEmits() public {
        // Goal: AUTH_ADDRESS can update commission recipient
        address newRecipient = makeAddr("newRecipient");
        address oldRecipient = coinbase.getCommissionRecipient();

        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.CommissionRecipientUpdated(oldRecipient, newRecipient);

        vm.prank(validatorAuth);
        coinbase.updateCommissionRecipient(newRecipient);

        assertEq(coinbase.getCommissionRecipient(), newRecipient, "recipient should be updated");
    }

    function test_Coinbase_updateCommissionRecipient_revertsWhenUnauthorized() public {
        // Goal: Only AUTH_ADDRESS may change the commission recipient
        address newRecipient = makeAddr("unauthRecipient");
        address notAuth = makeAddr("notAuth2");

        vm.prank(notAuth);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateCommissionRecipient(newRecipient);
    }

    function test_Coinbase_updateCommissionRecipient_revertsForZeroAddress() public {
        // Goal: Reject setting commission recipient to address(0)
        vm.prank(validatorAuth);
        vm.expectRevert(Coinbase.RecipientCannotBeZeroAddress.selector);
        coinbase.updateCommissionRecipient(address(0));
    }

    function test_Coinbase_configSettersRevokePreviousAuthImmediatelyAfterRotation() public {
        address newAuth = makeAddr("rotatedConfigAuth");
        address newRecipient = makeAddr("rotatedConfigRecipient");
        _setValidatorAuthAddress(valId, newAuth);

        // Leave the cache stale to prove protected updates follow live staking state.
        assertEq(coinbase.AUTH_ADDRESS(), validatorAuth, "cached auth should remain unchanged");

        vm.startPrank(validatorAuth);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updatePriorityCommissionRate(10e16);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateMEVCommissionRate(10e16);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateShMonadDonationRate(10e16);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateCommissionRateFromStakingConfig();
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateCommissionRecipient(newRecipient);
        vm.stopPrank();

        assertEq(coinbase.getPriorityCommissionRate(), 0, "priority commission should remain unchanged");
        assertEq(coinbase.getMEVCommissionRate(), 0, "MEV commission should remain unchanged");
        assertEq(_getDonationRate(), 0, "donation rate should remain unchanged");
        assertEq(coinbase.getCommissionRecipient(), validatorAuth, "recipient should remain unchanged");
    }

    function test_Coinbase_configSettersAllowCurrentAuthBeforeCacheRefresh() public {
        address newAuth = makeAddr("currentConfigAuth");
        address newRecipient = makeAddr("currentConfigRecipient");
        _setValidatorAuthAddress(valId, newAuth);

        vm.startPrank(newAuth);
        coinbase.updatePriorityCommissionRate(10e16);
        coinbase.updateMEVCommissionRate(20e16);
        coinbase.updateShMonadDonationRate(5e16);
        assertEq(coinbase.getPriorityCommissionRate(), 10e16, "current auth should update priority commission");
        assertEq(coinbase.getMEVCommissionRate(), 20e16, "current auth should update MEV commission");

        coinbase.updateCommissionRateFromStakingConfig();
        coinbase.updateCommissionRecipient(newRecipient);
        vm.stopPrank();

        assertEq(_getDonationRate(), 5e16, "current auth should update donation rate");
        assertEq(coinbase.getCommissionRecipient(), newRecipient, "current auth should update recipient");
        assertEq(coinbase.AUTH_ADDRESS(), validatorAuth, "config updates should not implicitly refresh the cache");
    }

    function test_Coinbase_updateAuthAddress_allowsPreviousAuthDuringRotation() public {
        address newAuth = makeAddr("rotatedAuthOldCaller");
        _setValidatorAuthAddress(valId, newAuth);

        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.AuthAddressUpdated(validatorAuth, newAuth);

        vm.prank(validatorAuth);
        coinbase.updateAuthAddress();

        assertEq(coinbase.AUTH_ADDRESS(), newAuth, "auth should refresh from precompile");
    }

    function test_Coinbase_updateAuthAddress_allowsNewAuthDuringRotation() public {
        address newAuth = makeAddr("rotatedAuthNewCaller");
        _setValidatorAuthAddress(valId, newAuth);

        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.AuthAddressUpdated(validatorAuth, newAuth);

        vm.prank(newAuth);
        coinbase.updateAuthAddress();

        assertEq(coinbase.AUTH_ADDRESS(), newAuth, "new auth caller should be able to finalize rotation");
    }

    function test_Coinbase_updateAuthAddress_revertsForUnauthorizedCaller() public {
        address newAuth = makeAddr("rotatedAuthUnauthorized");
        address notAuth = makeAddr("notAuthUpdateAuth");
        _setValidatorAuthAddress(valId, newAuth);

        vm.prank(notAuth);
        vm.expectRevert(Coinbase.OnlyAuthAddress.selector);
        coinbase.updateAuthAddress();
    }

    function test_Coinbase_updateAuthAddress_revertsWhenAuthUnchanged() public {
        vm.prank(validatorAuth);
        vm.expectRevert(Coinbase.AuthAddressNotChanged.selector);
        coinbase.updateAuthAddress();
    }

    function test_Coinbase_updateCommissionRateFromStakingConfig_succeeds() public {
        // Goal: AUTH_ADDRESS can sync commission rate from precompile
        // Note: Mock sets snapshot/consensus equal, so boundary window has no effect here.

        // Set a distinct commission in precompile first
        vm.prank(validatorAuth);
        staking.changeCommission(valId, 7e16); // 7%

        vm.prank(validatorAuth);
        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.PriorityCommissionRateUpdated(0, 7e16);
        coinbase.updateCommissionRateFromStakingConfig();

        assertEq(coinbase.getPriorityCommissionRate(), 7e16, "commission rate should match precompile");
        assertEq(coinbase.getMEVCommissionRate(), 7e16, "MEV commission rate should match precompile");
    }

    function test_Coinbase_updateCommissionRateFromStakingConfig_capsDonationWhenOverScale() public {
        // Goal: Syncing commission from precompile should trim donation so sum <= SCALE
        vm.prank(validatorAuth);
        coinbase.updateShMonadDonationRate(30e16); // 30%

        vm.prank(validatorAuth);
        staking.changeCommission(valId, 80e16); // 80% -> would make total 110%

        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.DonationRateUpdated(30e16, 20e16);
        vm.expectEmit(true, true, false, true, address(coinbase));
        emit Coinbase.PriorityCommissionRateUpdated(0, 80e16);

        vm.prank(validatorAuth);
        coinbase.updateCommissionRateFromStakingConfig();

        assertEq(coinbase.getPriorityCommissionRate(), 80e16, "commission rate should match precompile");
        assertEq(coinbase.getMEVCommissionRate(), 80e16, "MEV commission rate should match precompile");
        assertEq(_getDonationRate(), 20e16, "donation rate should be capped to keep total at SCALE");
    }

    // -------------------------------------------------- //
    //                        Misc                        
    // -------------------------------------------------- //

    function test_Coinbase_receive_acceptsEth() public {
        // Goal: Contract should accept plain ETH transfers via receive()
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(coinbase).call{ value: 1 ether }("");
        assertTrue(ok, "ETH transfer to coinbase should succeed");
        assertEq(address(coinbase).balance, 1 ether, "balance should increase by 1 ETH");
    }

    function test_Coinbase_getShMonadDonationRate_returnsCurrentRate() public {
        // Goal: donation rate getter reflects the latest configured value
        assertEq(coinbase.getShMonadDonationRate(), 0, "initial donation rate should be 0");

        vm.prank(validatorAuth);
        coinbase.updateShMonadDonationRate(5e16); // 5%

        assertEq(coinbase.getShMonadDonationRate(), 5e16, "donation rate getter should update");
    }

    function test_Coinbase_getUnpaidBalances_tracksMEVAccrualAndSettlement() public {
        // Goal: unpaid balances getter reflects MEV accrual and clears after successful process
        (uint256 commission, uint256 rewards) = coinbase.getUnpaidBalances();
        assertEq(commission, 0, "initial unpaid commission should be 0");
        assertEq(rewards, 0, "initial unpaid rewards should be 0");

        uint256 mevCommissionRate = 25e16; // 25%
        vm.prank(validatorAuth);
        coinbase.updateMEVCommissionRate(mevCommissionRate);

        uint256 mevAmount = MIN_VALIDATOR_DEPOSIT * 4;
        vm.deal(address(shMonad), mevAmount);
        vm.prank(address(shMonad));
        coinbase.handleMEVPayable{ value: mevAmount }();

        uint256 expectedCommission = mevAmount * mevCommissionRate / SCALE;
        uint256 expectedRewards = mevAmount - expectedCommission;

        (commission, rewards) = coinbase.getUnpaidBalances();
        assertEq(commission, expectedCommission, "unpaid commission should track MEV split");
        assertEq(rewards, expectedRewards, "unpaid rewards should track MEV split");

        vm.prank(address(shMonad));
        bool success = coinbase.process();
        assertTrue(success, "process should succeed");

        (commission, rewards) = coinbase.getUnpaidBalances();
        assertEq(commission, 0, "unpaid commission should clear after process");
        assertEq(rewards, 0, "unpaid rewards should clear after process");
    }

    function _getDonationRate() internal view returns (uint256 donationRate) {
        donationRate = coinbase.getShMonadDonationRate();
    }

    function _setValidatorAuthAddress(uint64 validatorId, address newAuthAddress) internal {
        (
            ,
            ,
            ,
            uint256 executionAccumulator,
            ,
            uint256 executionUnclaimedRewards,
            uint256 consensusStake,
            uint256 consensusCommission,
            uint256 snapshotStake,
            uint256 snapshotCommission,
            bytes memory secpPubkey,
            bytes memory blsPubkey
        ) = staking.getValidator(validatorId);

        MockMonadStakingPrecompile.ValidatorSeed[] memory validators = new MockMonadStakingPrecompile.ValidatorSeed[](1);
        validators[0] = MockMonadStakingPrecompile.ValidatorSeed({
            valId: validatorId,
            authAddress: newAuthAddress,
            consensusStake: consensusStake,
            consensusCommission: consensusCommission,
            snapshotStake: snapshotStake,
            snapshotCommission: snapshotCommission,
            executionAccumulator: executionAccumulator,
            executionUnclaimedRewards: executionUnclaimedRewards,
            secpPubkey: secpPubkey,
            blsPubkey: blsPubkey
        });
        staking.harnessUpsertValidators(validators);
    }
}
