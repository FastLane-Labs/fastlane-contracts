// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

interface IHolisticMONController {
    function balanceOfZeroYieldTranche(address account) external view returns (uint256);

    function globalLiabilities()
        external
        view
        returns (uint128 rewardsPayable, uint128 redemptionsPayable, uint128 totalZeroYieldPayable);

    function transferZeroYieldBalanceFromToken(address from, address to, uint256 amount) external;
}
