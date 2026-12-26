// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import "forge-std/Test.sol";
import { ShMonadBaseTest } from "../base/BaseTest.t.sol";
import { HolisticMON } from "../../src/shmonad/HolisticMON.sol";
import { OWNER_COMMISSION_ACCOUNT, PERMIT_TYPEHASH } from "../../src/shmonad/Constants.sol";
import { TestShMonad } from "../base/helpers/TestShMonad.sol";
import { IERC20Full } from "../../src/shmonad/interfaces/IERC20Full.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { IERC20Errors } from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import { TransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

contract MockHolisticMONERC1271Wallet {
    bytes4 internal constant MAGICVALUE = 0x1626ba7e;
    bytes4 internal constant FAILVALUE = 0xffffffff;

    address public immutable signer;

    constructor(address signer_) {
        signer = signer_;
    }

    function isValidSignature(bytes32 hash, bytes memory signature) external view returns (bytes4) {
        address recovered = ECDSA.recover(hash, signature);
        return recovered == signer ? MAGICVALUE : FAILVALUE;
    }
}

/// @dev Models a controller that accepts hMON transfers before activation is enabled.
contract MockHolisticMONPreUpgradeController {
    error AlreadyBound();
    error InsufficientBalance();
    error NotHolisticMON();

    HolisticMON internal s_hMon;
    uint128 internal s_totalZeroYieldPayable;
    mapping(address account => uint256 balance) internal s_zeroYieldBalances;

    function bindHolisticMON(HolisticMON hMon_) external {
        if (address(s_hMon) != address(0)) revert AlreadyBound();
        s_hMon = hMon_;
    }

    function seedZeroYieldBalance(address account, uint128 amount) external {
        s_zeroYieldBalances[account] += amount;
        s_totalZeroYieldPayable += amount;
    }

    function enableActivation() external {
        s_hMon.enableActivation();
    }

    function balanceOfZeroYieldTranche(address account) external view returns (uint256) {
        return s_zeroYieldBalances[account];
    }

    function globalLiabilities()
        external
        view
        returns (uint128 rewardsPayable, uint128 redemptionsPayable, uint128 totalZeroYieldPayable)
    {
        return (0, 0, s_totalZeroYieldPayable);
    }

    function transferZeroYieldBalanceFromToken(address from, address to, uint256 amount) external {
        if (msg.sender != address(s_hMon)) revert NotHolisticMON();

        uint256 available = s_zeroYieldBalances[from];
        if (available < amount) revert InsufficientBalance();

        unchecked {
            s_zeroYieldBalances[from] = available - amount;
        }
        s_zeroYieldBalances[to] += amount;
    }
}

contract HolisticMONActivationGateTest is Test {
    event Transfer(address indexed from, address indexed to, uint256 value);

    function test_HolisticMON_transfersBeforeActivation_revertWithoutSideEffects() public {
        address alice = makeAddr("preUpgradeAlice");
        address bob = makeAddr("preUpgradeBob");
        address spender = makeAddr("preUpgradeSpender");
        MockHolisticMONPreUpgradeController controller = new MockHolisticMONPreUpgradeController();
        HolisticMON implementation = new HolisticMON(address(controller));
        TransparentUpgradeableProxy proxy = new TransparentUpgradeableProxy(
            address(implementation), address(this), abi.encodeCall(HolisticMON.initialize, ())
        );
        HolisticMON pendingHMon = HolisticMON(payable(address(proxy)));

        controller.bindHolisticMON(pendingHMon);
        controller.seedZeroYieldBalance(alice, 9 ether);
        controller.seedZeroYieldBalance(bob, 2 ether);

        assertFalse(pendingHMon.isActivationEnabled(), "activation should start disabled");
        vm.prank(alice);
        assertTrue(pendingHMon.approve(spender, 4 ether));

        vm.recordLogs();
        vm.prank(alice);
        vm.expectRevert(HolisticMON.ActivationNotEnabled.selector);
        pendingHMon.transfer(bob, 3 ether);
        vm.prank(spender);
        vm.expectRevert(HolisticMON.ActivationNotEnabled.selector);
        pendingHMon.transferFrom(alice, bob, 3 ether);

        assertEq(vm.getRecordedLogs().length, 0, "disabled transfers must not emit events");
        assertFalse(pendingHMon.isActivated(alice), "sender must remain unactivated");
        assertFalse(pendingHMon.isActivated(bob), "recipient must remain unactivated");
        assertEq(pendingHMon.balanceOf(alice), 9 ether, "sender balance must remain unchanged");
        assertEq(pendingHMon.balanceOf(bob), 2 ether, "recipient balance must remain unchanged");
        assertEq(pendingHMon.allowance(alice, spender), 4 ether, "allowance must remain unchanged");

        controller.enableActivation();

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(pendingHMon));
        emit Transfer(address(0), alice, 9 ether);
        vm.expectEmit(true, true, false, true, address(pendingHMon));
        emit Transfer(address(0), bob, 2 ether);
        vm.expectEmit(true, true, false, true, address(pendingHMon));
        emit Transfer(alice, bob, 3 ether);
        assertTrue(pendingHMon.transfer(bob, 3 ether));

        assertTrue(pendingHMon.isActivated(alice), "sender should activate after enablement");
        assertTrue(pendingHMon.isActivated(bob), "recipient should activate after enablement");
        assertEq(pendingHMon.balanceOf(alice), 6 ether, "sender balance should decrease");
        assertEq(pendingHMon.balanceOf(bob), 5 ether, "recipient balance should increase");
    }
}

