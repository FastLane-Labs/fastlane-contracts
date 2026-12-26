// SPDX-License-Identifier: BUSL-1.1
pragma solidity >=0.8.28 <0.9.0;

import { EIP712Upgradeable } from "@openzeppelin-upgradeable/contracts/utils/cryptography/EIP712Upgradeable.sol";
import { Initializable } from "@openzeppelin-upgradeable/contracts/proxy/utils/Initializable.sol";
import { NoncesUpgradeable } from "@openzeppelin-upgradeable/contracts/utils/NoncesUpgradeable.sol";
import { IERC20Permit } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Permit.sol";
import { SignatureChecker } from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import { ReentrancyGuardTransient } from "@solady/utils/ReentrancyGuardTransient.sol";

import { IHolisticMON } from "./interfaces/IHolisticMON.sol";
import { IHolisticMONController } from "./interfaces/IHolisticMONController.sol";
import { PERMIT_TYPEHASH } from "./Constants.sol";

contract HolisticMON is Initializable, EIP712Upgradeable, NoncesUpgradeable, IHolisticMON, ReentrancyGuardTransient {
    string internal constant TOKEN_NAME = "Holistic MON";
    string internal constant TOKEN_SYMBOL = "hMON";

    address internal immutable s_shMonad;
    bool internal s_activationEnabled;
    mapping(address owner => mapping(address spender => uint256 allowanceAmount)) internal s_allowances;
    mapping(address account => bool activated) internal s_activated;

    /// @custom:selector 0x2b135a67
    error InvalidShMonad(address shMonad);
    /// @custom:selector 0xf9c49701
    error NotShMonad(address caller);
    /// @custom:selector 0xf0ce9f86
    error ActivationNotEnabled();

    /// @custom:selector 0xa93c33a2
    event ActivationEnabled();

    modifier whenActivationEnabled() {
        require(s_activationEnabled, ActivationNotEnabled());
        _;
    }

    constructor(address shMonad_) {
        require(shMonad_ != address(0), InvalidShMonad(shMonad_));
        s_shMonad = shMonad_;
        _disableInitializers();
    }

    /// @notice Initializes the EIP-712 domain used for permit signatures.
    /// @custom:selector 0x8129fc1c
    function initialize() external override initializer {
        require(s_shMonad.code.length != 0, InvalidShMonad(s_shMonad));
        __EIP712_init(TOKEN_NAME, "1");
    }

    /// @notice Returns the token name.
    /// @return The human-readable token name.
    /// @custom:selector 0x06fdde03
    function name() external pure override returns (string memory) {
        return TOKEN_NAME;
    }

    /// @notice Returns the token symbol.
    /// @return The short token symbol.
    /// @custom:selector 0x95d89b41
    function symbol() external pure override returns (string memory) {
        return TOKEN_SYMBOL;
    }

    /// @notice Returns the token decimals used for display.
    /// @return The number of decimals used by the token.
    /// @custom:selector 0x313ce567
    function decimals() external pure override returns (uint8) {
        return 18;
    }

    /// @notice Returns the ShMonad controller address backing this token.
    /// @return The associated ShMonad contract address.
    /// @custom:selector 0xfa46ceaa
    function shMonad() external view override returns (address) {
        return s_shMonad;
    }

    /// @notice Permanently enables legacy balance activation.
    /// @dev Only the bound ShMonad can open activation after it has installed this exact token.
    /// @custom:selector 0x2cb630f8
    function enableActivation() external override {
        require(msg.sender == s_shMonad, NotShMonad(msg.sender));
        if (s_activationEnabled) return;

        s_activationEnabled = true;
        emit ActivationEnabled();
    }

    /// @notice Returns whether legacy balance activation is enabled.
    /// @return Whether ShMonad has completed the token-binding initialization.
    /// @custom:selector 0xc4b247cd
    function isActivationEnabled() external view override returns (bool) {
        return s_activationEnabled;
    }

    /// @notice Emits the one-time legacy balance mint event for an account, if needed.
    /// @param account The account to activate for wallet/indexer discovery.
    /// @custom:selector 0x1c5a9d9c
    function activate(address account) external override whenActivationEnabled {
        _activateIfNeeded(account);
    }

    /// @notice Emits one-time legacy balance mint events for multiple accounts, if needed.
    /// @param accounts The accounts to activate for wallet/indexer discovery.
    /// @custom:selector 0x5293840d
    function activate(address[] calldata accounts) external override whenActivationEnabled {
        uint256 length = accounts.length;
        for (uint256 i; i < length; ++i) {
            _activateIfNeeded(accounts[i]);
        }
    }

    /// @notice Returns whether an account has already been activated for event indexing.
    /// @param account The account being queried.
    /// @return Whether the account's legacy balance has already been surfaced.
    /// @custom:selector 0xc9faa7c5
    function isActivated(address account) external view override returns (bool) {
        return s_activated[account];
    }

    /// @notice Returns the total zero-yield liabilities represented by Holistic MON.
    /// @return supply The total token supply.
    /// @custom:selector 0x18160ddd
    function totalSupply() external view override returns (uint256 supply) {
        (,, uint128 totalZeroYieldPayable) = IHolisticMONController(s_shMonad).globalLiabilities();
        return uint256(totalZeroYieldPayable);
    }

    /// @notice Returns the Holistic MON balance for an account.
    /// @param account The account whose balance is being queried.
    /// @return The account's token balance.
    /// @custom:selector 0x70a08231
    function balanceOf(address account) public view override returns (uint256) {
        return IHolisticMONController(s_shMonad).balanceOfZeroYieldTranche(account);
    }

    /// @notice Returns the current allowance from an owner to a spender.
    /// @param owner The token owner.
    /// @param spender The account allowed to spend on the owner's behalf.
    /// @return The remaining allowance amount.
    /// @custom:selector 0xdd62ed3e
    function allowance(address owner, address spender) external view override returns (uint256) {
        return s_allowances[owner][spender];
    }

    /// @notice Sets the allowance for a spender.
    /// @param spender The account being approved to spend tokens.
    /// @param value The allowance amount to set.
    /// @return Whether the approval succeeded.
    /// @custom:selector 0x095ea7b3
    function approve(address spender, uint256 value) external override returns (bool) {
        _approve(msg.sender, spender, value);
        return true;
    }

    /// @notice Transfers tokens from the caller to a recipient.
    /// @param to The recipient address.
    /// @param value The amount of tokens to transfer.
    /// @return Whether the transfer succeeded.
    /// @custom:selector 0xa9059cbb
    function transfer(address to, uint256 value) external override whenActivationEnabled nonReentrant returns (bool) {
        _transfer(msg.sender, to, value);
        return true;
    }

    /// @notice Transfers tokens from one account to another using allowance.
    /// @param from The account the tokens are transferred from.
    /// @param to The recipient address.
    /// @param value The amount of tokens to transfer.
    /// @return Whether the transfer succeeded.
    /// @custom:selector 0x23b872dd
    function transferFrom(
        address from,
        address to,
        uint256 value
    )
        external
        override
        whenActivationEnabled
        nonReentrant
        returns (bool)
    {
        _spendAllowance(from, msg.sender, value);
        _transfer(from, to, value);
        return true;
    }

    /// @notice Returns the current permit nonce for an owner.
    /// @param owner The account whose nonce is being queried.
    /// @return The current nonce value.
    /// @custom:selector 0x7ecebe00
    function nonces(address owner) public view override(IERC20Permit, NoncesUpgradeable) returns (uint256) {
        return super.nonces(owner);
    }

    /// @notice Returns the EIP-712 domain separator used for permit signatures.
    /// @return The domain separator hash.
    /// @custom:selector 0x3644e515
    function DOMAIN_SEPARATOR() external view override returns (bytes32) {
        return _domainSeparatorV4();
    }

    /// @notice Approves allowance via an EIP-2612 permit signature.
    /// @param owner The token owner signing the permit.
    /// @param spender The account being approved to spend tokens.
    /// @param value The allowance amount to set.
    /// @param deadline The latest timestamp at which the signature is valid.
    /// @param v The recovery byte of the signature.
    /// @param r The first 32 bytes of the signature.
    /// @param s The second 32 bytes of the signature.
    /// @custom:selector 0xd505accf
    function permit(
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    )
        external
        override
    {
        require(block.timestamp <= deadline, ERC2612ExpiredSignature(deadline));

        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, _useNonce(owner), deadline));
        bytes32 hash = _hashTypedDataV4(structHash);

        // Code-bearing owners define their current signature policy through ERC-1271; EOAs use ECDSA.
        require(
            SignatureChecker.isValidSignatureNow(owner, hash, abi.encodePacked(r, s, v)),
            ERC2612InvalidSigner(address(0), owner)
        );

        _approve(owner, spender, value);
    }

    /// @notice Emits a transfer event on behalf of ShMonad after an accounting move.
    /// @param from The address the balance moved from.
    /// @param to The address the balance moved to.
    /// @param value The amount transferred.
    /// @custom:selector 0x23de6651
    function emitTransfer(address from, address to, uint256 value) external override {
        require(msg.sender == s_shMonad, NotShMonad(msg.sender));
        emit Transfer(from, to, value);
    }

    function _transfer(address from, address to, uint256 value) internal {
        require(to != address(0), ERC20InvalidReceiver(address(0)));

        _activateIfNeeded(from);
        _activateIfNeeded(to);
        IHolisticMONController(s_shMonad).transferZeroYieldBalanceFromToken(from, to, value);
        emit Transfer(from, to, value);
    }

    function _approve(address owner, address spender, uint256 value) internal {
        require(owner != address(0), ERC20InvalidApprover(address(0)));
        require(spender != address(0), ERC20InvalidSpender(address(0)));
        s_allowances[owner][spender] = value;
        emit Approval(owner, spender, value);
    }

    function _spendAllowance(address owner, address spender, uint256 value) internal {
        uint256 currentAllowance = s_allowances[owner][spender];
        if (currentAllowance != type(uint256).max) {
            require(currentAllowance >= value, ERC20InsufficientAllowance(spender, currentAllowance, value));
            uint256 newAllowance;
            unchecked {
                newAllowance = currentAllowance - value;
            }
            s_allowances[owner][spender] = newAllowance;
        }
    }

    function _activateIfNeeded(address account) internal {
        // Enforce the migration boundary here because transfer paths also invoke this helper.
        if (!s_activationEnabled || account == address(0) || s_activated[account]) return;

        s_activated[account] = true;

        uint256 accountBalance = balanceOf(account);
        if (accountBalance != 0) emit Transfer(address(0), account, accountBalance);
    }
}
