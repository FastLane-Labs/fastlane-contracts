// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { PrepareShMonadUpgradeScript } from "../../script/safe/prepare-shmonad-upgrade.s.sol";

contract PrepareShMonadUpgradeHarness is PrepareShMonadUpgradeScript {
    function resolveRpcUrl() external returns (string memory) {
        return _resolveRpcUrl();
    }
}

contract PrepareShMonadUpgradeScriptTest is Test {
    PrepareShMonadUpgradeHarness internal harness;

    function setUp() public {
        harness = new PrepareShMonadUpgradeHarness();
        vm.setEnv("MONAD_TESTNET_RPC_URL", "https://testnet.example");
        vm.setEnv("MONAD_MAINNET_RPC_URL", "https://mainnet.example");
        vm.setEnv("SHMONAD_MULTISIG_RPC_URL", "https://fallback.example");
    }

    function test_resolveRpcUrl_usesTestnetUrlOnTestnet() public {
        vm.chainId(10143);
        assertEq(harness.resolveRpcUrl(), "https://testnet.example");
    }

    function test_resolveRpcUrl_usesMainnetUrlOnMainnet() public {
        vm.chainId(143);
        assertEq(harness.resolveRpcUrl(), "https://mainnet.example");
    }

    function test_resolveRpcUrl_usesExplicitFallbackOnOtherChains() public {
        vm.chainId(31337);
        assertEq(harness.resolveRpcUrl(), "https://fallback.example");
    }
}
