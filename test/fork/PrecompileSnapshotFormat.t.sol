// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { MockMonadStakingPrecompile } from "src/shmonad/mocks/MockMonadStakingPrecompile.sol";

contract PrecompileSnapshotFormatTest is Test {
    address internal constant MAINNET_SHMONAD_PROXY = 0x1B68626dCa36c7fE922fD2d55E4f631d962dE19c;

    function _callFfi(string[] memory cmd) external returns (bytes memory) {
        return vm.ffi(cmd);
    }

    function test_PrecompileSnapshotFormat_snapshot_EmptyValIds() public {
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
        cmd[5] = "";
        cmd[6] = "0";

        bytes memory out;
        try this._callFfi(cmd) returns (bytes memory result) {
            out = result;
        } catch {
            vm.skip(true);
        }

        if (out.length == 0) {
            vm.skip(true);
        }

        (
            uint64 epoch,
            bool inDelay,
            MockMonadStakingPrecompile.ValidatorSeed[] memory validators,
            MockMonadStakingPrecompile.DelegatorSeed[] memory delegators,
            MockMonadStakingPrecompile.WithdrawalSeed[] memory withdrawals
        ) = abi.decode(
            out,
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
        assertEq(validators.length, 0, "expected empty validators");
        assertEq(delegators.length, 0, "expected empty delegators");
        assertEq(withdrawals.length, 0, "expected empty withdrawals");
    }
}
