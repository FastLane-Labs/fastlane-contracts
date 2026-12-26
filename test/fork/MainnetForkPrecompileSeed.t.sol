// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import { BaseTest } from "../base/BaseTest.t.sol";

contract MainnetForkPrecompileSeedTest is BaseTest {
    function test_MainnetForkPrecompileSeed_getValidator_Works() public skipIfLocal {
        if (!forkIsMainnet) vm.skip(true);
        if (!_envFlag("FORK_MAINNET_SEED_STAKING_PRECOMPILE")) vm.skip(true);

        (uint64 valId, bool ok) = _preferredForkValidatorId();
        if (!ok || valId == 0) vm.skip(true);

        (address auth,,,,,,,,,,,) = staking.getValidator(valId);
        assertTrue(auth != address(0), "expected non-zero authAddress from snapshot");
    }
}
