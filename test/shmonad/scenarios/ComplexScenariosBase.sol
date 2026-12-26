// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { Epoch } from "src/shmonad/Types.sol";
import { ShMonadBaseTest } from "../../base/BaseTest.t.sol";
import { TestShMonad } from "../../base/helpers/TestShMonad.sol";
import { MockMonadStakingPrecompile } from "src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { MONAD_EPOCH_LENGTH, SCALE } from "src/shmonad/Constants.sol";

contract MaliciousCoinbaseReentrantDeposit {
    address public immutable SHMONAD;
    uint64 public immutable VAL_ID;
    address public immutable AUTH_ADDRESS;
    uint256 public immutable depositAmount;

    bytes public lastRevertData;
    bool public reentryBlocked;

    constructor(address shmonad, uint64 valId, address authAddress, uint256 amount) {
        SHMONAD = shmonad;
        VAL_ID = valId;
        AUTH_ADDRESS = authAddress;
        depositAmount = amount;
    }

    function process() external returns (bool) {
        (bool ok, bytes memory revertData) = SHMONAD.call{ value: depositAmount }(
            abi.encodeWithSignature("deposit(uint256,address)", depositAmount, AUTH_ADDRESS)
        );
        if (!ok) {
            reentryBlocked = true;
            lastRevertData = revertData;
        }

        return true;
    }

    receive() external payable { }
}

