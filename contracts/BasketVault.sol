// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";
import {MarketClock} from "./MarketClock.sol";

/// @title BasketVault (Netko Share)
/// @notice In-kind basket of stock tokens wrapped in one ERC-20 share.
///
/// @dev Mint by depositing every basket component in fixed proportion;
///      redeem by burning shares and withdrawing the components back.
///      The mint/redeem fee follows the NYSE market clock (see MarketClock)
///      and is skimmed in shares to `feeRecipient`.
///
///      No price oracle, no liquidation, no rebalancing, no owner, no pause,
///      no upgrade, no sweep. Basket, units, and fee recipient are fixed at
///      construction. The only way basket tokens leave the vault is redeeming
///      shares.
///
///      Accounting is in RAW component amounts. ERC-8056 `uiMultiplier()` is
///      never read: splits/dividends change what a raw unit represents, and
///      basket holders benefit exactly as direct holders would.
///
///      Backing invariant: for every component i,
///        balanceOf(vault, token[i]) >= totalSupply * unit[i] / 1e18
///      Deposits round up, payouts round down, so only dust surplus accrues.
///
///      UNAUDITED. Testnet first.
contract BasketVault {
    // ------------------------------------------------------------------
    // ERC-20 share token
    // ------------------------------------------------------------------
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ------------------------------------------------------------------
    // Basket configuration (fixed at construction, no setters exist)
    // ------------------------------------------------------------------
    /// @notice Component token addresses, in basket order.
    address[] public tokens;
    /// @notice Raw component amount backing one whole share (1e18 share-wei).
    uint256[] public units;
    /// @notice Receives fee shares. Has no other power.
    address public immutable feeRecipient;

    uint256 public constant MIN_SHARES = 1e15; // 0.001 share
    uint256 public constant MAX_COMPONENTS = 16;
    uint256 internal constant BPS_DENOMINATOR = 10_000;
    uint256 internal constant SHARE_SCALE = 1e18;

    uint256 private _reentrancyLock = 1;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event Mint(
        address indexed user, address indexed to, uint256 sharesGross, uint256 feeShares, uint256 feeBps
    );
    event Redeem(
        address indexed user, address indexed to, uint256 sharesGross, uint256 feeShares, uint256 feeBps
    );

    error ZeroAddress();
    error LengthMismatch();
    error EmptyBasket();
    error TooManyComponents();
    error ZeroUnit();
    error DuplicateToken(address token);
    error BelowMinShares(uint256 shares);
    error FeeAboveMax(uint256 feeBps, uint256 maxFeeBps);
    error InsufficientShares(uint256 have, uint256 want);
    error InsufficientAllowance();
    error DepositShortfall(address token, uint256 expected, uint256 received);
    error TransferFailed(address token);
    error Reentrancy();

    modifier nonReentrant() {
        if (_reentrancyLock != 1) revert Reentrancy();
        _reentrancyLock = 2;
        _;
        _reentrancyLock = 1;
    }

    /// @param tokens_ Component token addresses (canonical stock tokens).
    /// @param units_ Raw amount of each component backing one whole share.
    ///        Chosen by the deployer from reference prices and live
    ///        ERC-8056 multipliers at deploy time; immutable thereafter.
    /// @param feeRecipient_ Receives fee shares; no other power.
    constructor(
        address[] memory tokens_,
        uint256[] memory units_,
        address feeRecipient_,
        string memory name_,
        string memory symbol_
    ) {
        if (tokens_.length != units_.length) revert LengthMismatch();
        if (tokens_.length == 0) revert EmptyBasket();
        if (tokens_.length > MAX_COMPONENTS) revert TooManyComponents();
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        for (uint256 i = 0; i < tokens_.length; i++) {
            if (tokens_[i] == address(0)) revert ZeroAddress();
            if (units_[i] == 0) revert ZeroUnit();
            for (uint256 j = i + 1; j < tokens_.length; j++) {
                if (tokens_[i] == tokens_[j]) revert DuplicateToken(tokens_[i]);
            }
        }
        tokens = tokens_;
        units = units_;
        feeRecipient = feeRecipient_;
        name = name_;
        symbol = symbol_;
    }

    // ------------------------------------------------------------------
    // Mint / redeem
    // ------------------------------------------------------------------

    /// @notice Deposit the basket in fixed proportion, receive shares.
    /// @param sharesOut Gross shares to create; caller receives
    ///        `sharesOut - fee`, `feeRecipient` receives `fee`.
    /// @param to Recipient of the net shares.
    /// @param maxFeeBps Revert if the current clock fee exceeds this.
    /// @return netShares Shares credited to `to`.
    /// @return feeShares Shares credited to `feeRecipient`.
    function mint(uint256 sharesOut, address to, uint256 maxFeeBps)
        external
        nonReentrant
        returns (uint256 netShares, uint256 feeShares)
    {
        if (sharesOut < MIN_SHARES) revert BelowMinShares(sharesOut);
        if (to == address(0)) revert ZeroAddress();
        uint256 feeBps = MarketClock.feeBpsAt(block.timestamp);
        if (feeBps > maxFeeBps) revert FeeAboveMax(feeBps, maxFeeBps);
        feeShares = (sharesOut * feeBps) / BPS_DENOMINATOR;
        netShares = sharesOut - feeShares;

        uint256 n = tokens.length;
        for (uint256 i = 0; i < n; i++) {
            uint256 amount = _ceilDiv(sharesOut * units[i], SHARE_SCALE);
            _pullExact(tokens[i], msg.sender, amount);
        }

        totalSupply += sharesOut;
        balanceOf[to] += netShares;
        emit Transfer(address(0), to, netShares);
        if (feeShares > 0) {
            balanceOf[feeRecipient] += feeShares;
            emit Transfer(address(0), feeRecipient, feeShares);
        }
        emit Mint(msg.sender, to, sharesOut, feeShares, feeBps);
    }

    /// @notice Burn shares, withdraw the basket components.
    /// @param sharesIn Gross shares taken from the caller; `fee` of them go
    ///        to `feeRecipient`, the rest are burned, and components for the
    ///        burned portion are sent to `to`.
    /// @param to Recipient of the component tokens.
    /// @param maxFeeBps Revert if the current clock fee exceeds this.
    /// @return amountsOut Component amounts sent to `to`, in basket order.
    /// @return feeShares Shares credited to `feeRecipient`.
    function redeem(uint256 sharesIn, address to, uint256 maxFeeBps)
        external
        nonReentrant
        returns (uint256[] memory amountsOut, uint256 feeShares)
    {
        if (sharesIn < MIN_SHARES) revert BelowMinShares(sharesIn);
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = balanceOf[msg.sender];
        if (bal < sharesIn) revert InsufficientShares(bal, sharesIn);
        uint256 feeBps = MarketClock.feeBpsAt(block.timestamp);
        if (feeBps > maxFeeBps) revert FeeAboveMax(feeBps, maxFeeBps);
        feeShares = (sharesIn * feeBps) / BPS_DENOMINATOR;
        uint256 netShares = sharesIn - feeShares;

        // Effects before interactions.
        balanceOf[msg.sender] = bal - sharesIn;
        totalSupply -= netShares;
        emit Transfer(msg.sender, address(0), netShares);
        if (feeShares > 0) {
            balanceOf[feeRecipient] += feeShares;
            emit Transfer(msg.sender, feeRecipient, feeShares);
        }

        uint256 n = tokens.length;
        amountsOut = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            uint256 amount = (netShares * units[i]) / SHARE_SCALE;
            amountsOut[i] = amount;
            if (amount > 0) _push(tokens[i], to, amount);
        }
        emit Redeem(msg.sender, to, sharesIn, feeShares, feeBps);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function basketLength() external view returns (uint256) {
        return tokens.length;
    }

    function getBasket() external view returns (address[] memory, uint256[] memory) {
        return (tokens, units);
    }

    /// @notice Current mint/redeem fee in basis points (market clock).
    function currentFeeBps() external view returns (uint256) {
        return MarketClock.feeBpsAt(block.timestamp);
    }

    /// @notice True iff the NYSE regular session is currently open.
    function isMarketOpen() external view returns (bool) {
        return MarketClock.isOpenAt(block.timestamp);
    }

    /// @notice Exact deposit amounts and fee for minting `sharesOut` now.
    function previewMint(uint256 sharesOut)
        external
        view
        returns (uint256[] memory amountsIn, uint256 feeShares, uint256 netShares, uint256 feeBps)
    {
        feeBps = MarketClock.feeBpsAt(block.timestamp);
        feeShares = (sharesOut * feeBps) / BPS_DENOMINATOR;
        netShares = sharesOut - feeShares;
        uint256 n = tokens.length;
        amountsIn = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            amountsIn[i] = _ceilDiv(sharesOut * units[i], SHARE_SCALE);
        }
    }

    /// @notice Exact payout amounts and fee for redeeming `sharesIn` now.
    function previewRedeem(uint256 sharesIn)
        external
        view
        returns (uint256[] memory amountsOut, uint256 feeShares, uint256 feeBps)
    {
        feeBps = MarketClock.feeBpsAt(block.timestamp);
        feeShares = (sharesIn * feeBps) / BPS_DENOMINATOR;
        uint256 netShares = sharesIn - feeShares;
        uint256 n = tokens.length;
        amountsOut = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            amountsOut[i] = (netShares * units[i]) / SHARE_SCALE;
        }
    }

    // ------------------------------------------------------------------
    // ERC-20 share token
    // ------------------------------------------------------------------

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (spender == address(0)) revert ZeroAddress();
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            if (allowed < amount) revert InsufficientAllowance();
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        if (to == address(0)) revert ZeroAddress();
        uint256 bal = balanceOf[from];
        if (bal < amount) revert InsufficientShares(bal, amount);
        balanceOf[from] = bal - amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }

    // ------------------------------------------------------------------
    // Component token movement
    // ------------------------------------------------------------------

    /// @dev Pulls exactly `amount` of `token` from `from`, verifying the
    ///      vault's balance delta so fee-on-transfer or otherwise
    ///      non-standard tokens revert instead of under-collateralizing.
    function _pullExact(address token, address from, uint256 amount) internal {
        uint256 before = IERC20(token).balanceOf(address(this));
        _callToken(token, abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), amount));
        uint256 received = IERC20(token).balanceOf(address(this)) - before;
        if (received != amount) revert DepositShortfall(token, amount, received);
    }

    function _push(address token, address to, uint256 amount) internal {
        _callToken(token, abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
    }

    /// @dev Calls a component token, accepting no-return-value tokens and
    ///      rejecting explicit `false` returns or failed calls.
    function _callToken(address token, bytes memory data) internal {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) {
            revert TransferFailed(token);
        }
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}
