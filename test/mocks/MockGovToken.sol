// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice Plain mintable ERC-20 standing in for the project governance token
///         (which does not exist yet; it launches externally with fixed
///         supply) or for Netko Share fee shares in unit tests.
contract MockGovToken {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory name_, string memory symbol_) {
        name = name_;
        symbol = symbol_;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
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

interface ILockAttackTarget {
    function claim() external returns (uint256);
    function withdraw() external;
    function sync() external returns (uint256);
    function createLock(uint256 amount, uint256 duration) external;
}

/// @notice Token that tries to reenter NetkoLock during transfer/transferFrom.
///         In `catchRevert` mode it records the block and completes normally;
///         otherwise the inner revert propagates and the outer call must fail
///         atomically. `attackFn`: 0=claim, 1=withdraw, 2=sync, 3=createLock.
contract ReentrantLockToken is MockGovToken {
    address public lock;
    bool public armed;
    bool public catchRevert;
    uint8 public attackFn;
    bool public reentryBlocked;
    bool public reentrySucceeded;

    constructor() MockGovToken("Reentrant Gov", "RGOV") {}

    function arm(address lock_, bool catchRevert_, uint8 attackFn_) external {
        lock = lock_;
        catchRevert = catchRevert_;
        attackFn = attackFn_;
        armed = true;
        reentryBlocked = false;
        reentrySucceeded = false;
    }

    function disarm() external {
        armed = false;
    }

    function transferFrom(address from, address to, uint256 amount) external override returns (bool) {
        if (armed && msg.sender == lock) _attack();
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external override returns (bool) {
        if (armed && msg.sender == lock) _attack();
        _move(msg.sender, to, amount);
        return true;
    }

    function _attack() internal {
        armed = false;
        if (catchRevert) {
            if (attackFn == 0) {
                try ILockAttackTarget(lock).claim() {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            } else if (attackFn == 1) {
                try ILockAttackTarget(lock).withdraw() {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            } else if (attackFn == 2) {
                try ILockAttackTarget(lock).sync() {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            } else {
                try ILockAttackTarget(lock).createLock(1e18, 52 weeks) {
                    reentrySucceeded = true;
                } catch {
                    reentryBlocked = true;
                }
            }
        } else {
            if (attackFn == 0) ILockAttackTarget(lock).claim();
            else if (attackFn == 1) ILockAttackTarget(lock).withdraw();
            else if (attackFn == 2) ILockAttackTarget(lock).sync();
            else ILockAttackTarget(lock).createLock(1e18, 52 weeks);
            reentrySucceeded = true;
        }
    }
}
