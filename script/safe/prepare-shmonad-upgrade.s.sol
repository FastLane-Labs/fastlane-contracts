//SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Script.sol";
import { console } from "forge-std/console.sol";
import "forge-std/StdJson.sol";

import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";
import { TimelockDelayPolicy } from "../timelock/TimelockDelayPolicy.sol";

import "../../src/shmonad/ShMonad.sol";

interface IOwnable {
    function owner() external view returns (address);
}

/**
 * @title Prepare ShMonad Upgrade
 * @notice Canonical production script for preparing a Safe-governed ShMonad upgrade.
 * @dev Deploys the new ShMonad implementation and emits the `timelock.schedule(...)` payload that operators
 *      can submit through Safe UI, Safe Transaction Builder, or any equivalent governance flow.
 *
 * Environment variables:
 *  - SHMONAD_MULTISIG_ADDRESS ......... Address of the Safe multisig proposer/canceller
 *  - SHMONAD_MULTISIG_PROXY_ADMIN ..... Address of the ProxyAdmin contract
 *  - SHMONAD_MULTISIG_PROXY ........... Address of the ShMonad proxy contract
 *  - SHMONAD_MULTISIG_HMON_PROXY ...... Holistic MON proxy address to bake into the new ShMonad implementation
 *  - TIMELOCK_ADDRESS ................. Timelock address that owns the ProxyAdmin and acts as code-upgrade authority
 *  - MONAD_MAINNET_RPC_URL ............ (optional) Preferred RPC URL for display in instructions
 *  - MONAD_TESTNET_RPC_URL ............ (optional) Fallback RPC URL for display in instructions
 *  - SHMONAD_MULTISIG_RPC_URL ......... (optional) Legacy RPC URL for display in instructions
 *  - TIMELOCK_SALT .................... (optional) Explicit bytes32 salt. Default is deterministic from inputs.
 *  - SHMONAD_MULTISIG_OUTPUT_PATH ..... (optional) Path to write transaction JSON
 *
 * Usage:
 *  forge script script/safe/prepare-shmonad-upgrade.s.sol \
 *    --rpc-url $RPC_URL \
 *    --private-key $SHMONAD_MULTISIG_DEPLOYER_PK \
 *    --broadcast \
 *    -vvvv
 */
