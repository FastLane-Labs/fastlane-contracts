// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { BaseTest } from "../base/BaseTest.t.sol";

contract MainnetForkCrankSmokeTest is BaseTest {
    function test_MainnetFork_crank_DoesNotRevert() public skipIfLocal {
        if (!forkIsMainnet) vm.skip(true);
        if (!_envFlag("FORK_MAINNET_SEED_STAKING_PRECOMPILE")) vm.skip(true);

        (uint64 valId, bool ok) = _preferredForkValidatorId();
        if (!ok || valId == 0) vm.skip(true);

        staking.getValidator(valId);
        shMonad.crank();
    }
}
