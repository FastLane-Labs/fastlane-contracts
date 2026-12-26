// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { CoinbaseUpgradeable } from "../../../src/shmonad/CoinbaseUpgradeable.sol";

contract CoinbaseUpgradeableV2 is CoinbaseUpgradeable {
    function version() external pure returns (uint256) {
        return 2;
    }
}
