// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import { Test } from "forge-std/Test.sol";

contract MainnetBytecodeTest is Test {
    // Monad mainnet (143), implementation 0x8Ee4FF5FF50198dcbB7B882A0781F42724Dd095f.
    // Deployment transaction 0xffeb727457e067cfc5b5d02a7af709dedebead868f2a44690bcd58d4fcc72267.
    function test_v12MainnetBytecode() public {
        bytes memory initCode = abi.encodePacked(vm.getCode("src/shmonad/ShMonad.sol:ShMonad"), abi.encode(0x06aB4F89B4abAeE213a8Cf64188DEa47e4AB11EB));
        assertEq(keccak256(initCode), 0xa157ee599572dd1f70078b9cdb987deb7307760b0f76f75f34c8004fd9e2afb3, "deployment input");

        // Run the constructor to populate all immutables before comparing the full runtime, including CBOR.
        address implementation;
        assembly ("memory-safe") {
            implementation := create(0, add(initCode, 32), mload(initCode))
        }
        assertNotEq(implementation, address(0), "deployment failed");
        assertEq(implementation.codehash, 0xbf1546ecae1315f4ddded3a56c8b1463f39a66bff04f4c91471154ad593574cf, "runtime");
    }
}
