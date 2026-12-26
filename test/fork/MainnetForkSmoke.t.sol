// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { BaseTest } from "../base/BaseTest.t.sol";

contract MainnetForkSmokeTest is BaseTest {
    function test_MainnetFork_setUp_Completes() public skipIfLocal {
        if (!forkIsMainnet) {
            vm.skip(true);
        }

        assertEq(address(shMonad), MAINNET_SHMONAD_PROXY, "unexpected ShMonad proxy address");
        assertTrue(STAKING_PRECOMPILE.code.length > 0, "staking precompile mock not etched");
    }

    function test_MainnetFork_seededStakingPrecompileHasDelegations() public skipIfLocal {
        if (!forkIsMainnet) vm.skip(true);
        if (!_envFlag("FORK_MAINNET_SEED_STAKING_PRECOMPILE")) vm.skip(true);

        (uint64 valId, bool ok) = _preferredForkValidatorId();
        if (!ok || valId == 0) vm.skip(true);

        (uint256 stake,,,,,,) = staking.getDelegator(valId, address(shMonad));
        assertGt(stake, 0, "expected seeded stake for ShMonad delegator");
    }
}
