//SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { UpgradeUtils } from "../../script/upgradeability/UpgradeUtils.sol";
import { HolisticMON } from "../../src/shmonad/HolisticMON.sol";
import { ShMonad } from "../../src/shmonad/ShMonad.sol";
import { IShMonad } from "../../src/shmonad/interfaces/IShMonad.sol";
import { ShMonadErrors } from "../../src/shmonad/Errors.sol";

import { MockProxyImplementation } from "../common/mocks/MockProxyImplementation.sol";
import { HolisticMONV2 } from "../common/mocks/HolisticMONV2.sol";
import { ShMonadV2 } from "../common/mocks/ShMonadV2.sol";
import { CoinbaseUpgradeableV2 } from "../common/mocks/CoinbaseUpgradeableV2.sol";
import { ShMonadPreCoinbaseBeacon } from "../common/mocks/ShMonadPreCoinbaseBeacon.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { LAST_VAL_ID } from "../../src/shmonad/Constants.sol";

contract GovernanceTimelockTest is Test {
    event Transfer(address indexed from, address indexed to, uint256 value);

    struct SystemDeployment {
        TransparentUpgradeableProxy shMonadProxy;
        ProxyAdmin shMonadProxyAdmin;
        TransparentUpgradeableProxy hMonProxy;
        ProxyAdmin hMonProxyAdmin;
        ShMonad shMonad;
        HolisticMON hMon;
    }

    address internal constant STAKING_PRECOMPILE = 0x0000000000000000000000000000000000001000;
    uint256 internal constant MIN_DELAY = 3 days;

    address internal safe = address(0xA11CE);
    address internal deployer = address(0xBEEF);
    address internal executor = address(0xCAFE);

    MockMonadStakingPrecompile internal staking;
    TimelockController internal timelock;
    SystemDeployment internal system;

    function setUp() public {
        vm.label(safe, "Safe");
        vm.label(deployer, "Deployer");
        vm.label(executor, "Executor");

        vm.deal(safe, 100 ether);
        vm.deal(deployer, 100 ether);
        vm.deal(executor, 100 ether);

        _setUpStakingPrecompile();
        system = _deployFreshSystem(safe, safe);
    }

    function test_GovernanceTimelock_freshDeployInitializerSetsExpectedState() public {
        SystemDeployment memory fresh = _deployFreshSystem(safe, address(0x1234));

        assertEq(fresh.shMonad.owner(), safe, "fresh deploy owner mismatch");
        assertEq(fresh.shMonad.getCodeUpgradeAuthority(), address(0x1234), "fresh deploy code authority mismatch");
        assertEq(fresh.shMonad.getZeroYieldToken(), address(fresh.hMonProxy), "fresh deploy zero-yield token mismatch");
        assertEq(fresh.hMon.shMonad(), address(fresh.shMonadProxy), "Holistic MON binding mismatch");
        assertTrue(fresh.hMon.isActivationEnabled(), "Holistic MON activation should be enabled");
        assertTrue(fresh.shMonad.getCoinbaseBeacon() != address(0), "coinbase beacon not initialized");
        assertTrue(
            fresh.shMonad.getCoinbaseBeaconImplementation() != address(0), "coinbase beacon implementation missing"
        );
    }

    function test_GovernanceTimelock_hMonActivationWaitsForBoundShMonadUpgrade() public {
        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin,) = _deployPreBeaconShMonadProxy(safe);
        (TransparentUpgradeableProxy hMonProxy,,) = _deployHolisticMONProxy(address(proxy), safe);

        HolisticMON upgradeHMon = HolisticMON(payable(address(hMonProxy)));
        ShMonadPreCoinbaseBeacon legacyShMonad = ShMonadPreCoinbaseBeacon(payable(address(proxy)));
        address firstHolder = makeAddr("legacyFirstHolder");
        address secondHolder = makeAddr("legacySecondHolder");

        legacyShMonad.seedZeroYieldBalance(secondHolder, 2 ether);
        assertFalse(upgradeHMon.isActivationEnabled(), "activation should remain disabled before the upgrade");

        vm.expectRevert(HolisticMON.ActivationNotEnabled.selector);
        upgradeHMon.activate(firstHolder);

        address[] memory holders = new address[](2);
        holders[0] = firstHolder;
        holders[1] = secondHolder;
        vm.expectRevert(HolisticMON.ActivationNotEnabled.selector);
        upgradeHMon.activate(holders);

        assertFalse(upgradeHMon.isActivated(firstHolder), "zero-balance holder must remain unactivated");
        assertFalse(upgradeHMon.isActivated(secondHolder), "funded holder must remain unactivated");

        // Legacy balance changes during the timelock window must be surfaced at their final value after the upgrade.
        legacyShMonad.seedZeroYieldBalance(firstHolder, 5 ether);
        legacyShMonad.seedZeroYieldBalance(secondHolder, 4 ether);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(HolisticMON.NotShMonad.selector, safe));
        upgradeHMon.enableActivation();

        ShMonad shMonadV12 = new ShMonad(address(hMonProxy));
        vm.prank(safe);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(shMonadV12),
            abi.encodeWithSignature("initialize(address,address)", safe, safe)
        );

        assertTrue(upgradeHMon.isActivationEnabled(), "bound ShMonad upgrade should enable activation");

        vm.expectEmit(true, true, false, true, address(upgradeHMon));
        emit Transfer(address(0), firstHolder, 5 ether);
        vm.expectEmit(true, true, false, true, address(upgradeHMon));
        emit Transfer(address(0), secondHolder, 6 ether);
        upgradeHMon.activate(holders);

        assertTrue(upgradeHMon.isActivated(firstHolder), "first holder should activate after the upgrade");
        assertTrue(upgradeHMon.isActivated(secondHolder), "second holder should activate after the upgrade");
    }

    function test_GovernanceTimelock_upgradeFromPreV12PreservesOwnerAndInstallsTimelockHooks() public {
        TimelockController upgradeTimelock = _deployTimelock(safe);
        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin,) = _deployPreBeaconShMonadProxy(safe);
        (TransparentUpgradeableProxy hMonProxy,,) = _deployHolisticMONProxy(address(proxy), safe);
        ShMonad shMonadV12 = new ShMonad(address(hMonProxy));

        ShMonad upgraded = ShMonad(payable(address(proxy)));
        assertEq(upgraded.owner(), safe, "pre-upgrade owner mismatch");
        assertEq(upgraded.getCoinbaseBeacon(), address(0), "pre-upgrade beacon should be unset");

        vm.prank(safe);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(shMonadV12),
            abi.encodeWithSignature("initialize(address,address)", safe, address(upgradeTimelock))
        );

        assertEq(upgraded.owner(), safe, "owner should be preserved through upgrade");
        assertEq(upgraded.getCodeUpgradeAuthority(), address(upgradeTimelock), "code authority should be installed");
        assertEq(upgraded.getZeroYieldToken(), address(hMonProxy), "Holistic MON binding mismatch");
        assertTrue(HolisticMON(payable(address(hMonProxy))).isActivationEnabled(), "activation should be enabled");
        assertTrue(upgraded.getCoinbaseBeacon() != address(0), "beacon should be initialized");
        assertTrue(upgraded.getCoinbaseBeaconImplementation() != address(0), "beacon implementation should exist");

        address validatorAuth = makeAddr("preV12Validator");
        uint64 validatorId = staking.registerValidator(validatorAuth);
        address predictedCoinbase = upgraded.previewCoinbaseAddress(validatorId);

        vm.prank(safe);
        address deployedCoinbase = upgraded.addValidator(validatorId);

        assertEq(deployedCoinbase, predictedCoinbase, "upgraded proxy should deploy deterministic coinbase proxy");
    }

    function test_GovernanceTimelock_upgradeFromPreV12RequiresIdleAllocationRound() public {
        TimelockController upgradeTimelock = _deployTimelock(safe);
        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin,) = _deployPreBeaconShMonadProxy(safe);
        (TransparentUpgradeableProxy hMonProxy,,) = _deployHolisticMONProxy(address(proxy), safe);

        ShMonadPreCoinbaseBeacon preUpgrade = ShMonadPreCoinbaseBeacon(payable(address(proxy)));
        address validatorAuth = makeAddr("upgradeRoundActiveValidator");
        uint64 validatorId = staking.registerValidator(validatorAuth);

        vm.prank(safe);
        IShMonad(payable(address(proxy))).addValidator(validatorId, makeAddr("upgradeRoundActiveCoinbase"));

        preUpgrade.harnessSetNextValidatorToCrank(validatorId);

        ShMonad shMonadV12 = new ShMonad(address(hMonProxy));
        bytes memory initData = abi.encodeWithSignature("initialize(address,address)", safe, address(upgradeTimelock));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (ITransparentUpgradeableProxy(address(proxy)), address(shMonadV12), initData)
        );
        bytes32 salt = keccak256("SHMONAD_V12_REQUIRES_IDLE_ROUND");
        bytes32 operationId = upgradeTimelock.hashOperation(address(proxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        vm.prank(safe);
        proxyAdmin.transferOwnership(address(upgradeTimelock));

        vm.prank(safe);
        upgradeTimelock.schedule(address(proxyAdmin), 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY + 1);

        vm.prank(executor);
        vm.expectRevert(ShMonadErrors.AllocationRoundInProgress.selector);
        upgradeTimelock.execute(address(proxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        assertTrue(upgradeTimelock.isOperationReady(operationId), "reverted upgrade should remain retryable");
        assertFalse(
            HolisticMON(payable(address(hMonProxy))).isActivationEnabled(),
            "reverted upgrade must not enable activation"
        );

        preUpgrade.harnessSetNextValidatorToCrank(LAST_VAL_ID);
        uint64 internalEpochAtExecution = IShMonad(payable(address(proxy))).getInternalEpoch();

        vm.prank(executor);
        upgradeTimelock.execute(address(proxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        ShMonad upgraded = ShMonad(payable(address(proxy)));
        assertEq(
            upgraded.getAllocationSplitStartEpoch(),
            internalEpochAtExecution + 3,
            "split start epoch should be based on successful execution epoch"
        );
        assertEq(upgraded.getCodeUpgradeAuthority(), address(upgradeTimelock), "code authority should be installed");
        assertTrue(HolisticMON(payable(address(hMonProxy))).isActivationEnabled(), "activation should be enabled");
        assertTrue(upgradeTimelock.isOperationDone(operationId), "successful retry should consume operation");
    }

    function test_GovernanceTimelock_initializeStillRequiresUpgradeAndCall() public {
        (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin,) = _deployPreBeaconShMonadProxy(safe);
        (TransparentUpgradeableProxy hMonProxy,,) = _deployHolisticMONProxy(address(proxy), safe);

        ShMonad shMonadNoInit = new ShMonad(address(hMonProxy));
        vm.prank(safe);
        proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(address(proxy)), address(shMonadNoInit), "");

        ShMonad shMonadProxy = ShMonad(payable(address(proxy)));
        assertEq(shMonadProxy.owner(), safe, "owner should survive non-initializing upgrade");
        assertEq(shMonadProxy.getCoinbaseBeacon(), address(0), "beacon should still be unset without upgradeAndCall");
        assertFalse(
            HolisticMON(payable(address(hMonProxy))).isActivationEnabled(),
            "non-initializing upgrade must not enable activation"
        );

        vm.prank(safe);
        vm.expectRevert(ShMonadErrors.UnauthorizedInitializer.selector);
        shMonadProxy.initialize(safe, safe);

        vm.prank(address(proxyAdmin));
        vm.expectRevert();
        shMonadProxy.initialize(safe, safe);
    }

    function test_GovernanceTimelock_safeOwnerRetainsImmediateOperationalControls() public {
        _activateTimelockGovernance();

        vm.startPrank(safe);
        system.shMonad.setFrozenStatus(true);
        system.shMonad.setClosedStatus(true);
        system.shMonad.updateStakingCommission(111);
        vm.stopPrank();

        (bool frozen, bool closed) = system.shMonad.getGlobalStatus(0);
        (,, uint16 incentiveAlignmentPercentage, uint16 stakingCommission,,) = system.shMonad.getAdminValues();

        assertTrue(frozen, "freeze should remain immediate");
        assertTrue(closed, "close should remain immediate");
        assertEq(stakingCommission, 111, "staking commission should remain owner-controlled");
        assertEq(incentiveAlignmentPercentage, 0, "unexpected unrelated admin mutation");
    }

    function test_GovernanceTimelock_safeCannotUpgradeBeaconDirectlyOnceTimelockInstalled() public {
        _activateTimelockGovernance();

        CoinbaseUpgradeableV2 newBeaconImpl = new CoinbaseUpgradeableV2();

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.NotCodeUpgradeAuthority.selector, safe));
        system.shMonad.upgradeCoinbaseBeaconImplementation(address(newBeaconImpl));
    }

    function test_GovernanceTimelock_shMonadProxyUpgradeRequiresScheduleDelayThenExecute() public {
        _activateTimelockGovernance();

        ShMonadV2 newImplementation = new ShMonadV2(address(system.hMonProxy));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (
                ITransparentUpgradeableProxy(payable(address(system.shMonadProxy))),
                address(newImplementation),
                bytes("")
            )
        );
        bytes32 salt = keccak256("SHMONAD_PROXY_UPGRADE_V2");

        vm.prank(safe);
        timelock.schedule(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);

        vm.expectRevert();
        timelock.execute(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        vm.warp(block.timestamp + MIN_DELAY + 1);
        timelock.execute(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        ShMonadV2 upgraded = ShMonadV2(payable(address(system.shMonadProxy)));
        assertEq(upgraded.owner(), safe, "owner should remain Safe after proxy upgrade");

        vm.prank(safe);
        upgraded.setNewFeature(42);
        assertEq(upgraded.getNewFeature(), 42, "new implementation should be active");
    }

    function test_GovernanceTimelock_hMonProxyUpgradeRequiresScheduleDelayThenExecute() public {
        _activateTimelockGovernance();

        HolisticMONV2 newImplementation = new HolisticMONV2(address(system.shMonadProxy));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (ITransparentUpgradeableProxy(payable(address(system.hMonProxy))), address(newImplementation), bytes(""))
        );
        bytes32 salt = keccak256("HMON_PROXY_UPGRADE_V2");

        vm.prank(safe);
        timelock.schedule(address(system.hMonProxyAdmin), 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY + 1);
        timelock.execute(address(system.hMonProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        HolisticMONV2 upgraded = HolisticMONV2(payable(address(system.hMonProxy)));
        assertEq(upgraded.version(), 2, "Holistic MON proxy should use upgraded implementation");
        assertEq(upgraded.shMonad(), address(system.shMonadProxy), "Holistic MON binding should be preserved");
    }

    function test_GovernanceTimelock_beaconUpgradeRequiresTimelockAndCoversExistingAndNewCoinbases() public {
        _activateTimelockGovernance();

        address firstValidatorAuth = makeAddr("validatorAuthOne");
        uint64 firstValidatorId = staking.registerValidator(firstValidatorAuth);
        vm.prank(safe);
        address firstCoinbase = system.shMonad.addValidator(firstValidatorId);

        (bool hadVersionBefore,) = firstCoinbase.staticcall(abi.encodeWithSignature("version()"));
        assertFalse(hadVersionBefore, "version() should not exist before the beacon upgrade");

        CoinbaseUpgradeableV2 newBeaconImpl = new CoinbaseUpgradeableV2();
        bytes memory beaconUpgradeData =
            abi.encodeCall(IShMonad.upgradeCoinbaseBeaconImplementation, (address(newBeaconImpl)));
        bytes32 salt = keccak256("COINBASE_BEACON_UPGRADE_V2");

        vm.prank(safe);
        timelock.schedule(address(system.shMonadProxy), 0, beaconUpgradeData, bytes32(0), salt, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY + 1);
        timelock.execute(address(system.shMonadProxy), 0, beaconUpgradeData, bytes32(0), salt);

        assertEq(_coinbaseVersion(firstCoinbase), 2, "existing coinbase proxy should see upgraded implementation");

        address secondValidatorAuth = makeAddr("validatorAuthTwo");
        uint64 secondValidatorId = staking.registerValidator(secondValidatorAuth);
        vm.prank(safe);
        address secondCoinbase = system.shMonad.addValidator(secondValidatorId);

        assertEq(secondCoinbase.code.length > 0, true, "second coinbase must be deployed");
        assertEq(_coinbaseVersion(secondCoinbase), 2, "new coinbase proxy should use upgraded beacon implementation");
    }

    function test_GovernanceTimelock_cancelledOperationCannotExecute() public {
        _activateTimelockGovernance();

        ShMonadV2 newImplementation = new ShMonadV2(address(system.hMonProxy));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (
                ITransparentUpgradeableProxy(payable(address(system.shMonadProxy))),
                address(newImplementation),
                bytes("")
            )
        );
        bytes32 salt = keccak256("CANCELLED_SHMONAD_UPGRADE");
        bytes32 operationId =
            timelock.hashOperation(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        vm.prank(safe);
        timelock.schedule(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);

        vm.prank(safe);
        timelock.cancel(operationId);

        vm.warp(block.timestamp + MIN_DELAY + 1);
        vm.expectRevert();
        timelock.execute(address(system.shMonadProxyAdmin), 0, upgradeCallData, bytes32(0), salt);
    }

    function test_GovernanceTimelock_canRotateToNewTimelockAndOldAuthorityLosesAccess() public {
        _activateTimelockGovernance();

        TimelockController newTimelock = _deployTimelock(safe);

        bytes memory transferShMonadAdmin = abi.encodeWithSignature("transferOwnership(address)", address(newTimelock));
        bytes memory transferHMonAdmin = abi.encodeWithSignature("transferOwnership(address)", address(newTimelock));
        bytes memory updateAuthority = abi.encodeCall(IShMonad.updateCodeUpgradeAuthority, (address(newTimelock)));

        bytes32 shMonadAdminSalt = keccak256("ROTATE_SHMONAD_PROXY_ADMIN");
        bytes32 hMonAdminSalt = keccak256("ROTATE_HMON_PROXY_ADMIN");
        bytes32 authoritySalt = keccak256("ROTATE_CODE_UPGRADE_AUTHORITY");

        vm.startPrank(safe);
        timelock.schedule(address(system.shMonadProxyAdmin), 0, transferShMonadAdmin, bytes32(0), shMonadAdminSalt, MIN_DELAY);
        timelock.schedule(address(system.hMonProxyAdmin), 0, transferHMonAdmin, bytes32(0), hMonAdminSalt, MIN_DELAY);
        timelock.schedule(address(system.shMonadProxy), 0, updateAuthority, bytes32(0), authoritySalt, MIN_DELAY);
        vm.stopPrank();

        vm.warp(block.timestamp + MIN_DELAY + 1);
        timelock.execute(address(system.shMonadProxyAdmin), 0, transferShMonadAdmin, bytes32(0), shMonadAdminSalt);
        timelock.execute(address(system.hMonProxyAdmin), 0, transferHMonAdmin, bytes32(0), hMonAdminSalt);
        timelock.execute(address(system.shMonadProxy), 0, updateAuthority, bytes32(0), authoritySalt);

        assertEq(system.shMonadProxyAdmin.owner(), address(newTimelock), "ShMonad ProxyAdmin rotation failed");
        assertEq(system.hMonProxyAdmin.owner(), address(newTimelock), "hMON ProxyAdmin rotation failed");
        assertEq(
            system.shMonad.getCodeUpgradeAuthority(),
            address(newTimelock),
            "code upgrade authority rotation failed"
        );

        CoinbaseUpgradeableV2 beaconImpl = new CoinbaseUpgradeableV2();
        vm.prank(address(timelock));
        vm.expectRevert(abi.encodeWithSelector(ShMonadErrors.NotCodeUpgradeAuthority.selector, address(timelock)));
        system.shMonad.upgradeCoinbaseBeaconImplementation(address(beaconImpl));

        HolisticMONV2 newHMonImplementation = new HolisticMONV2(address(system.shMonadProxy));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (
                ITransparentUpgradeableProxy(payable(address(system.hMonProxy))),
                address(newHMonImplementation),
                bytes("")
            )
        );
        bytes32 salt = keccak256("UPGRADE_WITH_NEW_TIMELOCK");
        bytes32 operationId = newTimelock.hashOperation(address(system.hMonProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        vm.prank(safe);
        newTimelock.schedule(address(system.hMonProxyAdmin), 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);
        assertTrue(newTimelock.isOperationPending(operationId), "new timelock operation should be pending");

        vm.warp(block.timestamp + newTimelock.getMinDelay() + 1);
        assertTrue(newTimelock.isOperationReady(operationId), "new timelock operation should be ready");
        vm.prank(executor);
        newTimelock.execute(address(system.hMonProxyAdmin), 0, upgradeCallData, bytes32(0), salt);

        HolisticMONV2 upgraded = HolisticMONV2(payable(address(system.hMonProxy)));
        assertEq(upgraded.version(), 2, "new timelock should control future proxy upgrades");
    }

    function _activateTimelockGovernance() internal {
        timelock = _deployTimelock(safe);

        vm.startPrank(safe);
        system.shMonad.updateCodeUpgradeAuthority(address(timelock));
        system.hMonProxyAdmin.transferOwnership(address(timelock));
        system.shMonadProxyAdmin.transferOwnership(address(timelock));
        vm.stopPrank();

        assertEq(system.shMonad.getCodeUpgradeAuthority(), address(timelock), "timelock code authority mismatch");
        assertEq(system.hMonProxyAdmin.owner(), address(timelock), "hMON ProxyAdmin owner mismatch");
        assertEq(system.shMonadProxyAdmin.owner(), address(timelock), "ShMonad ProxyAdmin owner mismatch");
    }

    function _setUpStakingPrecompile() internal {
        MockMonadStakingPrecompile tempStaking = new MockMonadStakingPrecompile();
        vm.etch(STAKING_PRECOMPILE, address(tempStaking).code);
        vm.label(STAKING_PRECOMPILE, "MonadStakingPrecompile");

        staking = MockMonadStakingPrecompile(payable(STAKING_PRECOMPILE));

        vm.roll(block.number + 50_000);
        for (uint256 i = 0; i < 3; i++) {
            staking.harnessSyscallOnEpochChange(false);
        }
    }

    function _deployFreshSystem(
        address owner_,
        address codeUpgradeAuthority_
    )
        internal
        returns (SystemDeployment memory deployment)
    {
        vm.startPrank(deployer);

        MockProxyImplementation dummyImplementation = new MockProxyImplementation();
        bytes memory dummyInitData = abi.encodeWithSignature("initialize(address)", owner_);
        (deployment.shMonadProxy, deployment.shMonadProxyAdmin) =
            UpgradeUtils.deployProxy(vm, address(dummyImplementation), owner_, dummyInitData);

        HolisticMON hMonImplementation = new HolisticMON(address(deployment.shMonadProxy));
        bytes memory hMonInitData = abi.encodeWithSignature("initialize()");
        (deployment.hMonProxy, deployment.hMonProxyAdmin) =
            UpgradeUtils.deployProxy(vm, address(hMonImplementation), owner_, hMonInitData);

        ShMonad shMonadImplementation = new ShMonad(address(deployment.hMonProxy));
        bytes memory shMonadInitData =
            abi.encodeWithSignature("initialize(address,address)", owner_, codeUpgradeAuthority_);
        vm.stopPrank();

        vm.prank(owner_);
        deployment.shMonadProxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(deployment.shMonadProxy)),
            address(shMonadImplementation),
            shMonadInitData
        );

        deployment.shMonad = ShMonad(payable(address(deployment.shMonadProxy)));
        deployment.hMon = HolisticMON(payable(address(deployment.hMonProxy)));
    }

    function _deployHolisticMONProxy(
        address shMonadProxyAddress,
        address proxyAdminOwner
    )
        internal
        returns (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, HolisticMON implementation)
    {
        vm.startPrank(deployer);
        implementation = new HolisticMON(shMonadProxyAddress);
        bytes memory initData = abi.encodeWithSignature("initialize()");
        (proxy, proxyAdmin) = UpgradeUtils.deployProxy(vm, address(implementation), proxyAdminOwner, initData);
        vm.stopPrank();
    }

    function _deployPreBeaconShMonadProxy(
        address proxyAdminOwner
    )
        internal
        returns (TransparentUpgradeableProxy proxy, ProxyAdmin proxyAdmin, ShMonadPreCoinbaseBeacon implementation)
    {
        vm.startPrank(deployer);
        MockProxyImplementation dummyImplementation = new MockProxyImplementation();
        bytes memory dummyInitData = abi.encodeWithSignature("initialize(address)", proxyAdminOwner);
        (proxy, proxyAdmin) = UpgradeUtils.deployProxy(vm, address(dummyImplementation), proxyAdminOwner, dummyInitData);
        implementation = new ShMonadPreCoinbaseBeacon();
        vm.stopPrank();

        vm.prank(proxyAdminOwner);
        proxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            address(implementation),
            abi.encodeWithSignature("initialize(address)", proxyAdminOwner)
        );
    }

    function _deployTimelock(address proposer) internal returns (TimelockController newTimelock) {
        address[] memory proposers = new address[](1);
        proposers[0] = proposer;

        address[] memory executors = new address[](1);
        executors[0] = address(0);

        vm.startPrank(deployer);
        newTimelock = new TimelockController(MIN_DELAY, proposers, executors, deployer);
        newTimelock.renounceRole(newTimelock.DEFAULT_ADMIN_ROLE(), deployer);
        vm.stopPrank();

        assertTrue(newTimelock.hasRole(newTimelock.PROPOSER_ROLE(), proposer), "proposer role missing");
        assertTrue(newTimelock.hasRole(newTimelock.CANCELLER_ROLE(), proposer), "canceller role missing");
        assertTrue(newTimelock.hasRole(newTimelock.EXECUTOR_ROLE(), address(0)), "open executor role missing");
        assertFalse(newTimelock.hasRole(newTimelock.DEFAULT_ADMIN_ROLE(), deployer), "admin role should be renounced");
    }

    function _coinbaseVersion(address coinbase) internal view returns (uint256 version) {
        (bool success, bytes memory data) = coinbase.staticcall(abi.encodeWithSignature("version()"));
        require(success, "version() unavailable");
        version = abi.decode(data, (uint256));
    }
}