contract HolisticMONTest is ShMonadBaseTest {
    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    address internal alice;
    address internal bob;
    address internal carol;
    uint256 internal alicePk;

    function setUp() public override {
        (alice, alicePk) = makeAddrAndKey("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");

        vm.deal(alice, 100 ether);
        vm.deal(bob, 100 ether);
        vm.deal(carol, 100 ether);

        super.setUp();
    }

    function test_HolisticMON_metadataAndBinding() public view {
        assertEq(hMon.name(), "Holistic MON");
        assertEq(hMon.symbol(), "hMON");
        assertEq(hMon.decimals(), 18);
        assertEq(hMon.shMonad(), address(shMonad));
        assertTrue(hMon.isActivationEnabled());
        assertEq(shMonad.getZeroYieldToken(), address(hMon));
    }

    function test_HolisticMON_constructor_revertsForZeroShMonad() public {
        vm.expectRevert(abi.encodeWithSelector(HolisticMON.InvalidShMonad.selector, address(0)));
        new HolisticMON(address(0));
    }

    function test_HolisticMON_initialize_revertsWhenShMonadHasNoCode() public {
        address nonContractShMonad = makeAddr("nonContractShMonad");
        HolisticMON implementation = new HolisticMON(nonContractShMonad);

        vm.expectRevert(abi.encodeWithSelector(HolisticMON.InvalidShMonad.selector, nonContractShMonad));
        new TransparentUpgradeableProxy(
            address(implementation), deployer, abi.encodeCall(HolisticMON.initialize, ())
        );
    }

    function test_HolisticMON_transfer_updatesCanonicalBalancesWhileClosed() public {
        uint256 supplyBefore = hMon.totalSupply();
        uint256 aliceBalanceBefore = hMon.balanceOf(alice);
        uint256 bobBalanceBefore = hMon.balanceOf(bob);

        _depositZeroYield(alice, alice, 9 ether);

        vm.prank(deployer);
        shMonad.setClosedStatus(true);

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, bob, 4 ether);
        assertTrue(hMon.transfer(bob, 4 ether));

        assertEq(hMon.balanceOf(alice), aliceBalanceBefore + 5 ether, "Holistic MON sender balance should decrease");
        assertEq(hMon.balanceOf(bob), bobBalanceBefore + 4 ether, "Holistic MON receiver balance should increase");
        assertEq(
            shMonad.balanceOfZeroYieldTranche(alice),
            aliceBalanceBefore + 5 ether,
            "ShMonad sender balance should decrease"
        );
        assertEq(
            shMonad.balanceOfZeroYieldTranche(bob),
            bobBalanceBefore + 4 ether,
            "ShMonad receiver balance should increase"
        );
        assertEq(hMon.totalSupply(), supplyBefore + 9 ether, "Holistic MON supply should be unchanged by transfer");
    }

    function test_HolisticMON_approveAndTransferFromWhileClosed() public {
        _depositZeroYield(alice, alice, 8 ether);

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Approval(alice, bob, 6 ether);
        assertTrue(hMon.approve(bob, 6 ether));

        vm.prank(deployer);
        shMonad.setClosedStatus(true);

        vm.prank(bob);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, carol, 5 ether);
        assertTrue(hMon.transferFrom(alice, carol, 5 ether));

        assertEq(hMon.allowance(alice, bob), 1 ether, "allowance should decrement after transferFrom");
        assertEq(hMon.balanceOf(alice), 3 ether, "sender balance should decrease");
        assertEq(hMon.balanceOf(carol), 5 ether, "recipient balance should increase");
        assertEq(shMonad.balanceOfZeroYieldTranche(carol), 5 ether, "canonical balance should move in ShMonad");
    }

    function test_HolisticMON_transferFrom_infiniteAllowanceDoesNotDecrement() public {
        _depositZeroYield(alice, alice, 8 ether);

        vm.prank(alice);
        assertTrue(hMon.approve(bob, type(uint256).max));

        vm.prank(bob);
        assertTrue(hMon.transferFrom(alice, carol, 3 ether));

        assertEq(hMon.allowance(alice, bob), type(uint256).max, "infinite allowance should not decrement");
        assertEq(hMon.balanceOf(alice), 5 ether, "sender balance should decrease");
        assertEq(hMon.balanceOf(carol), 3 ether, "recipient balance should increase");
    }

    function test_HolisticMON_transferFrom_revertsWhenAllowanceInsufficient() public {
        _depositZeroYield(alice, alice, 8 ether);

        vm.prank(alice);
        assertTrue(hMon.approve(bob, 2 ether));

        vm.prank(bob);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 2 ether, 3 ether)
        );
        hMon.transferFrom(alice, carol, 3 ether);
    }

    function test_HolisticMON_transfer_toOwnerCommissionAccount() public {
        uint256 aliceBalanceBefore = hMon.balanceOf(alice);
        uint256 commissionBalanceBefore = hMon.balanceOf(OWNER_COMMISSION_ACCOUNT);

        _depositZeroYield(alice, alice, 9 ether);

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, OWNER_COMMISSION_ACCOUNT, 4 ether);
        assertTrue(hMon.transfer(OWNER_COMMISSION_ACCOUNT, 4 ether));

        assertEq(hMon.balanceOf(alice), aliceBalanceBefore + 5 ether, "sender balance should decrease");
        assertEq(
            hMon.balanceOf(OWNER_COMMISSION_ACCOUNT),
            commissionBalanceBefore + 4 ether,
            "owner commission account should receive hMON"
        );
        assertEq(
            shMonad.balanceOfZeroYieldTranche(OWNER_COMMISSION_ACCOUNT),
            commissionBalanceBefore + 4 ether,
            "canonical balance should move to owner commission account"
        );
    }

    function test_HolisticMON_transferFrom_toOwnerCommissionAccount() public {
        uint256 aliceBalanceBefore = hMon.balanceOf(alice);
        uint256 commissionBalanceBefore = hMon.balanceOf(OWNER_COMMISSION_ACCOUNT);

        _depositZeroYield(alice, alice, 8 ether);

        vm.prank(alice);
        assertTrue(hMon.approve(bob, 5 ether));

        vm.prank(bob);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, OWNER_COMMISSION_ACCOUNT, 5 ether);
        assertTrue(hMon.transferFrom(alice, OWNER_COMMISSION_ACCOUNT, 5 ether));

        assertEq(hMon.allowance(alice, bob), 0, "allowance should be fully spent");
        assertEq(hMon.balanceOf(alice), aliceBalanceBefore + 3 ether, "sender balance should decrease");
        assertEq(
            hMon.balanceOf(OWNER_COMMISSION_ACCOUNT),
            commissionBalanceBefore + 5 ether,
            "owner commission account should receive hMON"
        );
    }

    function test_HolisticMON_permitSetsAllowanceWhileClosed() public {
        _depositZeroYield(alice, alice, 7 ether);

        vm.prank(deployer);
        shMonad.setClosedStatus(true);

        uint256 deadline = block.timestamp + 1 days;
        uint256 nonceBefore = hMon.nonces(alice);
        bytes32 domainSeparator = hMon.DOMAIN_SEPARATOR();
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, alice, bob, 6 ether, nonceBefore, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(alicePk, digest);

        vm.expectEmit(true, true, false, true, address(hMon));
        emit Approval(alice, bob, 6 ether);
        hMon.permit(alice, bob, 6 ether, deadline, v, r, s);

        assertEq(hMon.allowance(alice, bob), 6 ether, "permit should set allowance");
        assertEq(hMon.nonces(alice), nonceBefore + 1, "permit should consume the next nonce");
    }

    function test_HolisticMON_permit_allowsExactDeadline() public {
        uint256 deadline = block.timestamp;
        (uint8 v, bytes32 r, bytes32 s, uint256 nonceBefore) = _signPermit(alicePk, alice, bob, 1 ether, deadline);

        hMon.permit(alice, bob, 1 ether, deadline, v, r, s);

        assertEq(hMon.allowance(alice, bob), 1 ether, "permit should set allowance at exact deadline");
        assertEq(hMon.nonces(alice), nonceBefore + 1, "permit should consume nonce");
    }

    function test_HolisticMON_permit_revertsAfterDeadline() public {
        uint256 deadline = 100;
        vm.warp(deadline);
        (uint8 v, bytes32 r, bytes32 s,) = _signPermit(alicePk, alice, bob, 1 ether, deadline);

        vm.warp(101);
        vm.expectRevert(abi.encodeWithSelector(IERC20Full.ERC2612ExpiredSignature.selector, deadline));
        hMon.permit(alice, bob, 1 ether, deadline, v, r, s);
    }

    function test_HolisticMON_permit_revertsForInvalidEOASigner() public {
        (, uint256 wrongSignerPk) = makeAddrAndKey("wrongHolisticPermitSigner");
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s,) = _signPermit(wrongSignerPk, alice, bob, 1 ether, deadline);

        vm.expectRevert(abi.encodeWithSelector(IERC20Full.ERC2612InvalidSigner.selector, address(0), alice));
        hMon.permit(alice, bob, 1 ether, deadline, v, r, s);
    }

    function test_HolisticMON_permit_CodeBearingOwnerRejectsSignatureOutsideWalletPolicy() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s, uint256 nonceBefore) =
            _signPermit(alicePk, alice, bob, 2 ether, deadline);

        // Model a delegated account whose current wallet policy trusts a different signer.
        MockHolisticMONERC1271Wallet walletPolicy = new MockHolisticMONERC1271Wallet(carol);
        vm.etch(alice, address(walletPolicy).code);

        vm.expectRevert(abi.encodeWithSelector(IERC20Full.ERC2612InvalidSigner.selector, address(0), alice));
        hMon.permit(alice, bob, 2 ether, deadline, v, r, s);

        assertEq(hMon.allowance(alice, bob), 0, "rejected wallet policy must not set allowance");
        assertEq(hMon.nonces(alice), nonceBefore, "rejected permit must not consume nonce");
    }

    function test_HolisticMON_permit_CodeBearingOwnerAcceptsSignatureApprovedByWalletPolicy() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s, uint256 nonceBefore) =
            _signPermit(alicePk, alice, bob, 2 ether, deadline);

        // Model a delegated account whose current wallet policy still trusts its underlying key.
        MockHolisticMONERC1271Wallet walletPolicy = new MockHolisticMONERC1271Wallet(alice);
        vm.etch(alice, address(walletPolicy).code);

        hMon.permit(alice, bob, 2 ether, deadline, v, r, s);

        assertEq(hMon.allowance(alice, bob), 2 ether, "approved wallet policy should set allowance");
        assertEq(hMon.nonces(alice), nonceBefore + 1, "approved permit should consume nonce");
    }

    function test_HolisticMON_permit_acceptsERC1271WalletSignature() public {
        (address walletSigner, uint256 walletSignerPk) = makeAddrAndKey("holisticWalletSigner");
        MockHolisticMONERC1271Wallet wallet = new MockHolisticMONERC1271Wallet(walletSigner);

        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s, uint256 nonceBefore) =
            _signPermit(walletSignerPk, address(wallet), bob, 2 ether, deadline);

        hMon.permit(address(wallet), bob, 2 ether, deadline, v, r, s);

        assertEq(hMon.allowance(address(wallet), bob), 2 ether, "1271 permit should set allowance");
        assertEq(hMon.nonces(address(wallet)), nonceBefore + 1, "1271 permit should consume nonce");
    }

    function test_HolisticMON_permit_revertsForInvalidERC1271Signature() public {
        (address walletSigner,) = makeAddrAndKey("holisticExpectedWalletSigner");
        (, uint256 wrongSignerPk) = makeAddrAndKey("holisticWrongWalletSigner");
        MockHolisticMONERC1271Wallet wallet = new MockHolisticMONERC1271Wallet(walletSigner);

        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s,) = _signPermit(wrongSignerPk, address(wallet), bob, 2 ether, deadline);

        vm.expectRevert(
            abi.encodeWithSelector(IERC20Full.ERC2612InvalidSigner.selector, address(0), address(wallet))
        );
        hMon.permit(address(wallet), bob, 2 ether, deadline, v, r, s);
    }

    function test_HolisticMON_supplyMirrorsZeroYieldLiabilitiesAcrossDepositAndConversion() public {
        uint256 supplyBefore = hMon.totalSupply();
        uint256 aliceBalanceBefore = hMon.balanceOf(alice);
        uint256 bobBalanceBefore = hMon.balanceOf(bob);

        _depositZeroYield(alice, alice, 10 ether);
        _depositZeroYield(bob, bob, 4 ether);

        assertEq(
            hMon.totalSupply(),
            supplyBefore + 14 ether,
            "Holistic MON supply should mirror zero-yield liabilities after deposits"
        );

        vm.prank(alice);
        shMonad.convertZeroYieldTrancheToShares(3 ether, alice);

        assertEq(hMon.totalSupply(), supplyBefore + 11 ether, "Holistic MON supply should decrease after conversion");
        assertEq(hMon.balanceOf(alice), aliceBalanceBefore + 7 ether, "converted holder balance should decrease");
        assertEq(hMon.balanceOf(bob), bobBalanceBefore + 4 ether, "other holder balance should be unchanged");
    }

    function test_HolisticMON_activate_emitsLegacyBalanceOnce() public {
        _seedLegacyZeroYield(alice, 7 ether);

        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 7 ether);
        hMon.activate(alice);

        assertTrue(hMon.isActivated(alice), "legacy holder should be marked activated");

        vm.recordLogs();
        hMon.activate(alice);
        Vm.Log[] memory entries = vm.getRecordedLogs();
        assertEq(entries.length, 0, "second activation should not emit");
    }

    function test_HolisticMON_activateBatch_emptyArrayDoesNothing() public {
        address[] memory accounts = new address[](0);

        vm.recordLogs();
        hMon.activate(accounts);
        Vm.Log[] memory entries = vm.getRecordedLogs();

        assertEq(entries.length, 0, "empty batch should not emit");
    }

    function test_HolisticMON_activateBatch_emitsLegacyBalancesOnce() public {
        _seedLegacyZeroYield(alice, 7 ether);
        _seedLegacyZeroYield(bob, 2 ether);

        address[] memory accounts = new address[](5);
        accounts[0] = alice;
        accounts[1] = bob;
        accounts[2] = alice;
        accounts[3] = carol;
        accounts[4] = address(0);

        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 7 ether);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), bob, 2 ether);
        hMon.activate(accounts);

        assertTrue(hMon.isActivated(alice), "legacy holder should be marked activated");
        assertTrue(hMon.isActivated(bob), "second legacy holder should be marked activated");
        assertTrue(hMon.isActivated(carol), "zero-balance account should be marked activated");
        assertFalse(hMon.isActivated(address(0)), "zero address should not be marked activated");

        vm.recordLogs();
        hMon.activate(accounts);
        Vm.Log[] memory entries = vm.getRecordedLogs();
        assertEq(entries.length, 0, "second batch activation should not emit");
    }

    function test_HolisticMON_activateBatch_skipsPreviouslyActivatedAccounts() public {
        _seedLegacyZeroYield(alice, 7 ether);
        _seedLegacyZeroYield(bob, 2 ether);

        hMon.activate(alice);

        address[] memory accounts = new address[](2);
        accounts[0] = alice;
        accounts[1] = bob;

        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), bob, 2 ether);
        hMon.activate(accounts);

        assertTrue(hMon.isActivated(alice), "pre-activated holder should remain activated");
        assertTrue(hMon.isActivated(bob), "batch should activate unactivated holder");
    }

    function test_HolisticMON_deposit_autoActivatesLegacyReceiverBeforeMint() public {
        _seedLegacyZeroYield(alice, 5 ether);

        vm.prank(bob);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 5 ether);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 2 ether);
        shMonad.depositToZeroYieldTranche{ value: 2 ether }(2 ether, alice);

        assertTrue(hMon.isActivated(alice), "legacy receiver should auto-activate");
        assertEq(hMon.balanceOf(alice), 7 ether, "receiver balance should include legacy and new deposit");
    }

    function test_HolisticMON_convert_autoActivatesLegacyHolderBeforeBurn() public {
        _seedLegacyZeroYield(alice, 8 ether);
        uint256 expectedShares = shMonad.previewDeposit(3 ether);

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 8 ether);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, address(0), 3 ether);
        shMonad.convertZeroYieldTrancheToShares(3 ether, bob);

        assertTrue(hMon.isActivated(alice), "legacy holder should auto-activate before conversion");
        assertEq(hMon.balanceOf(alice), 5 ether, "remaining legacy balance should stay indexed");
        assertEq(shMonad.balanceOf(bob), expectedShares, "receiver should receive the converted shares");
    }

    function test_HolisticMON_transfer_autoActivatesLegacySenderAndReceiver() public {
        _seedLegacyZeroYield(alice, 9 ether);
        _seedLegacyZeroYield(bob, 2 ether);

        vm.prank(alice);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), alice, 9 ether);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(address(0), bob, 2 ether);
        vm.expectEmit(true, true, false, true, address(hMon));
        emit Transfer(alice, bob, 3 ether);
        assertTrue(hMon.transfer(bob, 3 ether));

        assertTrue(hMon.isActivated(alice), "legacy sender should be activated");
        assertTrue(hMon.isActivated(bob), "legacy receiver should be activated");
        assertEq(hMon.balanceOf(alice), 6 ether, "sender balance should decrease");
        assertEq(hMon.balanceOf(bob), 5 ether, "receiver balance should increase");
    }

    function test_HolisticMON_emitTransfer_onlyShMonad() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(HolisticMON.NotShMonad.selector, alice));
        hMon.emitTransfer(alice, bob, 1 ether);
    }

    function _depositZeroYield(address sender, address receiver, uint256 amount) internal {
        vm.prank(sender);
        shMonad.depositToZeroYieldTranche{ value: amount }(amount, receiver);
    }

    function _seedLegacyZeroYield(address account, uint256 amount) internal {
        TestShMonad testShMonad = TestShMonad(payable(address(shMonad)));
        uint256 updatedBalance = hMon.balanceOf(account) + amount;
        uint256 updatedTotal = hMon.totalSupply() + amount;

        vm.deal(address(shMonad), address(shMonad).balance + amount);
        testShMonad.harnessSetZeroYieldBalance(account, updatedBalance);
        testShMonad.harnessSetTotalZeroYieldPayable(uint128(updatedTotal));
    }

    function _signPermit(
        uint256 ownerPk,
        address owner,
        address spender,
        uint256 value,
        uint256 deadline
    )
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s, uint256 nonce)
    {
        nonce = hMon.nonces(owner);
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", hMon.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(ownerPk, digest);
    }
}
