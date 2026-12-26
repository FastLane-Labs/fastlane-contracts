// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { AtomicCapital } from "../../../src/shmonad/Types.sol";
import { AccountingLib } from "../../../src/shmonad/libraries/AccountingLib.sol";

contract AccountingLibHalmosTest {
    function check_atomicAssets_isSaturatingSub(uint128 allocatedAmount, uint128 distributedAmount) public pure {
        AtomicCapital memory atomicCapital =
            AtomicCapital({ allocatedAmount: allocatedAmount, distributedAmount: distributedAmount });

        uint256 expected = allocatedAmount > distributedAmount ? allocatedAmount - distributedAmount : 0;

        assert(AccountingLib.atomicAssets(atomicCapital) == expected);
    }
}
