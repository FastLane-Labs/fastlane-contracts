// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { ICoinbase } from "../../../src/shmonad/interfaces/ICoinbase.sol";

contract LegacyCoinbaseMock is ICoinbase {
    uint64 public immutable VAL_ID;
    address public immutable SHMONAD;
    address public immutable SELF;

    address internal s_authAddress;
    address internal s_commissionRecipient;
    uint256 internal s_priorityCommissionRate;
    uint256 internal s_mevCommissionRate;
    uint256 internal s_donationRate;
    uint256 internal s_unpaidCommission;
    uint256 internal s_unpaidRewards;
    bool internal s_revertOnRead;
    bool internal s_forceProcessFailure;

    error LegacyMockUnsupported();

    constructor(
        uint64 valId,
        address shMonad,
        address authAddress,
        address commissionRecipient,
        uint256 priorityCommissionRate,
        uint256 mevCommissionRate,
        uint256 donationRate,
        uint256 unpaidCommission,
        uint256 unpaidRewards,
        bool revertOnRead
    ) {
        VAL_ID = valId;
        SHMONAD = shMonad;
        SELF = address(this);
        s_authAddress = authAddress;
        s_commissionRecipient = commissionRecipient;
        s_priorityCommissionRate = priorityCommissionRate;
        s_mevCommissionRate = mevCommissionRate;
        s_donationRate = donationRate;
        s_unpaidCommission = unpaidCommission;
        s_unpaidRewards = unpaidRewards;
        s_revertOnRead = revertOnRead;
    }

    receive() external payable { }

    function initialize(uint64, address) external pure returns (bool) {
        revert LegacyMockUnsupported();
    }

    function process() external returns (bool success) {
        if (s_forceProcessFailure) return false;

        (success,) = s_commissionRecipient.call{ value: address(this).balance }("");
    }

    function handleMEVPayable() external payable { }

    function updatePriorityCommissionRate(uint256 newCommissionRate) external {
        s_priorityCommissionRate = newCommissionRate;
    }

    function updateMEVCommissionRate(uint256 newCommissionRate) external {
        s_mevCommissionRate = newCommissionRate;
    }

    function updateCommissionRateFromStakingConfig() external { }

    function updateShMonadDonationRate(uint256 newDonationRate) external {
        s_donationRate = newDonationRate;
    }

    function updateCommissionRecipient(address newRecipient) external {
        s_commissionRecipient = newRecipient;
    }

    function updateAuthAddress() external { }

    function getPriorityCommissionRate() external view returns (uint256) {
        _revertIfReadBlocked();
        return s_priorityCommissionRate;
    }

    function getMEVCommissionRate() external view returns (uint256) {
        _revertIfReadBlocked();
        return s_mevCommissionRate;
    }

    function getShMonadDonationRate() external view returns (uint256) {
        _revertIfReadBlocked();
        return s_donationRate;
    }

    function getCommissionRecipient() external view returns (address) {
        _revertIfReadBlocked();
        return s_commissionRecipient;
    }

    function getUnpaidBalances() external view returns (uint256 commission, uint256 rewards) {
        _revertIfReadBlocked();
        return (s_unpaidCommission, s_unpaidRewards);
    }

    function AUTH_ADDRESS() external view returns (address) {
        _revertIfReadBlocked();
        return s_authAddress;
    }

    function setRevertOnRead(bool shouldRevert) external {
        s_revertOnRead = shouldRevert;
    }

    function setForceProcessFailure(bool shouldFail) external {
        s_forceProcessFailure = shouldFail;
    }

    function _revertIfReadBlocked() internal view {
        if (s_revertOnRead) revert LegacyMockUnsupported();
    }
}
