// SPDX-License-Identifier: MIT
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import { TransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { ITransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import { HolisticMON } from "../../src/shmonad/HolisticMON.sol";

import { MockProxyImplementation } from "../common/mocks/MockProxyImplementation.sol";
import { TestConstants } from "./TestConstants.sol";
import { TestShMonad } from "./helpers/TestShMonad.sol";
import { MockMonadStakingPrecompile } from "../../src/shmonad/mocks/MockMonadStakingPrecompile.sol";
import { EIP1967_ADMIN_SLOT, MIN_VALIDATOR_DEPOSIT } from "../../src/shmonad/Constants.sol";

interface IOwnable {
    function owner() external view returns (address);
}

abstract contract ShMonadBaseTest is Test, TestConstants {
    uint256 internal constant SCALE = 1e18;
    uint48 internal constant TASK_MANAGER_ESCROW_DURATION = 64;
    uint48 internal constant RPC_POLICY_ESCROW_DURATION = 20;
    uint48 internal constant PAYMASTER_ESCROW_DURATION = 64;
    uint256 internal constant PAYMASTER_FEE = 10;
    address internal constant STAKING_PRECOMPILE = 0x0000000000000000000000000000000000001000;

    uint256 internal constant MAINNET_FORK_BLOCK_LAG = 64;
    uint256 internal constant MAINNET_FORK_MAX_PIN_DISTANCE = BLOCK_PIN_DURATION;
    uint256 internal constant MAINNET_MAX_VALIDATORS_TO_SNAPSHOT = 256;
    uint256 internal constant MAINNET_SNAPSHOT_WITHDRAW_ID_MAX = 32;
    uint256 internal constant MAINNET_STORAGE_SLOT_VALIDATOR_EPOCH = 48;

    string internal constant _MAINNET_FORK_CACHE_DIR = "cache/fork-mainnet";
    string internal constant _MAINNET_FORK_PINNED_BLOCK_PATH = "cache/fork-mainnet/pinned-block.txt";

    bool internal useLocalMode = true;
    bool internal forkIsMainnet;

    address internal user = makeAddr("User");
    address internal deployer = TESTNET_FASTLANE_DEPLOYER;
    address internal forkShMonadProxyAdminOwner = MAINNET_SHMONAD_PROXY_ADMIN_OWNER;

    string internal rpcUrl;
    uint256 internal forkBlock;
    bytes32 internal forkTxHash;

    uint256 public userPK;
    address public userEOA;
    TestShMonad public shMonad;
    HolisticMON public hMon;
    MockMonadStakingPrecompile public staking;

    ProxyAdmin internal shMonadProxyAdmin;
    address internal shMonadImpl;

    function setUp() public virtual {
        _determineTestMode();

        if (useLocalMode) {
            _setUpLocally();
        } else {
            _setUpFork();
        }
    }

    function _determineTestMode() internal {
        try vm.envString("FOUNDRY_PROFILE") returns (string memory profile) {
            bytes32 profileHash = keccak256(bytes(profile));
            useLocalMode = profileHash != keccak256(bytes("fork"));
            return;
        } catch { }

        useLocalMode = true;
    }

    function _setUpLocally() internal virtual {
        vm.fee(1 gwei);
        vm.deal(deployer, 2_000 ether);

        _setUpStaking();
        _setUpShMonad();
        _seedBaseLiquidity();
        _seedBaselineValidators();
    }

    function _setUpFork() internal {
        try vm.envString("MONAD_MAINNET_RPC_URL") returns (string memory url) {
            rpcUrl = url;
            forkIsMainnet = true;
        } catch {
            revert("Fork mode requires MONAD_MAINNET_RPC_URL");
        }

        if (forkTxHash != bytes32(0)) {
            vm.createSelectFork(rpcUrl, forkTxHash);
            forkBlock = block.number;
        } else if (forkBlock != 0) {
            vm.createSelectFork(rpcUrl, forkBlock);
        } else {
            forkAtLastDeployOrDailyStart();
        }

        vm.fee(1 gwei);
        _setUpForkMainnet();
    }

    function _setUpForkMainnet() internal {
        vm.deal(MAINNET_SHMONAD_PROXY_ADMIN_OWNER, 1 ether);

        shMonad = TestShMonad(payable(MAINNET_SHMONAD_PROXY));
        deployer = IOwnable(address(shMonad)).owner();
        vm.deal(deployer, 2_000 ether);

        _etchStakingPrecompileMock();

        if (_envFlag("FORK_MAINNET_SEED_STAKING_PRECOMPILE")) {
            _seedStakingPrecompileFromMainnetSnapshot();
        }

        _upgradeShMonadInPlaceOnMainnetFork();

        vm.startPrank(deployer);
        try shMonad.setFrozenStatus(false) { } catch { }
        try shMonad.setClosedStatus(false) { } catch { }
        vm.stopPrank();
    }

    function _setUpStaking() internal {
        MockMonadStakingPrecompile stakingTemplate = new MockMonadStakingPrecompile();
        vm.etch(STAKING_PRECOMPILE, address(stakingTemplate).code);
        vm.label(STAKING_PRECOMPILE, "MonadStakingPrecompile");
        staking = MockMonadStakingPrecompile(payable(STAKING_PRECOMPILE));

        for (uint256 i = 0; i < 6; ++i) {
            _advanceMockEpoch();
        }
    }

    function _setUpShMonad() internal {
        vm.startPrank(deployer);

        address mockImpl = address(new MockProxyImplementation());
        bytes memory mockInitData = abi.encodeWithSignature("initialize(address)", deployer);
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(mockImpl, deployer, mockInitData);

        HolisticMON hMonImpl = new HolisticMON(address(proxy));
        TransparentUpgradeableProxy hMonProxy =
            new TransparentUpgradeableProxy(address(hMonImpl), deployer, abi.encodeWithSignature("initialize()"));

        hMon = HolisticMON(payable(address(hMonProxy)));
        shMonadProxyAdmin = ProxyAdmin(address(uint160(uint256(vm.load(address(proxy), EIP1967_ADMIN_SLOT)))));
        shMonadImpl = address(new TestShMonad(address(hMon)));
        shMonadProxyAdmin.upgradeAndCall(
            ITransparentUpgradeableProxy(address(proxy)),
            shMonadImpl,
            abi.encodeWithSignature("initialize(address,address)", deployer, deployer)
        );

        shMonad = TestShMonad(payable(address(proxy)));
        vm.label(address(hMon), "Holistic MON");
        vm.stopPrank();
    }

    function _advanceMockEpoch() internal {
        vm.roll(block.number + 50_000);
        staking.harnessSyscallOnEpochChange(false);
    }

    function _seedBaseLiquidity() internal {
        vm.prank(deployer);
        shMonad.deposit{ value: 1 ether }(1 ether, deployer);
    }

    function _runCrankCycle() internal {
        _advanceMockEpoch();
        while (!shMonad.crank()) { }
    }

    function _etchStakingPrecompileMock() internal {
        MockMonadStakingPrecompile tempStakingMock = new MockMonadStakingPrecompile();
        vm.etch(STAKING_PRECOMPILE, address(tempStakingMock).code);
        // Etched contracts do not automatically inherit cheatcode access on forked chains.
        // The staking mock uses cheatcodes internally for gas metering and harness controls.
        vm.allowCheatcodes(STAKING_PRECOMPILE);
        vm.label(STAKING_PRECOMPILE, "MonadStakingPrecompile");
        staking = MockMonadStakingPrecompile(payable(STAKING_PRECOMPILE));
    }

    function _upgradeShMonadInPlaceOnMainnetFork() internal {
        ProxyAdmin proxyAdmin = ProxyAdmin(MAINNET_SHMONAD_PROXY_ADMIN);
        vm.startPrank(deployer);
        HolisticMON hMonImpl = new HolisticMON(MAINNET_SHMONAD_PROXY);
        TransparentUpgradeableProxy hMonProxy =
            new TransparentUpgradeableProxy(address(hMonImpl), deployer, abi.encodeWithSignature("initialize()"));
        vm.stopPrank();

        hMon = HolisticMON(payable(address(hMonProxy)));
        address newImpl = address(new TestShMonad(address(hMon)));
        bytes memory initData = abi.encodeWithSignature("initialize(address,address)", deployer, deployer);

        vm.startPrank(forkShMonadProxyAdminOwner);
        try proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(MAINNET_SHMONAD_PROXY), newImpl, initData) { }
        catch {
            proxyAdmin.upgradeAndCall(ITransparentUpgradeableProxy(MAINNET_SHMONAD_PROXY), newImpl, "");
            require(shMonad.getZeroYieldToken() != address(0), "mainnet fork requires configured Holistic MON");
        }
        vm.stopPrank();

        shMonad = TestShMonad(payable(MAINNET_SHMONAD_PROXY));
        deployer = IOwnable(address(shMonad)).owner();
        vm.deal(deployer, 2_000 ether);
        vm.label(address(hMon), "Holistic MON");

        // Keep fork setup cheap for smoke tests. Deeper fork tests normalize explicitly when they need
        // queue state settled before making accounting assertions.
        vm.startPrank(deployer);
        try shMonad.setFrozenStatus(false) { } catch { }
        try shMonad.setClosedStatus(false) { } catch { }
        vm.stopPrank();
    }

    function _seedStakingPrecompileFromMainnetSnapshot() internal {
        string memory valIdsCsv;
        uint64[] memory validatorIds;
        bool hasExplicitList;
        try vm.envString("FORK_MAINNET_VALIDATOR_IDS") returns (string memory ids) {
            valIdsCsv = _trimAscii(ids);
            hasExplicitList = bytes(valIdsCsv).length != 0;
        } catch { }

        if (!hasExplicitList) {
            try shMonad.listActiveValidators() returns (
                uint64[] memory validatorIdsOut,
                address[] memory coinbases
            ) {
                coinbases;
                validatorIds = validatorIdsOut;
                valIdsCsv = _joinCsv(validatorIdsOut);
            } catch {
                valIdsCsv = "";
            }
        }

        string memory withdrawPairsCsv = "";
        if (!hasExplicitList && validatorIds.length != 0) {
            withdrawPairsCsv = _deriveWithdrawalPairsCsv(validatorIds);
        }

        string[] memory cmd = new string[](8);
        cmd[0] = "python3";
        cmd[1] = "script/fork/snapshot_staking_precompile.py";
        cmd[2] = rpcUrl;
        cmd[3] = vm.toString(forkBlock);
        cmd[4] = vm.toString(MAINNET_SHMONAD_PROXY);
        cmd[5] = valIdsCsv;
        cmd[6] = bytes(withdrawPairsCsv).length != 0 ? "0" : vm.toString(MAINNET_SNAPSHOT_WITHDRAW_ID_MAX);
        cmd[7] = withdrawPairsCsv;

        bytes memory snapshot;
        bytes32 cacheKey = keccak256(
            abi.encode(
                block.chainid,
                forkBlock,
                MAINNET_SHMONAD_PROXY,
                valIdsCsv,
                MAINNET_SNAPSHOT_WITHDRAW_ID_MAX,
                withdrawPairsCsv
            )
        );
        string memory cachePath = string.concat(
            _MAINNET_FORK_CACHE_DIR,
            "/staking-precompile-",
            vm.toString(forkBlock),
            "-",
            vm.toString(uint256(cacheKey)),
            ".bin"
        );

        if (vm.exists(cachePath)) {
            snapshot = vm.readFileBinary(cachePath);
        } else {
            try this._callFfi(cmd) returns (bytes memory out) {
                snapshot = out;
            } catch {
                revert("Mainnet precompile snapshot failed (try a more recent fork block)");
            }
            vm.writeFileBinary(cachePath, snapshot);
        }

        if (snapshot.length < 256) {
            revert(string.concat("Mainnet precompile snapshot failed: ", string(snapshot)));
        }

        vm.deal(STAKING_PRECOMPILE, 1e40);
        staking.harnessLoadSnapshot(snapshot);

        (uint64 seedEpoch, bool seedInDelay) = staking.getEpoch();
        if (seedInDelay) {
            staking.harnessSetEpoch(seedEpoch, false);
        }
    }

    function _joinCsv(uint64[] memory vals) internal view returns (string memory out) {
        if (vals.length == 0) return "";

        uint256 count = vals.length;
        if (count > MAINNET_MAX_VALIDATORS_TO_SNAPSHOT) {
            count = MAINNET_MAX_VALIDATORS_TO_SNAPSHOT;
        }

        out = vm.toString(uint256(vals[0]));
        for (uint256 i = 1; i < count; i++) {
            out = string.concat(out, ",", vm.toString(uint256(vals[i])));
        }
    }

    function _preferredForkValidatorId() internal returns (uint64 valId, bool ok) {
        try vm.envString("FORK_MAINNET_VALIDATOR_IDS") returns (string memory ids) {
            string memory trimmed = _trimAscii(ids);
            if (bytes(trimmed).length != 0) {
                return _parseFirstUint64(trimmed);
            }
        } catch { }

        try shMonad.listActiveValidators() returns (uint64[] memory validatorIds, address[] memory coinbases) {
            coinbases;
            if (validatorIds.length != 0) {
                return (validatorIds[0], true);
            }
        } catch { }

        return (0, false);
    }

    function _parseFirstUint64(string memory csv) internal pure returns (uint64 out, bool ok) {
        bytes memory data = bytes(csv);
        uint256 i = 0;
        while (i < data.length && (data[i] == 0x20 || data[i] == 0x09)) i++;
        if (i == data.length) return (0, false);

        uint256 acc = 0;
        bool any = false;
        while (i < data.length) {
            bytes1 c = data[i];
            if (c == "," || c == 0x20 || c == 0x09) break;
            if (c < "0" || c > "9") return (0, false);
            any = true;
            acc = acc * 10 + (uint8(c) - uint8(bytes1("0")));
            if (acc > type(uint64).max) return (0, false);
            i++;
        }
        if (!any) return (0, false);
        return (uint64(acc), true);
    }

    function _deriveWithdrawalPairsCsv(uint64[] memory validatorIds) internal view returns (string memory out) {
        uint256 count = validatorIds.length;
        if (count > MAINNET_MAX_VALIDATORS_TO_SNAPSHOT) {
            count = MAINNET_MAX_VALIDATORS_TO_SNAPSHOT;
        }

        (uint64 internalEpoch,,,,,) = shMonad.getAdminValues();

        if (count != 0) {
            uint64 probeValId = validatorIds[0];
            try shMonad.getValidatorEpochs(probeValId) returns (
                uint64 lastEpoch,
                uint128 lastTargetStakeAmount,
                uint64 currentEpoch,
                uint128 currentTargetStakeAmount
            ) {
                lastTargetStakeAmount;
                currentTargetStakeAmount;
                bool okLast = _validatorEpochSlotMatchesView(probeValId, internalEpoch, -1, lastEpoch);
                bool okCur = _validatorEpochSlotMatchesView(probeValId, internalEpoch, 0, currentEpoch);
                if (!okLast || !okCur) return "";
            } catch {
                return "";
            }
        }

        bool first = true;
        for (uint256 i = 0; i < count; i++) {
            uint64 valId = validatorIds[i];
            for (int256 nDelta = -4; nDelta < 0; nDelta++) {
                (uint8 withdrawalId, bool hasWithdrawal) = _readValidatorEpochWithdrawal(valId, internalEpoch, nDelta);
                if (!hasWithdrawal || withdrawalId == 0) continue;

                string memory pair = string.concat(vm.toString(uint256(valId)), ":", vm.toString(uint256(withdrawalId)));
                if (first) {
                    out = pair;
                    first = false;
                } else {
                    out = string.concat(out, ",", pair);
                }
            }
        }
    }

    function _validatorEpochSlotMatchesView(
        uint64 valId,
        uint64 internalEpoch,
        int256 nDelta,
        uint64 expectedEpoch
    )
        internal
        view
        returns (bool ok)
    {
        bytes32 word = vm.load(address(shMonad), _validatorEpochSlot(valId, internalEpoch, nDelta));
        uint64 epochFromSlot = uint64(uint256(word));
        return epochFromSlot == expectedEpoch;
    }

    function _readValidatorEpochWithdrawal(
        uint64 valId,
        uint64 internalEpoch,
        int256 nDelta
    )
        internal
        view
        returns (uint8 withdrawalId, bool hasWithdrawal)
    {
        bytes32 word = vm.load(address(shMonad), _validatorEpochSlot(valId, internalEpoch, nDelta));
        uint256 packed = uint256(word);
        withdrawalId = uint8(packed >> 64);
        hasWithdrawal = ((packed >> 72) & 0xff) != 0;
    }

    function _validatorEpochSlot(
        uint64 valId,
        uint64 internalEpoch,
        int256 nDelta
    )
        internal
        pure
        returns (bytes32 slot)
    {
        uint256 idx;
        unchecked {
            idx = uint256(int256(uint256(internalEpoch)) + nDelta) % 8;
        }

        bytes32 base = keccak256(abi.encode(valId, MAINNET_STORAGE_SLOT_VALIDATOR_EPOCH));
        slot = bytes32(uint256(base) + idx);
    }

    function _callFfi(string[] memory cmd) external returns (bytes memory) {
        return vm.ffi(cmd);
    }

    function _forkNormalizationQueuesAreEmpty() internal view returns (bool) {
        (uint120 queueToStakeCurrent, uint120 queueForUnstakeCurrent) = shMonad.exposeGlobalAssetsCurrent();
        (uint120 queueToStakeLast, uint120 queueForUnstakeLast) = shMonad.exposeGlobalAssetsLast();
        return queueToStakeCurrent == 0 && queueForUnstakeCurrent == 0 && queueToStakeLast == 0
            && queueForUnstakeLast == 0;
    }

    function _normalizeForkShMonadState(address owner) internal {
        vm.startPrank(owner);
        try shMonad.setFrozenStatus(false) { } catch { }
        try shMonad.setClosedStatus(false) { } catch { }

        // Finish any allocation round inherited from the fork before deciding whether more epochs need normalization.
        // Fork fixtures only need deterministic global accounting here; traversing the full mainnet validator set
        // adds thousands of archive storage reads and can exhaust the RPC request budget before tests begin.
        if (useLocalMode) {
            while (!shMonad.crank()) { }
        } else {
            shMonad.harnessCrankGlobalOnly();
        }

        for (uint256 i = 0; i < 4; ++i) {
            if (_forkNormalizationQueuesAreEmpty()) break;

            uint64 internalEpochBefore = shMonad.getInternalEpoch();
            vm.roll(block.number + 50_000);
            staking.harnessSyscallOnEpochChange(false);
            if (useLocalMode) {
                while (!shMonad.crank()) { }
            } else {
                shMonad.harnessCrankGlobalOnly();
            }
            require(shMonad.getInternalEpoch() > internalEpochBefore, "fork: crank did not advance internal epoch");
        }

        vm.stopPrank();
    }

    function _seedBaselineValidators() internal {
        (uint128 stakedAmount,) = shMonad.exposeGlobalCapitalRaw();
        if (stakedAmount > 0) {
            return;
        }

        vm.startPrank(deployer);
        for (uint64 i = 0; i < 4; ++i) {
            address validator = makeAddr(string.concat("LocalValidator_", vm.toString(i)));
            uint64 validatorId = staking.registerValidator(validator);
            shMonad.addValidator(validatorId, validator);
            staking.harnessEnsureDelegator(validatorId, address(shMonad));
            staking.delegate{ value: MIN_VALIDATOR_DEPOSIT }(validatorId);
        }
        vm.stopPrank();

        _runCrankCycle();
    }

    function _envFlag(string memory key) internal returns (bool enabled) {
        try vm.envString(key) returns (string memory value) {
            bytes32 hashed = keccak256(bytes(value));
            return hashed == keccak256(bytes("1")) || hashed == keccak256(bytes("true"))
                || hashed == keccak256(bytes("TRUE"));
        } catch {
            return false;
        }
    }

    function forkAtLastDeployOrDailyStart() internal {
        vm.createSelectFork(rpcUrl);
        uint256 head = block.number;
        forkBlock = _loadOrCreateMainnetPinnedForkBlock(head);
        vm.createSelectFork(rpcUrl, uint64(forkBlock));
    }

    function _loadOrCreateMainnetPinnedForkBlock(uint256 head) internal returns (uint256 pinned) {
        vm.createDir(_MAINNET_FORK_CACHE_DIR, true);

        uint256 blockLag = MAINNET_FORK_BLOCK_LAG;
        try vm.envString("FORK_MAINNET_FORK_BLOCK_LAG") returns (string memory rawLag) {
            string memory trimmedLag = _trimAscii(rawLag);
            if (bytes(trimmedLag).length != 0) {
                uint256 parsedLag = vm.parseUint(trimmedLag);
                if (parsedLag != 0) {
                    blockLag = parsedLag;
                }
            }
        } catch { }

        try vm.envString("FORK_MAINNET_PIN_BLOCK") returns (string memory rawPinned) {
            string memory trimmedPinned = _trimAscii(rawPinned);
            if (bytes(trimmedPinned).length != 0) {
                pinned = vm.parseUint(trimmedPinned);
                return pinned;
            }
        } catch { }

        if (_envFlag("FORK_MAINNET_ARCHIVE_MODE")) {
            pinned = head - (head % BLOCK_PIN_DURATION);
            vm.writeFile(_MAINNET_FORK_PINNED_BLOCK_PATH, vm.toString(pinned));
            return pinned;
        }

        if (vm.exists(_MAINNET_FORK_PINNED_BLOCK_PATH)) {
            string memory rawFile = vm.readFile(_MAINNET_FORK_PINNED_BLOCK_PATH);
            string memory trimmedFile = _trimAscii(rawFile);
            if (bytes(trimmedFile).length != 0) {
                uint256 parsed = vm.parseUint(trimmedFile);
                if (parsed != 0 && parsed <= head) {
                    uint256 distance = head - parsed;
                    if (distance <= MAINNET_FORK_MAX_PIN_DISTANCE) {
                        return parsed;
                    }
                }
            }
        }

        pinned = head > blockLag ? head - blockLag : head;
        vm.writeFile(_MAINNET_FORK_PINNED_BLOCK_PATH, vm.toString(pinned));
        return pinned;
    }

    function _trimAscii(string memory input) internal pure returns (string memory output) {
        bytes memory data = bytes(input);
        uint256 start;
        while (start < data.length) {
            bytes1 c = data[start];
            if (c != 0x20 && c != 0x09 && c != 0x0a && c != 0x0d) break;
            start++;
        }

        uint256 end = data.length;
        while (end > start) {
            bytes1 c = data[end - 1];
            if (c != 0x20 && c != 0x09 && c != 0x0a && c != 0x0d) break;
            end--;
        }

        bytes memory outBytes = new bytes(end - start);
        for (uint256 i = 0; i < outBytes.length; i++) {
            outBytes[i] = data[start + i];
        }

        output = string(outBytes);
    }

    modifier skipIfLocal() {
        if (useLocalMode) {
            vm.skip(true);
        }
        _;
    }

    modifier skipIfFork() {
        if (!useLocalMode) {
            vm.skip(true);
        }
        _;
    }

    function _currentAtomicLiquidity() internal view returns (uint256 liq) {
        try shMonad.getCurrentLiquidity() returns (uint256 value) {
            liq = value;
        } catch {
            liq = 0;
        }
    }

    function _ensureAtomicLiquidity(uint256 minLiquidity, uint256 targetPercent, uint256 depositAmount) internal {
        uint256 currentLiquidity = _currentAtomicLiquidity();
        if (currentLiquidity >= minLiquidity) {
            return;
        }

        uint256 requiredDeposit = depositAmount;
        if (requiredDeposit == 0 && minLiquidity > currentLiquidity) {
            requiredDeposit = minLiquidity - currentLiquidity;
        }
        if (targetPercent > 0 && currentLiquidity < minLiquidity) {
            uint256 liquidityShortfall = minLiquidity - currentLiquidity;
            uint256 ratioBackedDeposit = (liquidityShortfall * SCALE + targetPercent - 1) / targetPercent;
            if (ratioBackedDeposit > requiredDeposit) {
                requiredDeposit = ratioBackedDeposit;
            }
        }

        vm.startPrank(deployer);
        if (targetPercent > 0) {
            shMonad.setPoolTargetLiquidityPercentage(targetPercent);
        }
        if (requiredDeposit > 0) {
            if (deployer.balance < requiredDeposit) {
                vm.deal(deployer, requiredDeposit);
            }
            shMonad.deposit{ value: requiredDeposit }(requiredDeposit, deployer);
        }
        vm.stopPrank();

        _runCrankCycle();
        require(_currentAtomicLiquidity() >= minLiquidity, "Atomic pool liquidity seeding failed");
    }
}

// The public test harness only needs the shMonad setup shared by the staking and fork suites.
abstract contract BaseTest is ShMonadBaseTest { }
