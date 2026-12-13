// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Mock Robinhood-style stock token: plain ERC-20 (18 decimals) plus
///         ERC-8056 uiMultiplier. Raw balances never rebase; the multiplier
///         only changes what a raw amount represents in shares.
contract MockStockToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    uint256 private _uiMultiplier = 1e18;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event UIMultiplierUpdated(uint256 oldMultiplier, uint256 newMultiplier, uint256 effectiveAtTimestamp);

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function uiMultiplier() external view returns (uint256) {
        return _uiMultiplier;
    }

    function setUIMultiplier(uint256 newMultiplier) external {
        emit UIMultiplierUpdated(_uiMultiplier, newMultiplier, block.timestamp);
        _uiMultiplier = newMultiplier;
    }

    function toUIAmount(uint256 rawAmount) external view returns (uint256) {
        return (rawAmount * _uiMultiplier) / 1e18;
    }

    function balanceOfUI(address account) external view returns (uint256) {
        return (balanceOf[account] * _uiMultiplier) / 1e18;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external virtual returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) internal virtual {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @notice Token that skims 1% of every transfer. Deposits into the vault
///         must revert via the balance-delta check.
contract FeeOnTransferToken is MockStockToken {
    constructor() MockStockToken("Fee Token", "FEE") {}

    function _move(address from, address to, uint256 amount) internal override {
        uint256 fee = amount / 100;
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount - fee;
        emit Transfer(from, to, amount - fee);
    }
}

/// @notice Token whose transfers return false without moving funds.
contract FalseReturnToken is MockStockToken {
    constructor() MockStockToken("False Token", "FALSE") {}

    function transfer(address, uint256) external pure override returns (bool) {
        return false;
    }

    function transferFrom(address, address, uint256) external pure override returns (bool) {
        return false;
    }
}

/// @notice Token with no return value on transfer/transferFrom (legacy style).
///         The vault's safe-transfer helper must accept it.
contract NoReturnToken {
    string public name = "No Return Token";
    string public symbol = "NORET";
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function transfer(address to, uint256 amount) external {
        _move(msg.sender, to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
    }

    function _move(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

interface IVaultAttackTarget {
    function mint(uint256 sharesOut, address to, uint256 maxFeeBps) external returns (uint256, uint256);
    function redeem(uint256 sharesIn, address to, uint256 maxFeeBps) external returns (uint256[] memory, uint256);
}

/// @notice Token that tries to reenter the vault during transferFrom (mint
///         path) and transfer (redeem path). In `catchRevert` mode it records
///         that the reentry was blocked and completes normally; otherwise the
///         inner revert propagates and the whole operation must fail safely.
contract ReentrantToken is MockStockToken {
    address public vault;
    bool public armed;
    bool public catchRevert;
    bool public reentryBlocked;
    bool public reentrySucceeded;

    constructor() MockStockToken("Reentrant Token", "REENT") {}

    function arm(address vault_, bool catchRevert_) external {
        vault = vault_;
        catchRevert = catchRevert_;
        armed = true;
        reentryBlocked = false;
        reentrySucceeded = false;
    }

    function disarm() external {
        armed = false;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        if (armed && msg.sender == vault) _attack(true);
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        if (armed && msg.sender == vault) _attack(false);
        _move(msg.sender, to, amount);
        return true;
    }

    function _attack(bool isMintPath) internal {
        armed = false; // attack once, avoid recursion through the inner call
        if (catchRevert) {
            if (isMintPath) {
                try IVaultAttackTarget(vault).mint(1e18, address(this), 100) {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            } else {
                try IVaultAttackTarget(vault).redeem(1e18, address(this), 100) {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            }
        } else {
            // Propagate: inner call must revert (reentrancy guard), taking
            // the whole outer operation down with it.
            if (isMintPath) {
                IVaultAttackTarget(vault).mint(1e18, address(this), 100);
            } else {
                IVaultAttackTarget(vault).redeem(1e18, address(this), 100);
            }
            reentrySucceeded = true;
        }
    }
}
