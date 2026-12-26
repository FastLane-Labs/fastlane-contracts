// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { MockMonadStakingPrecompile } from "src/shmonad/mocks/MockMonadStakingPrecompile.sol";

contract PrecompileSnapshotDecodeTest is Test {
    address internal constant MAINNET_SHMONAD_PROXY = 0x1B68626dCa36c7fE922fD2d55E4f631d962dE19c;

    function _callFfi(string[] memory cmd) external returns (bytes memory) {
        return vm.ffi(cmd);
    }

    function test_PrecompileSnapshotDecode_snapshotAndLoad() public {
        string memory rpcUrl;
        try vm.envString("MONAD_MAINNET_RPC_URL") returns (string memory url) {
            rpcUrl = url;
        } catch {
            vm.skip(true);
        }

        vm.createSelectFork(rpcUrl);
        uint256 forkedBlock = block.number;

        string[] memory cmd = new string[](7);
        cmd[0] = "python3";
        cmd[1] = "script/fork/snapshot_staking_precompile.py";
        cmd[2] = rpcUrl;
        cmd[3] = vm.toString(forkedBlock);
        cmd[4] = vm.toString(MAINNET_SHMONAD_PROXY);
        cmd[5] = "3,6";
        cmd[6] = "8";

        bytes memory snapshot;
        try this._callFfi(cmd) returns (bytes memory out) {
            snapshot = out;
        } catch {
            vm.skip(true);
        }

        (
            uint64 epoch,
            bool inDelay,
            MockMonadStakingPrecompile.ValidatorSeed[] memory validators,
            MockMonadStakingPrecompile.DelegatorSeed[] memory delegators,
            MockMonadStakingPrecompile.WithdrawalSeed[] memory withdrawals
        ) = abi.decode(
            snapshot,
            (
                uint64,
                bool,
                MockMonadStakingPrecompile.ValidatorSeed[],
                MockMonadStakingPrecompile.DelegatorSeed[],
                MockMonadStakingPrecompile.WithdrawalSeed[]
            )
        );

        assertGt(epoch, 0, "epoch should be non-zero");
        (inDelay);
        assertEq(validators.length, 2, "expected 2 validators");
        assertEq(delegators.length, 2, "expected 2 delegators");
        (withdrawals);

        MockMonadStakingPrecompile staking = new MockMonadStakingPrecompile();
        staking.harnessLoadSnapshot(snapshot);

        for (uint256 i = 0; i < validators.length; i++) {
            (address auth,,,,,,,,,,,) = staking.getValidator(validators[i].valId);
            assertEq(auth, validators[i].authAddress, "authAddress mismatch");
            assertTrue(auth != address(0), "authAddress should be non-zero");
        }

        for (uint256 i = 0; i < withdrawals.length; i++) {
            (uint256 amount, uint256 acc, uint64 wEpoch) =
                staking.getWithdrawalRequest(withdrawals[i].valId, MAINNET_SHMONAD_PROXY, withdrawals[i].withdrawalId);
            assertEq(amount, withdrawals[i].amount, "withdrawal amount mismatch");
            assertEq(acc, withdrawals[i].accumulator, "withdrawal accumulator mismatch");
            assertEq(wEpoch, withdrawals[i].epoch, "withdrawal epoch mismatch");
        }
    }
}
