// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import { ShMonadBaseTest } from "./BaseTest.t.sol";
import { MONAD_EPOCH_LENGTH } from "../../src/shmonad/Constants.sol";
import { Epoch } from "../../src/shmonad/Types.sol";

abstract contract ShMonadEpochTest is ShMonadBaseTest {
    function _advanceEpochAndCrank() internal {
        if (!useLocalMode) {
            (uint64 stakingEpochExternal,) = staking.getEpoch();
            (uint64 expectedEpochExternal,,,,,,,,) = shMonad.getGlobalEpoch(0);
            if (stakingEpochExternal < expectedEpochExternal) {
                staking.harnessSetEpoch(expectedEpochExternal, false);
            }
        }

        vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
        staking.harnessSyscallOnEpochChange(false);

        if (!useLocalMode) {
            uint64 internalEpochBefore = shMonad.getInternalEpoch();
            for (uint256 i = 0; i < 4; i++) {
                shMonad.harnessCrankGlobalOnly();
                if (shMonad.getInternalEpoch() > internalEpochBefore) {
                    return;
                }
            }

            while (!shMonad.crank()) { }
            require(shMonad.getInternalEpoch() > internalEpochBefore, "fork: crank did not advance internal epoch");
            return;
        }

        while (!shMonad.crank()) { }
    }

    function _advanceEpochAndCrankValidator(uint64 valId) internal {
        _advanceEpochAndCrank();
        if (!useLocalMode) {
            shMonad.harnessCrankValidator(valId);
        }
    }

    function _advanceEpochAndCrankValidator(address validator) internal {
        _advanceEpochAndCrank();
        if (!useLocalMode) {
            uint256 valId = shMonad.getValidatorIdForCoinbase(validator);
            if (valId == 0) return;
            Epoch memory currentEpoch = shMonad.exposeValidatorEpochCurrent(validator);
            shMonad.harnessRollValidatorEpochForwards(validator, currentEpoch.targetStakeAmount);
        }
    }

    function _advanceToInternalEpoch(uint256 targetInternalEpoch) internal {
        while (shMonad.getInternalEpoch() < targetInternalEpoch) {
            _advanceEpochAndCrank();
        }
    }

    function _advanceToInternalEpochForValidator(address validator, uint256 targetInternalEpoch) internal {
        while (shMonad.getInternalEpoch() < targetInternalEpoch) {
            _advanceEpochAndCrankValidator(validator);
        }
    }

    function _activateValidator(address validator, uint64 valId) internal {
        uint256 minStake = staking.MIN_VALIDATE_STAKE();
        vm.deal(validator, minStake);
        vm.prank(validator);
        staking.delegate{ value: minStake }(valId);
    }
}

abstract contract ShMonadValidatorTest is ShMonadEpochTest {
    function _ensureActiveValidator(address validator, string memory tag) internal returns (address coinbase) {
        if (!useLocalMode) {
            (uint64[] memory ids, address[] memory coinbases) = shMonad.listActiveValidators();
            require(ids.length != 0, "no active validators on fork");
            require(coinbases[0] != address(0), "active validator coinbase is zero");
            staking.harnessSetProposerValId(ids[0]);
            return coinbases[0];
        }

        coinbase = validator == address(0) ? makeAddr(tag) : validator;
        vm.prank(deployer);
        uint64 valId = staking.registerValidator(coinbase);
        vm.prank(deployer);
        shMonad.addValidator(valId, coinbase);

        staking.harnessEnsureDelegator(valId, address(shMonad));
        _activateValidator(coinbase, valId);

        bool active;
        for (uint256 i = 0; i < 4; ++i) {
            _advanceEpochAndCrankValidator(valId);
            if (shMonad.isValidatorActive(valId)) {
                active = true;
                break;
            }
        }
        require(active, "validator should be active");
    }

    function _ensureActiveValidatorWithId(
        address validator,
        string memory tag
    )
        internal
        returns (address coinbase, uint64 valId)
    {
        coinbase = _ensureActiveValidator(validator, tag);
        valId = uint64(shMonad.getValidatorIdForCoinbase(coinbase));
        require(valId != 0, "active validator id missing");
    }
}
