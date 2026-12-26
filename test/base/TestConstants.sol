// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

contract TestConstants {
    uint256 internal constant BLOCK_PIN_DURATION = 80_000;
    uint88 internal constant UNSTAKE_BLOCK_DELAY = 1_209_600;

    address internal constant TESTNET_FASTLANE_DEPLOYER = 0x78C5d8DF575098a97A3bD1f8DCCEb22D71F3a474;
    address internal constant MONAD_TESTNET_ENTRY_POINT_V07 = 0x0000000071727De22E5E9d8BAf0edAc6f37da032;
    address internal constant MONAD_TESTNET_ENTRY_POINT_V08 = 0x4337084D9E255Ff0702461CF8895CE9E3b5Ff108;

    address internal constant MAINNET_SHMONAD_PROXY = 0x1B68626dCa36c7fE922fD2d55E4f631d962dE19c;
    address internal constant MAINNET_SHMONAD_PROXY_ADMIN = 0x00b16590295092f12F4cec655296B6129C49489C;
    address internal constant MAINNET_SHMONAD_PROXY_ADMIN_OWNER = 0x48a3267BCc4Cf230e9Bc4cae0c11EEbDb9a6A687;
}