contract PrepareShMonadUpgradeScript is Script {
    using stdJson for string;

    function run() external {
        // Load environment variables
        address safeAddress = vm.envAddress("SHMONAD_MULTISIG_ADDRESS");
        address proxyAdminAddress = vm.envAddress("SHMONAD_MULTISIG_PROXY_ADMIN");
        address proxyAddress = vm.envAddress("SHMONAD_MULTISIG_PROXY");
        address hMonProxy = vm.envAddress("SHMONAD_MULTISIG_HMON_PROXY");
        address timelockAddress = vm.envAddress("TIMELOCK_ADDRESS");
        string memory rpcUrl = _resolveRpcUrl();
        string memory outputPath = _resolveOutputPath();

        // Validate inputs
        require(safeAddress != address(0), "SHMONAD_MULTISIG_ADDRESS cannot be zero");
        require(proxyAdminAddress != address(0), "SHMONAD_MULTISIG_PROXY_ADMIN cannot be zero");
        require(proxyAddress != address(0), "SHMONAD_MULTISIG_PROXY cannot be zero");
        require(hMonProxy != address(0), "SHMONAD_MULTISIG_HMON_PROXY cannot be zero");
        require(timelockAddress != address(0), "TIMELOCK_ADDRESS cannot be zero");

        // Verify governance wiring
        ProxyAdmin proxyAdmin = ProxyAdmin(proxyAdminAddress);
        TimelockController timelock = TimelockController(payable(timelockAddress));
        TimelockDelayPolicy.validate(block.chainid, timelock.getMinDelay());
        address proxyAdminOwner = proxyAdmin.owner();
        require(proxyAdminOwner == timelockAddress, "ProxyAdmin must be owned by timelock");
        require(timelock.hasRole(timelock.PROPOSER_ROLE(), safeAddress), "Safe lacks proposer role");
        address currentShMonadOwner = IOwnable(proxyAddress).owner();

        console.log("=== Prepare ShMonad Upgrade ===");
        console.log("Chain ID:", block.chainid);
        console.log("Safe multisig:", safeAddress);
        console.log("Current ShMonad owner:", currentShMonadOwner);
        console.log("Timelock:", timelockAddress);
        console.log("ProxyAdmin:", proxyAdminAddress);
        console.log("Proxy:", proxyAddress);
        console.log("Holistic MON proxy:", hMonProxy);
        console.log("");

        console.log("--- Step 1: Deploy New ShMonad Implementation ---");

        vm.startBroadcast();

        // Deploy new ShMonad implementation
        ShMonad newImplementation = new ShMonad(hMonProxy);

        vm.stopBroadcast();

        console.log("New implementation:", address(newImplementation));
        console.log("");

        console.log("--- Step 2: Generate Transaction Details ---");

        bytes memory initData =
            abi.encodeWithSignature("initialize(address,address)", currentShMonadOwner, timelockAddress);
        bytes memory upgradeCalldata = abi.encodeWithSignature(
            "upgradeAndCall(address,address,bytes)", proxyAddress, address(newImplementation), initData
        );
        uint256 delay = timelock.getMinDelay();
        bytes32 predecessor = bytes32(0);
        bytes32 salt =
            _resolveSalt(timelockAddress, proxyAdminAddress, proxyAddress, address(newImplementation), initData);
        bytes32 operationId = timelock.hashOperation(proxyAdminAddress, 0, upgradeCalldata, predecessor, salt);
        bytes memory scheduleCalldata = abi.encodeCall(
            TimelockController.schedule, (proxyAdminAddress, 0, upgradeCalldata, predecessor, salt, delay)
        );

        console.log("");
        console.log("=== TRANSACTION DETAILS FOR SAFE ===");
        console.log("");
        console.log("Copy the following information to propose the scheduling transaction:");
        console.log("");
        console.log("Target (To):");
        console.log("  ", timelockAddress);
        console.log("");
        console.log("Value:");
        console.log("   0");
        console.log("");
        console.log("Data (Calldata):");
        console.log("  ", vm.toString(scheduleCalldata));
        console.log("");
        console.log("Description:");
        console.log("   Schedule ShMonad proxy upgrade to implementation", address(newImplementation));
        console.log("Operation ID:", vm.toString(operationId));
        console.log("Salt:", vm.toString(salt));
        console.log("Delay (seconds):", delay);
        console.log("");

        console.log("=== SAFE WEB UI INSTRUCTIONS ===");
        console.log("");
        console.log("1. Navigate to: https://app.safe.global");
        console.log("2. Connect wallet and select your Safe:", safeAddress);
        console.log("3. Click 'New Transaction' -> 'Contract Interaction'");
        console.log("4. Enter the following:");
        console.log("   - Contract Address:", timelockAddress);
        console.log("   - ABI: Select 'TimelockController' or enter ABI manually");
        console.log("   - Method: schedule");
        console.log("   - target (address):", proxyAdminAddress);
        console.log("   - value (uint256): 0");
        console.log("   - data (bytes):", vm.toString(upgradeCalldata));
        console.log("   - predecessor (bytes32):", vm.toString(predecessor));
        console.log("   - salt (bytes32):", vm.toString(salt));
        console.log("   - delay (uint256):", delay);
        console.log("5. Review transaction and click 'Submit'");
        console.log("6. Collect required signatures from other Safe owners");
        console.log("7. Execute the Safe transaction once threshold is met");
        console.log(
            "8. After the timelock delay passes, execute the operation with script/timelock/execute-timelock-upgrade.s.sol"
        );
        console.log("");

        console.log("=== VERIFICATION ===");
        console.log("");
        console.log("After the upgrade transaction executes, verify with:");
        console.log("");
        if (bytes(rpcUrl).length > 0) {
            console.log("cast implementation", vm.toString(proxyAddress), "--rpc-url", rpcUrl);
        } else {
            console.log("cast implementation", vm.toString(proxyAddress), "--rpc-url <RPC_URL>");
        }
        console.log("");
        console.log("Expected result:", address(newImplementation));
        console.log("Expected Holistic MON proxy:", hMonProxy);
        console.log("Expected code upgrade authority:", timelockAddress);

        // Write transaction details to JSON
        string memory txJson = _buildTransactionJson(
            safeAddress,
            timelockAddress,
            proxyAdminAddress,
            proxyAddress,
            address(newImplementation),
            hMonProxy,
            scheduleCalldata,
            upgradeCalldata,
            initData,
            operationId,
            salt,
            delay
        );
        vm.writeFile(outputPath, txJson);

        console.log("");
        console.log("Transaction details written to:", outputPath);
    }

    function _resolveSalt(
        address timelockAddress,
        address proxyAdminAddress,
        address proxyAddress,
        address newImplementation,
        bytes memory initData
    )
        internal
        returns (bytes32 salt)
    {
        bytes32 fallbackSalt = keccak256(
            abi.encode(
                block.chainid, timelockAddress, proxyAdminAddress, proxyAddress, newImplementation, keccak256(initData)
            )
        );
        try vm.envBytes32("TIMELOCK_SALT") returns (bytes32 configuredSalt) {
            salt = configuredSalt;
        } catch {
            salt = fallbackSalt;
        }
    }

    function _resolveOutputPath() internal returns (string memory path) {
        try vm.envString("SHMONAD_MULTISIG_OUTPUT_PATH") returns (string memory customPath) {
            path = customPath;
            _ensureParentDir(path);
        } catch {
            string memory root = vm.projectRoot();
            string memory dir = string.concat(root, "/broadcast");
            vm.createDir(dir, true);
            path = string.concat(dir, "/shmonad-safe-upgrade-tx.json");
        }
    }

    function _resolveRpcUrl() internal returns (string memory rpcUrl) {
        if (block.chainid == 10_143) {
            try vm.envString("MONAD_TESTNET_RPC_URL") returns (string memory testnetRpcUrl) {
                return testnetRpcUrl;
            } catch {
                return vm.envOr("SHMONAD_MULTISIG_RPC_URL", string(""));
            }
        }

        if (block.chainid == 143) {
            try vm.envString("MONAD_MAINNET_RPC_URL") returns (string memory mainnetRpcUrl) {
                return mainnetRpcUrl;
            } catch {
                return vm.envOr("SHMONAD_MULTISIG_RPC_URL", string(""));
            }
        }

        return vm.envOr("SHMONAD_MULTISIG_RPC_URL", string(""));
    }

    function _buildTransactionJson(
        address safe,
        address timelock,
        address proxyAdmin,
        address proxy,
        address implementation,
        address hMonProxy,
        bytes memory scheduleCalldata,
        bytes memory upgradeCalldata,
        bytes memory initData,
        bytes32 operationId,
        bytes32 salt,
        uint256 delay
    )
        internal
        view
        returns (string memory json)
    {
        json = "{";
        json = string.concat(json, "\"chainId\":", vm.toString(block.chainid));
        json = string.concat(json, ",\"timestamp\":", vm.toString(block.timestamp));
        json = string.concat(json, ",\"safe\":\"", vm.toString(safe), "\"");
        json = string.concat(json, ",\"timelock\":\"", vm.toString(timelock), "\"");
        json = string.concat(json, ",\"transaction\":{");
        json = string.concat(json, "\"to\":\"", vm.toString(timelock), "\"");
        json = string.concat(json, ",\"value\":\"0\"");
        json = string.concat(json, ",\"data\":\"", vm.toString(scheduleCalldata), "\"}");
        json = string.concat(json, ",\"details\":{");
        json = string.concat(json, "\"proxy\":\"", vm.toString(proxy), "\"");
        json = string.concat(json, ",\"proxyAdmin\":\"", vm.toString(proxyAdmin), "\"");
        json = string.concat(json, ",\"newImplementation\":\"", vm.toString(implementation), "\"");
        json = string.concat(json, ",\"hMonProxy\":\"", vm.toString(hMonProxy), "\"");
        json = string.concat(json, ",\"scheduleCallData\":\"", vm.toString(scheduleCalldata), "\"");
        json = string.concat(json, ",\"upgradeCallData\":\"", vm.toString(upgradeCalldata), "\"");
        json = string.concat(json, ",\"initData\":\"", vm.toString(initData), "\"}");
        json = string.concat(json, ",\"operationId\":\"", vm.toString(operationId), "\"");
        json = string.concat(json, ",\"salt\":\"", vm.toString(salt), "\"");
        json = string.concat(json, ",\"delay\":", vm.toString(delay));
        json = string.concat(json, "}");
    }

    function _ensureParentDir(string memory filePath) internal {
        bytes memory pathBytes = bytes(filePath);
        uint256 length = pathBytes.length;
        if (length == 0) return;

        uint256 lastSlash = length;
        while (lastSlash > 0 && pathBytes[lastSlash - 1] != "/") {
            unchecked {
                lastSlash--;
            }
        }

        if (lastSlash <= 1) {
            return;
        }

        bytes memory dirBytes = new bytes(lastSlash - 1);
        for (uint256 i = 0; i < lastSlash - 1; i++) {
            dirBytes[i] = pathBytes[i];
        }

        vm.createDir(string(dirBytes), true);
    }
}
