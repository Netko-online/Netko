// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IERC20.sol";

/// @title NetkoLock
/// @notice Lock the project token to (a) earn a pro-rata share of BasketVault mint/redeem
///         fees (paid in Netko Share) and (b) vote on the composition of
///         the NEXT basket version.
///
/// @dev Honest scope, by construction:
///      - The v1 basket is immutable. A vote here CANNOT change the running
///        vault, move any funds, or execute anything. A passed proposal is a
///        public, weight-backed signal for the v2 basket; execution means
///        deploying a v2 vault and letting holders migrate voluntarily.
///      - Weight is FIXED at lock time: weight = amount * duration / 52 weeks.
///        It does not decay (unlike veCRV). Fixed weight makes the fee
///        accumulator exact: every fee sync is split precisely pro-rata by
///        weight at that moment, with no checkpoint machinery. The tradeoff
///        is documented in design.md: a lock near expiry keeps its weight
///        until withdrawal, because the capital stayed committed throughout.
///      - Lock duration is 1 to 52 weeks. There is no early unlock.
///      - No owner, no pause, no upgrade, no sweep. Governance token and fee
///        token are immutable constructor parameters. This contract never
///        creates the project token; it only accepts its address.
///
///      Deploy order (feeRecipient in BasketVault is immutable, and the fee
///      token here is the vault itself, so the two addresses are mutually
///      dependent and one must be predicted):
///        1. The project token exists (launched externally, fixed supply).
///        2. Predict the BasketVault CREATE address from the deployer nonce
///           that will be used in step 4.
///        3. Deploy NetkoLock(govToken, feeToken = predicted vault address).
///        4. Deploy BasketVault(..., feeRecipient = NetkoLock address) with
///           exactly the predicted nonce; assert the landed address matches.
///        5. Place a bootstrap lock BEFORE the vault sees its first mint, so
///           early fees are never synced to an empty locker set.
///      If any assertion fails, abandon the pair and redeploy both; nothing
///      has value during the sequence.
///
///      UNAUDITED. Testnet first.
contract NetkoLock {
    /// @notice Governance token (the project token). Immutable; set at construction.
    address public immutable govToken;
    /// @notice Fee token (Netko Share from BasketVault). Immutable.
    address public immutable feeToken;

    uint256 public constant MIN_LOCK_DURATION = 1 weeks;
    uint256 public constant MAX_LOCK_DURATION = 52 weeks;
    uint256 public constant VOTING_PERIOD = 7 days;
    /// @notice Quorum: voted weight must reach 10% of total weight at
    ///         proposal creation for a proposal to pass.
    uint256 public constant QUORUM_BPS = 1000;
    uint256 public constant MAX_COMPONENTS = 16;

    uint256 internal constant BPS_DENOMINATOR = 10_000;
    uint256 internal constant ACC_SCALE = 1e18;

    struct Lock {
        uint256 amount;
        uint256 weight;
        uint64 unlockTime;
    }

    struct Proposal {
        address proposer;
        uint64 createdAt;
        uint64 votingEnd;
        uint256 totalWeightAtCreation;
        uint256 forWeight;
        uint256 againstWeight;
        bytes32 descriptionHash;
        address[] tokens;
        uint256[] units;
    }

    struct VoteRecord {
        uint256 weight;
        bool support;
        bool voted;
    }

    enum ProposalState {
        Active,
        Passed,
        Failed
    }

    mapping(address => Lock) public locks;
    uint256 public totalWeight;

    // Fee accumulator: accPerWeight grows by syncedFees * 1e18 / totalWeight.
    // A user's unsettled entitlement is weight * accPerWeight / 1e18 - debt.
    uint256 public accPerWeight;
    /// @notice Total fee tokens ever synced into the accumulator.
    uint256 public accountedFees;
    /// @notice Total fee tokens ever paid out via claim(). Tracked so sync()
    ///         can compute the unsynced delta exactly:
    ///         unsynced = balance + claimedTotal - accountedFees.
    uint256 public claimedTotal;
    mapping(address => uint256) public claimable;
    mapping(address => uint256) internal _debt;

    Proposal[] internal _proposals;
    mapping(uint256 => mapping(address => VoteRecord)) public votes;

    uint256 private _reentrancyLock = 1;

    event LockCreated(address indexed user, uint256 amount, uint256 duration, uint256 weight, uint64 unlockTime);
    event LockIncreased(address indexed user, uint256 addedAmount, uint256 addedWeight, uint256 newWeight);
    event LockExtended(address indexed user, uint64 newUnlockTime, uint256 addedWeight, uint256 newWeight);
    event Withdrawn(address indexed user, uint256 amount, uint256 weightRemoved);
    event FeesSynced(uint256 amount, uint256 accPerWeight);
    event FeesClaimed(address indexed user, uint256 amount);
    event ProposalCreated(
        uint256 indexed proposalId, address indexed proposer, uint64 votingEnd, bytes32 descriptionHash
    );
    event VoteCast(uint256 indexed proposalId, address indexed voter, bool support, uint256 weight);

    error ZeroAddress();
    error ZeroAmount();
    error LockExists();
    error NoLock();
    error LockExpired();
    error LockNotExpired(uint64 unlockTime);
    error DurationOutOfRange(uint256 duration);
    error UnlockNotExtended();
    error ZeroWeight();
    error DepositShortfall(uint256 expected, uint256 received);
    error TransferFailed(address token);
    error Reentrancy();
    error NoLockers();
    error NothingToClaim();
    error LengthMismatch();
    error EmptyBasket();
    error TooManyComponents();
    error ZeroUnit();
    error DuplicateToken(address token);
    error ProposalNotFound(uint256 proposalId);
    error VotingEnded(uint256 proposalId);
    error NoVotingWeight();
    error LockEndsBeforeVoteEnd(uint64 unlockTime, uint64 votingEnd);

    modifier nonReentrant() {
        if (_reentrancyLock != 1) revert Reentrancy();
        _reentrancyLock = 2;
        _;
        _reentrancyLock = 1;
    }

    /// @param govToken_ The project token (launched externally).
    /// @param feeToken_ The BasketVault share token (Netko Share). Because the
    ///        vault's feeRecipient must be this contract, the vault address
    ///        is predicted from the deployer nonce before either deploys;
    ///        see the deploy order in the contract docstring.
    constructor(address govToken_, address feeToken_) {
        if (govToken_ == address(0) || feeToken_ == address(0)) revert ZeroAddress();
        govToken = govToken_;
        feeToken = feeToken_;
    }

    // ------------------------------------------------------------------
    // Lock
    // ------------------------------------------------------------------

    /// @notice Lock `amount` of the project token for `duration` (1–52 weeks).
    ///         Weight = amount * duration / 52 weeks, fixed until withdrawal.
    function createLock(uint256 amount, uint256 duration) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (duration < MIN_LOCK_DURATION || duration > MAX_LOCK_DURATION) {
            revert DurationOutOfRange(duration);
        }
        Lock storage l = locks[msg.sender];
        if (l.amount != 0) revert LockExists();
        uint256 weight = (amount * duration) / MAX_LOCK_DURATION;
        if (weight == 0) revert ZeroWeight();

        _pullExactGov(msg.sender, amount);

        uint64 unlockTime = uint64(block.timestamp + duration);
        l.amount = amount;
        l.weight = weight;
        l.unlockTime = unlockTime;
        totalWeight += weight;
        // Start earning only from fees synced after this lock exists.
        _debt[msg.sender] = (weight * accPerWeight) / ACC_SCALE;
        emit LockCreated(msg.sender, amount, duration, weight, unlockTime);
    }

    /// @notice Add project tokens to an active lock. Added weight is priced on the
    ///         remaining duration: added * (unlockTime - now) / 52 weeks.
    function increaseAmount(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Lock storage l = locks[msg.sender];
        if (l.amount == 0) revert NoLock();
        if (block.timestamp >= l.unlockTime) revert LockExpired();

        _settle(msg.sender);
        _pullExactGov(msg.sender, amount);

        uint256 remaining = uint256(l.unlockTime) - block.timestamp;
        uint256 addedWeight = (amount * remaining) / MAX_LOCK_DURATION;
        l.amount += amount;
        l.weight += addedWeight;
        totalWeight += addedWeight;
        _debt[msg.sender] = (l.weight * accPerWeight) / ACC_SCALE;
        emit LockIncreased(msg.sender, amount, addedWeight, l.weight);
    }

    /// @notice Extend an active lock to `newDuration` from now (max 52 weeks).
    ///         Added weight = amount * extension / 52 weeks, on the full
    ///         locked amount. Weight never decreases.
    function extendDuration(uint256 newDuration) external nonReentrant {
        if (newDuration > MAX_LOCK_DURATION) revert DurationOutOfRange(newDuration);
        Lock storage l = locks[msg.sender];
        if (l.amount == 0) revert NoLock();
        if (block.timestamp >= l.unlockTime) revert LockExpired();
        uint64 newUnlockTime = uint64(block.timestamp + newDuration);
        if (newUnlockTime <= l.unlockTime) revert UnlockNotExtended();

        _settle(msg.sender);
        uint256 extension = uint256(newUnlockTime) - uint256(l.unlockTime);
        uint256 addedWeight = (l.amount * extension) / MAX_LOCK_DURATION;
        l.unlockTime = newUnlockTime;
        l.weight += addedWeight;
        totalWeight += addedWeight;
        _debt[msg.sender] = (l.weight * accPerWeight) / ACC_SCALE;
        emit LockExtended(msg.sender, newUnlockTime, addedWeight, l.weight);
    }

    /// @notice Withdraw the full locked amount after expiry. Accrued fees are
    ///         settled into `claimable` and remain claimable afterwards;
    ///         principal withdrawal never depends on the fee token.
    function withdraw() external nonReentrant {
        Lock storage l = locks[msg.sender];
        if (l.amount == 0) revert NoLock();
        if (block.timestamp < l.unlockTime) revert LockNotExpired(l.unlockTime);

        _settle(msg.sender);
        uint256 amount = l.amount;
        uint256 weight = l.weight;
        l.amount = 0;
        l.weight = 0;
        l.unlockTime = 0;
        totalWeight -= weight;
        _debt[msg.sender] = 0;
        _push(govToken, msg.sender, amount);
        emit Withdrawn(msg.sender, amount, weight);
    }

    // ------------------------------------------------------------------
    // Fee distribution (accumulator, pull-based)
    // ------------------------------------------------------------------

    /// @notice Fold newly arrived fee shares into the accumulator, splitting
    ///         them pro-rata by current weight. Permissionless.
    /// @dev Reverts while totalWeight == 0 so fees are never credited to an
    ///      empty set; they stay in the balance and the first sync after a
    ///      lock exists distributes them. The deploy sequence places a
    ///      bootstrap lock before the vault's first mint (see docstring).
    ///      Rounding dust (< totalWeight / 1e18 wei per sync) stays in the
    ///      contract; there is no sweep.
    function sync() external nonReentrant returns (uint256 amount) {
        uint256 balance = IERC20(feeToken).balanceOf(address(this));
        amount = balance + claimedTotal - accountedFees;
        if (amount == 0) return 0;
        if (totalWeight == 0) revert NoLockers();
        accountedFees += amount;
        accPerWeight += (amount * ACC_SCALE) / totalWeight;
        emit FeesSynced(amount, accPerWeight);
    }

    /// @notice Claim all accrued fee shares.
    function claim() external nonReentrant returns (uint256 amount) {
        _settle(msg.sender);
        amount = claimable[msg.sender];
        if (amount == 0) revert NothingToClaim();
        claimable[msg.sender] = 0;
        claimedTotal += amount;
        _push(feeToken, msg.sender, amount);
        emit FeesClaimed(msg.sender, amount);
    }

    /// @notice Fees claimable by `user` right now, including unsettled
    ///         accrual from already-synced fees. Fees sitting in the
    ///         contract but not yet synced are not included; call sync().
    function pendingFees(address user) external view returns (uint256) {
        uint256 weight = locks[user].weight;
        uint256 unsettled = (weight * accPerWeight) / ACC_SCALE - _debt[user];
        return claimable[user] + unsettled;
    }

    function weightOf(address user) external view returns (uint256) {
        return locks[user].weight;
    }

    /// @dev Move unsettled accrual into claimable at the user's current
    ///      weight. Must run before any weight change.
    function _settle(address user) internal {
        uint256 weight = locks[user].weight;
        uint256 entitlement = (weight * accPerWeight) / ACC_SCALE;
        uint256 debt = _debt[user];
        if (entitlement > debt) {
            claimable[user] += entitlement - debt;
        }
        _debt[user] = entitlement;
    }

    // ------------------------------------------------------------------
    // Basket-v2 vote (signal only; cannot touch the v1 vault)
    // ------------------------------------------------------------------

    /// @notice Propose a basket composition for the next vault version.
    /// @dev The proposer must hold a lock that stays locked past the voting
    ///      end. A passed proposal executes nothing on-chain; it is the
    ///      public signal to deploy a v2 vault with this composition and let
    ///      holders migrate voluntarily. The v1 vault is immutable and this
    ///      contract has no power over it.
    function propose(address[] calldata tokens, uint256[] calldata units, bytes32 descriptionHash)
        external
        nonReentrant
        returns (uint256 proposalId)
    {
        Lock storage l = locks[msg.sender];
        if (l.weight == 0) revert NoVotingWeight();
        uint64 votingEnd = uint64(block.timestamp + VOTING_PERIOD);
        if (l.unlockTime <= votingEnd) revert LockEndsBeforeVoteEnd(l.unlockTime, votingEnd);
        _validateBasket(tokens, units);

        proposalId = _proposals.length;
        Proposal storage p = _proposals.push();
        p.proposer = msg.sender;
        p.createdAt = uint64(block.timestamp);
        p.votingEnd = votingEnd;
        p.totalWeightAtCreation = totalWeight;
        p.descriptionHash = descriptionHash;
        p.tokens = tokens;
        p.units = units;
        emit ProposalCreated(proposalId, msg.sender, votingEnd, descriptionHash);
    }

    /// @notice Vote for or against a basket-v2 proposal with full lock
    ///         weight. The lock must extend past the voting end, so voted
    ///         weight stays committed through the decision. Re-casting
    ///         replaces the previous vote at current weight.
    function castVote(uint256 proposalId, bool support) external nonReentrant {
        if (proposalId >= _proposals.length) revert ProposalNotFound(proposalId);
        Proposal storage p = _proposals[proposalId];
        if (block.timestamp >= p.votingEnd) revert VotingEnded(proposalId);
        Lock storage l = locks[msg.sender];
        if (l.weight == 0) revert NoVotingWeight();
        if (l.unlockTime <= p.votingEnd) revert LockEndsBeforeVoteEnd(l.unlockTime, p.votingEnd);

        VoteRecord storage v = votes[proposalId][msg.sender];
        if (v.voted) {
            if (v.support) p.forWeight -= v.weight;
            else p.againstWeight -= v.weight;
        }
        v.weight = l.weight;
        v.support = support;
        v.voted = true;
        if (support) p.forWeight += l.weight;
        else p.againstWeight += l.weight;
        emit VoteCast(proposalId, msg.sender, support, l.weight);
    }

    function proposalCount() external view returns (uint256) {
        return _proposals.length;
    }

    function proposalState(uint256 proposalId) external view returns (ProposalState) {
        if (proposalId >= _proposals.length) revert ProposalNotFound(proposalId);
        Proposal storage p = _proposals[proposalId];
        if (block.timestamp < p.votingEnd) return ProposalState.Active;
        uint256 voted = p.forWeight + p.againstWeight;
        bool quorum = voted * BPS_DENOMINATOR >= p.totalWeightAtCreation * QUORUM_BPS;
        if (quorum && p.forWeight > p.againstWeight) return ProposalState.Passed;
        return ProposalState.Failed;
    }

    function getProposal(uint256 proposalId)
        external
        view
        returns (
            address proposer,
            uint64 createdAt,
            uint64 votingEnd,
            uint256 totalWeightAtCreation,
            uint256 forWeight,
            uint256 againstWeight,
            bytes32 descriptionHash,
            address[] memory tokens,
            uint256[] memory units
        )
    {
        if (proposalId >= _proposals.length) revert ProposalNotFound(proposalId);
        Proposal storage p = _proposals[proposalId];
        return (
            p.proposer,
            p.createdAt,
            p.votingEnd,
            p.totalWeightAtCreation,
            p.forWeight,
            p.againstWeight,
            p.descriptionHash,
            p.tokens,
            p.units
        );
    }

    function _validateBasket(address[] calldata tokens, uint256[] calldata units) internal pure {
        if (tokens.length != units.length) revert LengthMismatch();
        if (tokens.length == 0) revert EmptyBasket();
        if (tokens.length > MAX_COMPONENTS) revert TooManyComponents();
        for (uint256 i = 0; i < tokens.length; i++) {
            if (tokens[i] == address(0)) revert ZeroAddress();
            if (units[i] == 0) revert ZeroUnit();
            for (uint256 j = i + 1; j < tokens.length; j++) {
                if (tokens[i] == tokens[j]) revert DuplicateToken(tokens[i]);
            }
        }
    }

    // ------------------------------------------------------------------
    // Token movement (same discipline as BasketVault)
    // ------------------------------------------------------------------

    /// @dev Pulls exactly `amount` of govToken, verifying the balance delta
    ///      so a fee-on-transfer governance token reverts instead of
    ///      silently under-collateralizing locks.
    function _pullExactGov(address from, uint256 amount) internal {
        uint256 before = IERC20(govToken).balanceOf(address(this));
        _callToken(govToken, abi.encodeWithSelector(IERC20.transferFrom.selector, from, address(this), amount));
        uint256 received = IERC20(govToken).balanceOf(address(this)) - before;
        if (received != amount) revert DepositShortfall(amount, received);
    }

    function _push(address token, address to, uint256 amount) internal {
        _callToken(token, abi.encodeWithSelector(IERC20.transfer.selector, to, amount));
    }

    function _callToken(address token, bytes memory data) internal {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool)))) {
            revert TransferFailed(token);
        }
    }
}