abstract contract ComplexScenariosBase is ShMonadBaseTest {
    TestShMonad internal scenarioShMonad;
    MockMonadStakingPrecompile internal stakingMock;

    address internal constant PRECOMPILE = 0x0000000000000000000000000000000000001000;

    address[] internal users;
    address[] internal validatorCoinbases;
    uint64[] internal validatorIds;

    uint256 internal baselinePoolLiquidity;
    uint256 internal baselineTargetLiquidity;
    uint256 internal constant START_BAL = 1_000_000 ether;
    uint128 internal constant VALIDATOR_FEE_RATE = uint128(SCALE / 10); // 10% (1e17)
    bytes4 internal constant REENTRANCY_SELECTOR = bytes4(keccak256("ReentrancyGuardReentrantCall()"));

    function setUp() public virtual override {
        super.setUp();

        scenarioShMonad = TestShMonad(payable(address(shMonad)));
        if (!useLocalMode) {
            _normalizeForkShMonadState(deployer);
        }

        if (PRECOMPILE.code.length == 0) {
            MockMonadStakingPrecompile implementation = new MockMonadStakingPrecompile();
            vm.etch(PRECOMPILE, address(implementation).code);
        }

        stakingMock = MockMonadStakingPrecompile(PRECOMPILE);

        vm.startPrank(deployer);
        // Fees are enabled by default. If a test requires disabling fees,
        // it should use setUnstakeFeeCurve(0, 0).
        vm.stopPrank();

        _seedUsers(4);
        _initValidators(10);

        // Prime allocator with the initial epoch transition so sentinel math is stabilized.
        _advanceEpoch(false);

        baselinePoolLiquidity = scenarioShMonad.getCurrentLiquidity();
        baselineTargetLiquidity = scenarioShMonad.getTargetLiquidity();
    }

    function _initValidators(uint256 count) internal {
        if (useLocalMode) {
            _registerValidators(count);
        } else {
            _useExistingValidators(count);
        }
    }

    function _useExistingValidators(uint256 desiredCount) internal {
        (uint64[] memory ids, address[] memory coinbases) = scenarioShMonad.listActiveValidators();

        uint256 filled;
        for (uint256 i = 0; i < ids.length && filled < desiredCount; i++) {
            uint64 valId = ids[i];
            address coinbase = coinbases[i];
            if (valId == 0 || coinbase == address(0)) continue;

            validatorIds.push(valId);
            validatorCoinbases.push(coinbase);
            unchecked {
                ++filled;
            }
        }

        require(filled == desiredCount, "insufficient active validators in fork");
    }

    function _seedUsers(uint256 count) internal {
        for (uint256 i = 0; i < count; i++) {
            address user = makeAddr(string.concat("User", vm.toString(i)));
            users.push(user);
            vm.deal(user, START_BAL);
            vm.label(user, string.concat("User", vm.toString(i)));
        }
    }

    function _registerValidators(uint256 count) internal {
        uint256 baseIndex = validatorCoinbases.length;
        for (uint256 i = 0; i < count; i++) {
            uint256 idx = baseIndex + i;
            address coinbase = makeAddr(string.concat("Validator", vm.toString(idx)));
            uint64 valId = stakingMock.registerValidator(coinbase);
            vm.deal(coinbase, START_BAL);
            vm.prank(coinbase);
            stakingMock.delegate{ value: START_BAL }(valId);

            validatorCoinbases.push(coinbase);
            validatorIds.push(valId);
            vm.label(coinbase, string.concat("ValCoinbase", vm.toString(idx)));

            vm.prank(deployer);
            scenarioShMonad.addValidator(valId, coinbase);
        }
    }

    function _advanceEpoch(bool inDelay) internal {
        vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
        stakingMock.harnessSyscallOnEpochChange(inDelay);
        while (!scenarioShMonad.crank()) { }
    }

    // Sends validator rewards (e.g., MEV) to the contract, attributing to a specific validator.
    function _sendValidatorRewards(uint256 validatorIndex, uint256 amount, address originator) internal {
        address coinbase = validatorCoinbases[validatorIndex];
        vm.coinbase(coinbase);
        if (originator.balance < amount) {
            vm.deal(originator, amount);
        }
        vm.prank(originator);
        scenarioShMonad.sendValidatorRewards{ value: amount }(validatorIds[validatorIndex], VALIDATOR_FEE_RATE);
        vm.coinbase(address(0));
    }

    // True yield boost helper: donate MON directly as extra yield (no validator attribution).
    function _boostYieldTo(uint256 amount, address originator) internal {
        if (originator.balance < amount) {
            vm.deal(originator, amount);
        }
        vm.prank(originator);
        scenarioShMonad.boostYield{ value: amount }(originator);
    }

    function _deposit(address from, uint256 assets) internal returns (uint256 sharesMinted) {
        vm.prank(from);
        sharesMinted = scenarioShMonad.deposit{ value: assets }(assets, from);
    }

    function _withdraw(address who, uint256 assets) internal returns (uint256 sharesBurned) {
        vm.prank(who);
        sharesBurned = scenarioShMonad.withdraw(assets, who, who);
    }

    function _mint(address from, uint256 shares) internal returns (uint256 assetsIn) {
        assetsIn = scenarioShMonad.previewMint(shares);
        vm.prank(from);
        scenarioShMonad.mint{ value: assetsIn }(shares, from);
    }

    function _advanceEpochs(uint256 count) internal {
        for (uint256 i = 0; i < count; i++) {
            _advanceEpoch(i % 4 == 3);
        }
    }

    // Advances the global epoch and deterministically leaves an exact validator-crank prefix completed.
    function _ensureExactlyFirstNCrankedAmongFirstFive(uint256 n) internal {
        require(n <= 5, "n must be <= 5");

        vm.roll(block.number + MONAD_EPOCH_LENGTH + 1);
        stakingMock.harnessSyscallOnEpochChange(false);
        scenarioShMonad.harnessCrankGlobalOnly();
        for (uint256 i = 0; i < n; ++i) {
            scenarioShMonad.harnessCrankValidator(validatorIds[i]);
        }

        // Final assertions: first `n` cranked; others within first five not cranked.
        for (uint256 i = 0; i < n; i++) {
            Epoch memory eLast = scenarioShMonad.exposeValidatorEpochLast(validatorCoinbases[i]);
            assertTrue(eLast.wasCranked, "expected early validators to be cranked");
        }
        for (uint256 i = n; i < 5; i++) {
            Epoch memory eLast = scenarioShMonad.exposeValidatorEpochLast(validatorCoinbases[i]);
            assertFalse(eLast.wasCranked, "expected later validators to remain uncranked");
        }
    }

    function _feeBpsFromGross(uint256 grossAssets) internal view returns (uint256) {
        if (grossAssets == 0) return 0;
        uint256 fee = scenarioShMonad.quoteFeeFromGrossAssetsNoLiquidityLimit(grossAssets);
        return fee * 10_000 / grossAssets;
    }
}
