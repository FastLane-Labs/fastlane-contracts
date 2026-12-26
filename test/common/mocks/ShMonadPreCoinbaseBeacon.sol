// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Policies } from "../../../src/shmonad/Policies.sol";
import { ShMonadStorage } from "../../../src/shmonad/Storage.sol";
import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { EIP1967_ADMIN_SLOT, OWNER_COMMISSION_ACCOUNT } from "../../../src/shmonad/Constants.sol";

contract ShMonadPreCoinbaseBeacon is Policies {
    using SafeCast for uint256;

    error PreBeaconMockUnsupported();

    constructor() ShMonadStorage(address(1)) {
        _disableInitializers();
    }

    function initialize(address deployer) public reinitializer(11) {
        address _proxyAdmin = _getProxyAdmin();
        require(msg.sender == _proxyAdmin, UnauthorizedInitializer());

        __EIP712_init("ShMonad", "3");
        __Ownable_init(deployer);
        __AtomicUnstakePool_init();
        __ReentrancyGuardTransient_init();
        __StakeTracker_init();
    }

    function initialize(address deployer, address) external {
        initialize(deployer);
    }

    function harnessSetNextValidatorToCrank(uint64 validatorId) external {
        s_nextValidatorToCrank = validatorId;
    }

    function updateCodeUpgradeAuthority(address) external pure {
        revert PreBeaconMockUnsupported();
    }

    function _getProxyAdmin() private view returns (address _proxyAdmin) {
        assembly ("memory-safe") {
            _proxyAdmin := sload(EIP1967_ADMIN_SLOT)
        }
    }

    function requestUnstake(uint256) external pure returns (uint64) {
        revert PreBeaconMockUnsupported();
    }

    function previewRequestUnstake(uint256) external pure returns (uint64) {
        revert PreBeaconMockUnsupported();
    }

    function getMaxUnstakeRequestAmountWithoutDelay() external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function completeUnstake() external pure {
        revert PreBeaconMockUnsupported();
    }

    function depositIsolated(uint64, uint256, address) external payable returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function requestUnstakeIsolated(uint64, uint256) external pure returns (uint64) {
        revert PreBeaconMockUnsupported();
    }

    function completeUnstakeIsolated(uint64) external pure {
        revert PreBeaconMockUnsupported();
    }

    function completeUnstakeIsolatedFor(uint64, address) external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function claimDeactivatedIsolated(uint64, uint256, address) external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function claimDeactivatedIsolatedFor(uint64, uint256, address) external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function agentTransferFromCommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreBeaconMockUnsupported();
    }

    function agentTransferToUncommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreBeaconMockUnsupported();
    }

    function agentWithdrawFromCommitted(uint64, address, address, uint256, uint256, bool) external pure {
        revert PreBeaconMockUnsupported();
    }

    function claimOwnerCommissionAsShares(uint256, address) external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
    }

    function depositToZeroYieldTranche(uint256, address) external payable {
        revert PreBeaconMockUnsupported();
    }

    function convertZeroYieldTrancheToShares(uint256, address) external pure returns (uint256) {
        revert PreBeaconMockUnsupported();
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
}
