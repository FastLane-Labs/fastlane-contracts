//SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";

import {
    TransparentUpgradeableProxy,
    ITransparentUpgradeableProxy
} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import { ProxyAdmin } from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import { TimelockController } from "@openzeppelin/contracts/governance/TimelockController.sol";

import { UpgradeUtils } from "../../script/upgradeability/UpgradeUtils.sol";
import { HolisticMON } from "../../src/shmonad/HolisticMON.sol";
import { ShMonad } from "../../src/shmonad/ShMonad.sol";
import { TestConstants } from "../base/TestConstants.sol";

interface IOwnable {
    function owner() external view returns (address);
}

contract MainnetForkTimelockTest is Test, TestConstants {
    uint256 internal constant MIN_DELAY = 3 days;

    function test_MainnetFork_timelockUpgradeRehearsal() public {
        string memory rpcUrl = vm.envOr("MONAD_MAINNET_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) {
            vm.skip(true);
            return;
        }

        uint256 forkBlock = vm.envOr("MONAD_MAINNET_FORK_BLOCK", uint256(0));
        if (forkBlock == 0) {
            vm.createSelectFork(rpcUrl);
        } else {
            vm.createSelectFork(rpcUrl, forkBlock);
        }

        ShMonad shMonad = ShMonad(payable(MAINNET_SHMONAD_PROXY));
        address currentOwner = IOwnable(MAINNET_SHMONAD_PROXY).owner();
        require(currentOwner != address(0), "mainnet ShMonad owner should be set");

        // This rehearsal is specifically for the pre-v1.2 upgrade path. If the selected fork block is already
        // post-upgrade, skip instead of failing the whole suite.
        (bool beaconReadSucceeded, bytes memory beaconData) =
            MAINNET_SHMONAD_PROXY.staticcall(abi.encodeWithSignature("getCoinbaseBeacon()"));
        if (beaconReadSucceeded && abi.decode(beaconData, (address)) != address(0)) {
            vm.skip(true);
            return;
        }

        address deployer = makeAddr("forkTimelockDeployer");
        vm.deal(deployer, 1000 ether);

        vm.startPrank(deployer);
        address[] memory proposers = new address[](1);
        proposers[0] = currentOwner;
        address[] memory executors = new address[](1);
        executors[0] = address(0);

        TimelockController timelock = new TimelockController(MIN_DELAY, proposers, executors, deployer);
        timelock.renounceRole(timelock.DEFAULT_ADMIN_ROLE(), deployer);

        HolisticMON hMonImplementation = new HolisticMON(MAINNET_SHMONAD_PROXY);
        bytes memory hMonInitData = abi.encodeWithSignature("initialize()");
        (TransparentUpgradeableProxy hMonProxy, ProxyAdmin hMonProxyAdmin) =
            UpgradeUtils.deployProxy(vm, address(hMonImplementation), deployer, hMonInitData);
        hMonProxyAdmin.transferOwnership(address(timelock));

        ShMonad newImplementation = new ShMonad(address(hMonProxy));
        vm.stopPrank();

        ProxyAdmin shMonadProxyAdmin = ProxyAdmin(MAINNET_SHMONAD_PROXY_ADMIN);
        require(
            shMonadProxyAdmin.owner() == MAINNET_SHMONAD_PROXY_ADMIN_OWNER,
            "unexpected mainnet ProxyAdmin owner on selected fork"
        );

        vm.prank(MAINNET_SHMONAD_PROXY_ADMIN_OWNER);
        shMonadProxyAdmin.transferOwnership(address(timelock));

        bytes memory initData =
            abi.encodeWithSignature("initialize(address,address)", currentOwner, address(timelock));
        bytes memory upgradeCallData = abi.encodeCall(
            ProxyAdmin.upgradeAndCall,
            (ITransparentUpgradeableProxy(payable(MAINNET_SHMONAD_PROXY)), address(newImplementation), initData)
        );
        bytes32 salt = keccak256("MAINNET_FORK_SHMONAD_V12_TIMELOCK");

        vm.prank(currentOwner);
        timelock.schedule(MAINNET_SHMONAD_PROXY_ADMIN, 0, upgradeCallData, bytes32(0), salt, MIN_DELAY);

        vm.warp(block.timestamp + MIN_DELAY + 1);
        timelock.execute(MAINNET_SHMONAD_PROXY_ADMIN, 0, upgradeCallData, bytes32(0), salt);

        assertEq(shMonad.owner(), currentOwner, "mainnet owner should remain unchanged");
        assertEq(shMonad.getCodeUpgradeAuthority(), address(timelock), "timelock should become code-upgrade authority");
        assertEq(shMonad.getZeroYieldToken(), address(hMonProxy), "Holistic MON binding mismatch after upgrade");
        assertTrue(shMonad.getCoinbaseBeacon() != address(0), "coinbase beacon should be initialized");
        assertTrue(shMonad.getCoinbaseBeaconImplementation() != address(0), "coinbase implementation should exist");
        assertEq(hMonProxyAdmin.owner(), address(timelock), "hMON ProxyAdmin should be timelock-owned");
        assertEq(shMonadProxyAdmin.owner(), address(timelock), "ShMonad ProxyAdmin should be timelock-owned");
    }
}
