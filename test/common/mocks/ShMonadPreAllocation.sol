// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Policies } from "../../../src/shmonad/Policies.sol";
import { ShMonadStorage } from "../../../src/shmonad/Storage.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {
    EIP1967_ADMIN_SLOT,
    OWNER_COMMISSION_ACCOUNT,
    EPOCHS_TRACKED,
    LAST_VAL_ID
} from "../../../src/shmonad/Constants.sol";

contract ShMonadPreAllocation is Policies {
    using SafeCast for uint256;

    error PreAllocationMockUnsupported();

    constructor(address zeroYieldToken) ShMonadStorage(zeroYieldToken) {
        _disableInitializers();
    }

    function initialize(address deployer) public reinitializer(11) {
        address proxyAdmin = _getProxyAdmin();
        require(msg.sender == proxyAdmin, UnauthorizedInitializer());

        __EIP712_init("ShMonad", "3");
        __Ownable_init(deployer);
        __AtomicUnstakePool_init();
        __ReentrancyGuardTransient_init();
        __StakeTracker_init();
        _clearAllocationStateForLegacyMock();
    }

    function initialize(address deployer, address) external {
        initialize(deployer);
    }

    function updateCodeUpgradeAuthority(address) external pure {
        revert PreAllocationMockUnsupported();
    }

    function _getProxyAdmin() private view returns (address proxyAdmin) {
        assembly ("memory-safe") {
            proxyAdmin := sload(EIP1967_ADMIN_SLOT)
        }
    }

    function _clearAllocationStateForLegacyMock() private {
        delete s_stakeAllocationConfig;

        for (uint256 i; i < EPOCHS_TRACKED; ++i) {
            delete s_turnoverQueueForUnstake[i];
            delete s_globalAllocationRevenue[i];
            delete s_allocationTotals[i];
            delete s_allocationMultiplierSnapshots[i];
            delete s_stakingYieldDeadbandBpsSnapshots[i];
        }
    }

    function requestUnstake(uint256) external pure returns (uint64) {
        revert PreAllocationMockUnsupported();
    }

    function previewRequestUnstake(uint256) external pure returns (uint64) {
        revert PreAllocationMockUnsupported();
    }

    function getMaxUnstakeRequestAmountWithoutDelay() external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function completeUnstake() external pure {
        revert PreAllocationMockUnsupported();
    }

    function depositIsolated(uint64, uint256, address) external payable returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function requestUnstakeIsolated(uint64, uint256) external pure returns (uint64) {
        revert PreAllocationMockUnsupported();
    }

    function completeUnstakeIsolated(uint64) external pure {
        revert PreAllocationMockUnsupported();
    }

    function completeUnstakeIsolatedFor(uint64, address) external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function claimDeactivatedIsolated(uint64, uint256, address) external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function claimDeactivatedIsolatedFor(uint64, uint256, address) external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function agentTransferFromCommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreAllocationMockUnsupported();
    }

    function agentTransferToUncommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreAllocationMockUnsupported();
    }

    function agentWithdrawFromCommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreAllocationMockUnsupported();
    }

    function claimOwnerCommissionAsShares(uint256, address) external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function depositToZeroYieldTranche(uint256, address) external payable {
        revert PreAllocationMockUnsupported();
    }

    function convertZeroYieldTrancheToShares(uint256, address) external pure returns (uint256) {
        revert PreAllocationMockUnsupported();
    }

    function balanceOfZeroYieldTranche(address account) external view returns (uint256) {
        return s_zeroYieldBalances[account];
    }

    function unclaimedOwnerCommission() external view returns (uint256) {
        return s_zeroYieldBalances[OWNER_COMMISSION_ACCOUNT];
    }

    function seedZeroYieldBalance(address account, uint256 amount) external {
        s_zeroYieldBalances[account] += amount;
        s_admin.totalZeroYieldPayable += amount.toUint128();
    }

    /// @notice Seeds the legacy flag state immediately before a pending global roll.
    function seedLegacyActiveSetUpgradeState(uint64 validatorId, uint64 globalEpochMarker) external {
        s_validatorData[validatorId].inActiveSet_Last = true;
        s_validatorData[validatorId].inActiveSet_Current = false;
        s_validatorData[validatorId].activeSetObservationEpoch = 0;
        s_nextValidatorToCrank = LAST_VAL_ID;
        globalEpochPtr_N(0).epoch = globalEpochMarker;
    }
}
