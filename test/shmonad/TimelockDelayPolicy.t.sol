//SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Test } from "forge-std/Test.sol";
import { TimelockDelayPolicy } from "../../script/timelock/TimelockDelayPolicy.sol";

contract TimelockDelayPolicyHarness {
    function validate(uint256 chainId, uint256 delay) external pure {
        TimelockDelayPolicy.validate(chainId, delay);
    }
}

contract TimelockDelayPolicyTest is Test {
    TimelockDelayPolicyHarness internal harness;

    function setUp() public {
        harness = new TimelockDelayPolicyHarness();
    }

    function test_testnetRequiresOneDay() public view {
        harness.validate(10143, 1 days);
    }

    function test_mainnetRequiresThreeDays() public view {
        harness.validate(143, 3 days);
    }

    function test_testnetRejectsMainnetDelay() public {
        vm.expectRevert(
            abi.encodeWithSelector(TimelockDelayPolicy.InvalidTimelockDelay.selector, 10143, 3 days, 1 days)
        );
        harness.validate(10143, 3 days);
    }

    function test_mainnetRejectsTestnetDelay() public {
        vm.expectRevert(
            abi.encodeWithSelector(TimelockDelayPolicy.InvalidTimelockDelay.selector, 143, 1 days, 3 days)
        );
        harness.validate(143, 1 days);
    }

    function test_localChainsRemainConfigurable() public view {
        harness.validate(31337, 0);
        harness.validate(31337, 7 days);
    }
}
