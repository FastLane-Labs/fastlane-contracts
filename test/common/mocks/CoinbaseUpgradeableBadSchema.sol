// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { CoinbaseUpgradeable } from "../../../src/shmonad/CoinbaseUpgradeable.sol";

contract CoinbaseUpgradeableBadSchema is CoinbaseUpgradeable {
    function coinbaseImmutableArgsSchemaHash() external pure override returns (bytes32) {
        return keccak256("fastlane.shmonad.coinbase.cwia.v2:bad-schema");
    }
}
