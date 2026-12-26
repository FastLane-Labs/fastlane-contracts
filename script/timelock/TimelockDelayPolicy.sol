//SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

/// @notice Network-locked timelock delays for the ShMonad v1.2 rollout.
/// @dev Local development chains remain configurable, while Monad testnet and mainnet cannot silently use the
///      other network's delay.
library TimelockDelayPolicy {
    uint256 internal constant MONAD_TESTNET_CHAIN_ID = 10_143;
    uint256 internal constant MONAD_MAINNET_CHAIN_ID = 143;
    uint256 internal constant TESTNET_MIN_DELAY = 1 days;
    uint256 internal constant MAINNET_MIN_DELAY = 3 days;

    error InvalidTimelockDelay(uint256 chainId, uint256 actualDelay, uint256 expectedDelay);

    function validate(uint256 chainId, uint256 delay) internal pure {
        (uint256 expectedDelay, bool networkLocked) = expectedMinDelay(chainId);
        if (networkLocked && delay != expectedDelay) {
            revert InvalidTimelockDelay(chainId, delay, expectedDelay);
        }
    }

    function expectedMinDelay(uint256 chainId) internal pure returns (uint256 delay, bool networkLocked) {
        if (chainId == MONAD_TESTNET_CHAIN_ID) return (TESTNET_MIN_DELAY, true);
        if (chainId == MONAD_MAINNET_CHAIN_ID) return (MAINNET_MIN_DELAY, true);
        return (0, false);
    }
}
