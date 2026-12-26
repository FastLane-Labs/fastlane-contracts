// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { HolisticMON } from "../../../src/shmonad/HolisticMON.sol";

contract HolisticMONV2 is HolisticMON {
    constructor(address shMonad_) HolisticMON(shMonad_) { }

    function version() external pure returns (uint256) {
        return 2;
    }
}
