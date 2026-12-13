// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {NetkoLock} from "../contracts/NetkoLock.sol";
import {BasketVault} from "../contracts/BasketVault.sol";
import {MockGovToken} from "./mocks/MockGovToken.sol";
import {MockStockToken} from "./mocks/MockStockToken.sol";

contract NetkoLockTest is Test {
    MockGovToken internal gov;
    MockGovToken internal fee;
    NetkoLock internal lock;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    uint256 internal constant T0 = 1767623400; // Mon 2026-01-05 09:30 EST (market open)

    function setUp() public {
        vm.warp(T0);
        gov = new MockGovToken("Netko", "NETKO");
        fee = new MockGovToken("Netko Share", "NETKO-SHARE");
        lock = new NetkoLock(address(gov), address(fee));
        address[3] memory users = [alice, bob, carol];
        for (uint256 i = 0; i < 3; i++) {
            gov.mint(users[i], 1_000_000e18);
            vm.prank(users[i]);
            gov.approve(address(lock), type(uint256).max);
        }
    }

    function _lock(address user, uint256 amount, uint256 duration) internal {
        vm.prank(user);
        lock.createLock(amount, duration);
    }

    function _sendFees(uint256 amount) internal {
        fee.mint(address(lock), amount);
    }

    // ------------------------------------------------------------------
    // Constructor / lock creation
    // ------------------------------------------------------------------

    function test_Constructor_Immutables() public view {
        assertEq(lock.govToken(), address(gov));
        assertEq(lock.feeToken(), address(fee));
    }

    function test_Constructor_ZeroAddressReverts() public {
        vm.expectRevert(NetkoLock.ZeroAddress.selector);
        new NetkoLock(address(0), address(fee));
        vm.expectRevert(NetkoLock.ZeroAddress.selector);
        new NetkoLock(address(gov), address(0));
    }

    function test_CreateLock_WeightMath() public {
        _lock(alice, 520e18, 52 weeks);
        assertEq(lock.weightOf(alice), 520e18); // max duration: weight = amount
        _lock(bob, 520e18, 26 weeks);
        assertEq(lock.weightOf(bob), 260e18); // half duration: half weight
        _lock(carol, 520e18, 1 weeks);
        assertEq(lock.weightOf(carol), 10e18); // 520 / 52
        assertEq(lock.totalWeight(), 520e18 + 260e18 + 10e18);
        assertEq(gov.balanceOf(address(lock)), 1560e18);
        (uint256 amount, uint256 weight, uint64 unlockTime) = lock.locks(alice);
        assertEq(amount, 520e18);
        assertEq(weight, 520e18);
        assertEq(unlockTime, uint64(T0 + 52 weeks));
    }

    function test_CreateLock_DurationBounds() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.DurationOutOfRange.selector, 1 weeks - 1));
        lock.createLock(100e18, 1 weeks - 1);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.DurationOutOfRange.selector, 52 weeks + 1));
        lock.createLock(100e18, 52 weeks + 1);

        _lock(alice, 100e18, 1 weeks); // exact min ok
        _lock(bob, 100e18, 52 weeks); // exact max ok
    }

    function test_CreateLock_ZeroAmountAndDoubleLockRevert() public {
        vm.prank(alice);
        vm.expectRevert(NetkoLock.ZeroAmount.selector);
        lock.createLock(0, 52 weeks);

        _lock(alice, 100e18, 52 weeks);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.LockExists.selector);
        lock.createLock(100e18, 52 weeks);
    }

    function test_CreateLock_ZeroWeightReverts() public {
        // 1 wei for 1 week rounds to zero weight.
        vm.prank(alice);
        vm.expectRevert(NetkoLock.ZeroWeight.selector);
        lock.createLock(1, 1 weeks);
    }

    // ------------------------------------------------------------------
    // Increase / extend
    // ------------------------------------------------------------------

    function test_IncreaseAmount_PricedOnRemainingDuration() public {
        _lock(alice, 520e18, 52 weeks); // weight 520
        vm.warp(T0 + 26 weeks); // half the duration remains
        vm.prank(alice);
        lock.increaseAmount(520e18); // added weight = 520 * 26/52 = 260
        assertEq(lock.weightOf(alice), 780e18);
        (uint256 amount,,) = lock.locks(alice);
        assertEq(amount, 1040e18);
        assertEq(lock.totalWeight(), 780e18);
    }

    function test_IncreaseAmount_NoLockOrExpiredReverts() public {
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NoLock.selector);
        lock.increaseAmount(100e18);

        _lock(alice, 100e18, 1 weeks);
        vm.warp(T0 + 1 weeks); // exactly at expiry: expired
        vm.prank(alice);
        vm.expectRevert(NetkoLock.LockExpired.selector);
        lock.increaseAmount(100e18);
    }

    function test_ExtendDuration_AddsWeightOnFullAmount() public {
        _lock(alice, 520e18, 26 weeks); // weight 260
        vm.prank(alice);
        lock.extendDuration(52 weeks); // extension 26 weeks on 520 -> +260
        assertEq(lock.weightOf(alice), 520e18);
        (,, uint64 unlockTime) = lock.locks(alice);
        assertEq(unlockTime, uint64(T0 + 52 weeks));
    }

    function test_ExtendDuration_EquivalentToLongInitialLock() public {
        // Locking 26w then immediately extending to 52w equals locking 52w.
        _lock(alice, 520e18, 26 weeks);
        vm.prank(alice);
        lock.extendDuration(52 weeks);
        _lock(bob, 520e18, 52 weeks);
        assertEq(lock.weightOf(alice), lock.weightOf(bob));
    }

    function test_ExtendDuration_Reverts() public {
        _lock(alice, 100e18, 26 weeks);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.UnlockNotExtended.selector);
        lock.extendDuration(26 weeks); // same unlock
        vm.prank(alice);
        vm.expectRevert(NetkoLock.UnlockNotExtended.selector);
        lock.extendDuration(10 weeks); // shorter
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.DurationOutOfRange.selector, 52 weeks + 1));
        lock.extendDuration(52 weeks + 1);

        vm.prank(bob);
        vm.expectRevert(NetkoLock.NoLock.selector);
        lock.extendDuration(52 weeks);

        vm.warp(T0 + 26 weeks);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.LockExpired.selector);
        lock.extendDuration(52 weeks);
    }

    // ------------------------------------------------------------------
    // Withdraw
    // ------------------------------------------------------------------

    function test_Withdraw_TimingBoundary() public {
        _lock(alice, 100e18, 4 weeks);
        vm.warp(T0 + 4 weeks - 1);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.LockNotExpired.selector, uint64(T0 + 4 weeks)));
        lock.withdraw();

        vm.warp(T0 + 4 weeks);
        uint256 before = gov.balanceOf(alice);
        vm.prank(alice);
        lock.withdraw();
        assertEq(gov.balanceOf(alice), before + 100e18);
        assertEq(lock.weightOf(alice), 0);
        assertEq(lock.totalWeight(), 0);
    }

    function test_Withdraw_NoLockReverts() public {
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NoLock.selector);
        lock.withdraw();
    }

    function test_RelockAfterWithdraw() public {
        _lock(alice, 100e18, 1 weeks);
        vm.warp(T0 + 1 weeks);
        vm.prank(alice);
        lock.withdraw();
        _lock(alice, 200e18, 52 weeks);
        assertEq(lock.weightOf(alice), 200e18);
    }

    // ------------------------------------------------------------------
    // Fee distribution
    // ------------------------------------------------------------------

    function test_Fees_ProRataExact() public {
        _lock(alice, 100e18, 52 weeks); // weight 100
        _lock(bob, 300e18, 52 weeks); // weight 300
        _sendFees(400e18);
        lock.sync();
        assertEq(lock.pendingFees(alice), 100e18);
        assertEq(lock.pendingFees(bob), 300e18);

        vm.prank(alice);
        assertEq(lock.claim(), 100e18);
        assertEq(fee.balanceOf(alice), 100e18);
        vm.prank(bob);
        assertEq(lock.claim(), 300e18);
        assertEq(fee.balanceOf(address(lock)), 0);
        assertEq(lock.claimedTotal(), 400e18);
        assertEq(lock.accountedFees(), 400e18);
    }

    function test_Fees_LateLockerGetsNoRetroactiveFees() public {
        _lock(alice, 100e18, 52 weeks);
        _sendFees(100e18);
        lock.sync(); // all to alice
        _lock(bob, 100e18, 52 weeks); // enters after sync
        assertEq(lock.pendingFees(bob), 0);
        _sendFees(100e18);
        lock.sync(); // split evenly now
        assertEq(lock.pendingFees(alice), 150e18);
        assertEq(lock.pendingFees(bob), 50e18);
    }

    function test_Fees_ClaimAfterWithdraw() public {
        _lock(alice, 100e18, 1 weeks);
        _sendFees(52e18);
        lock.sync();
        vm.warp(T0 + 1 weeks);
        vm.prank(alice);
        lock.withdraw(); // principal back, fees settled to claimable
        // Accumulator rounding leaves at most a few wei of dust stranded.
        uint256 pending = lock.pendingFees(alice);
        assertLe(pending, 52e18);
        assertGe(pending, 52e18 - 2);
        vm.prank(alice);
        assertEq(lock.claim(), pending);
        assertEq(fee.balanceOf(alice) + fee.balanceOf(address(lock)), 52e18);
    }

    function test_Fees_SettlePreservedAcrossTopUpAndExtend() public {
        _lock(alice, 100e18, 52 weeks); // weight 100
        _lock(bob, 100e18, 52 weeks); // weight 100
        _sendFees(200e18);
        lock.sync(); // 100 each pending

        // Alice doubles her weight via top-up at T0 (remaining 52w).
        vm.prank(alice);
        lock.increaseAmount(100e18); // weight 200, pending 100 settled
        assertEq(lock.pendingFees(alice), 100e18);

        _sendFees(300e18);
        lock.sync(); // weights 200:100 -> alice +200, bob +100
        assertEq(lock.pendingFees(alice), 300e18);
        assertEq(lock.pendingFees(bob), 200e18);

        // Bob extends (already max from T0, warp first so extension exists).
        vm.warp(T0 + 26 weeks);
        vm.prank(bob);
        lock.extendDuration(52 weeks); // unlock T0+78w, extension 26w on 100 -> +50 weight
        assertEq(lock.weightOf(bob), 150e18);
        assertEq(lock.pendingFees(bob), 200e18); // preserved
    }

    function test_Sync_NoLockersReverts_FeesWaitForFirstLocker() public {
        _sendFees(100e18);
        vm.expectRevert(NetkoLock.NoLockers.selector);
        lock.sync();
        // Documented bootstrap behavior: first locker receives pending fees.
        // The deploy sequence places a bootstrap lock before the vault's
        // first mint so this never distributes real fees to a latecomer.
        _lock(alice, 100e18, 52 weeks);
        lock.sync();
        assertEq(lock.pendingFees(alice), 100e18);
    }

    function test_Sync_ZeroDeltaIsNoop() public {
        _lock(alice, 100e18, 52 weeks);
        assertEq(lock.sync(), 0);
        _sendFees(10e18);
        assertEq(lock.sync(), 10e18);
        assertEq(lock.sync(), 0); // nothing new
    }

    function test_Claim_NothingAndDoubleClaimRevert() public {
        _lock(alice, 100e18, 52 weeks);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NothingToClaim.selector);
        lock.claim();

        _sendFees(10e18);
        lock.sync();
        vm.prank(alice);
        lock.claim();
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NothingToClaim.selector);
        lock.claim();
    }

    function test_Fees_MultipleSyncsAndClaimsInterleaved() public {
        _lock(alice, 100e18, 52 weeks);
        _lock(bob, 100e18, 52 weeks);
        for (uint256 i = 0; i < 5; i++) {
            _sendFees(20e18);
            lock.sync();
            vm.prank(alice);
            lock.claim(); // alice claims every round: 10 each
        }
        assertEq(fee.balanceOf(alice), 50e18);
        assertEq(lock.pendingFees(bob), 50e18);
        vm.prank(bob);
        assertEq(lock.claim(), 50e18);
        assertEq(fee.balanceOf(address(lock)), 0);
    }

    // ------------------------------------------------------------------
    // Vote
    // ------------------------------------------------------------------

    function _basket() internal view returns (address[] memory tokens, uint256[] memory units) {
        tokens = new address[](2);
        tokens[0] = address(gov);
        tokens[1] = address(fee);
        units = new uint256[](2);
        units[0] = 1e18;
        units[1] = 2e18;
    }

    function test_Vote_PassWithQuorum() public {
        _lock(alice, 100e18, 52 weeks); // weight 100
        _lock(bob, 100e18, 52 weeks); // weight 100, total 200
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2-basket"));
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Active));

        vm.prank(alice);
        lock.castVote(id, true);
        vm.prank(bob);
        lock.castVote(id, true);

        vm.warp(T0 + 7 days);
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Passed));
        (,,,, uint256 forW, uint256 againstW,,,) = lock.getProposal(id);
        assertEq(forW, 200e18);
        assertEq(againstW, 0);
    }

    function test_Vote_FailWithoutQuorum() public {
        _lock(alice, 10e18, 52 weeks); // weight 10
        _lock(bob, 1000e18, 52 weeks); // weight 1000, total 1010
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true); // 10 / 1010 < 10% quorum
        vm.warp(T0 + 7 days);
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Failed));
    }

    function test_Vote_QuorumExactBoundaryPasses() public {
        _lock(alice, 100e18, 52 weeks); // weight 100
        _lock(bob, 900e18, 52 weeks); // weight 900, total 1000
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true); // exactly 10%
        vm.warp(T0 + 7 days);
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Passed));
    }

    function test_Vote_FailWhenAgainstWins() public {
        _lock(alice, 100e18, 52 weeks);
        _lock(bob, 200e18, 52 weeks);
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true);
        vm.prank(bob);
        lock.castVote(id, false);
        vm.warp(T0 + 7 days);
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Failed));
    }

    function test_Vote_ChangeVoteMovesWeight() public {
        _lock(alice, 100e18, 52 weeks);
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true);
        vm.prank(alice);
        lock.castVote(id, true); // same side again: no double count
        (,,,, uint256 forW, uint256 againstW,,,) = lock.getProposal(id);
        assertEq(forW, 100e18);
        assertEq(againstW, 0);

        vm.prank(alice);
        lock.castVote(id, false);
        (,,,, forW, againstW,,,) = lock.getProposal(id);
        assertEq(forW, 0);
        assertEq(againstW, 100e18);
    }

    function test_Vote_RecastAfterTopUpUpdatesWeight() public {
        _lock(alice, 100e18, 52 weeks);
        (address[] memory tokens, uint256[] memory units) = _basket();
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true);
        vm.prank(alice);
        lock.increaseAmount(100e18); // weight now 200
        vm.prank(alice);
        lock.castVote(id, true);
        (,,,, uint256 forW,,,,) = lock.getProposal(id);
        assertEq(forW, 200e18);
    }

    function test_Vote_Gates() public {
        (address[] memory tokens, uint256[] memory units) = _basket();
        // No lock: cannot propose.
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NoVotingWeight.selector);
        lock.propose(tokens, units, bytes32("v2"));

        // Lock ending before voting end: cannot propose or vote.
        _lock(alice, 100e18, 1 weeks); // unlock == T0 + 7 days == votingEnd
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                NetkoLock.LockEndsBeforeVoteEnd.selector, uint64(T0 + 1 weeks), uint64(T0 + 7 days)
            )
        );
        lock.propose(tokens, units, bytes32("v2"));

        _lock(bob, 100e18, 52 weeks);
        vm.prank(bob);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));

        // Alice's lock ends exactly at voting end: cannot vote.
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(
                NetkoLock.LockEndsBeforeVoteEnd.selector, uint64(T0 + 1 weeks), uint64(T0 + 7 days)
            )
        );
        lock.castVote(id, true);

        // No lock at all: cannot vote.
        vm.prank(carol);
        vm.expectRevert(NetkoLock.NoVotingWeight.selector);
        lock.castVote(id, true);

        // Unknown proposal.
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.ProposalNotFound.selector, 99));
        lock.castVote(99, true);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.ProposalNotFound.selector, 99));
        lock.proposalState(99);

        // After voting end.
        vm.warp(T0 + 7 days);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.VotingEnded.selector, id));
        lock.castVote(id, true);
    }

    function test_Vote_BasketValidation() public {
        _lock(alice, 100e18, 52 weeks);

        address[] memory tokens = new address[](2);
        tokens[0] = address(gov);
        tokens[1] = address(gov); // duplicate
        uint256[] memory units = new uint256[](2);
        units[0] = 1e18;
        units[1] = 1e18;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.DuplicateToken.selector, address(gov)));
        lock.propose(tokens, units, bytes32("v2"));

        units[1] = 0;
        tokens[1] = address(fee);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.ZeroUnit.selector);
        lock.propose(tokens, units, bytes32("v2"));

        uint256[] memory shortUnits = new uint256[](1);
        shortUnits[0] = 1e18;
        vm.prank(alice);
        vm.expectRevert(NetkoLock.LengthMismatch.selector);
        lock.propose(tokens, shortUnits, bytes32("v2"));

        address[] memory empty = new address[](0);
        uint256[] memory emptyU = new uint256[](0);
        vm.prank(alice);
        vm.expectRevert(NetkoLock.EmptyBasket.selector);
        lock.propose(empty, emptyU, bytes32("v2"));

        address[] memory many = new address[](17);
        uint256[] memory manyU = new uint256[](17);
        for (uint256 i = 0; i < 17; i++) {
            many[i] = address(uint160(0x1000 + i));
            manyU[i] = 1e18;
        }
        vm.prank(alice);
        vm.expectRevert(NetkoLock.TooManyComponents.selector);
        lock.propose(many, manyU, bytes32("v2"));

        tokens[1] = address(0);
        units[1] = 1e18;
        vm.prank(alice);
        vm.expectRevert(NetkoLock.ZeroAddress.selector);
        lock.propose(tokens, units, bytes32("v2"));
    }

    // ------------------------------------------------------------------
    // Integration: documented deploy sequence with the real BasketVault
    // ------------------------------------------------------------------

    function test_Integration_DeploySequenceAndFeeFlow() public {
        // Basket components (mocks here; canonical tokens on fork/mainnet).
        MockStockToken[2] memory stocks;
        address[] memory tokens = new address[](2);
        uint256[] memory units = new uint256[](2);
        for (uint256 i = 0; i < 2; i++) {
            stocks[i] = new MockStockToken("STK", "STK");
            tokens[i] = address(stocks[i]);
            units[i] = 1e18;
        }
        MockGovToken govToken = new MockGovToken("Netko", "NETKO");

        // Step 2-3: predict vault CREATE address (next-but-one nonce from
        // this test contract: lock deploy consumes one nonce), deploy lock.
        uint64 nonce = vm.getNonce(address(this));
        address predictedVault = vm.computeCreateAddress(address(this), nonce + 1);
        NetkoLock netkoLock = new NetkoLock(address(govToken), predictedVault);

        // Step 4: deploy vault with feeRecipient = lock; assert prediction.
        BasketVault vault = new BasketVault(tokens, units, address(netkoLock), "Netko Share", "NETKO-SHARE");
        assertEq(address(vault), predictedVault, "vault address prediction");
        assertEq(vault.feeRecipient(), address(netkoLock));
        assertEq(netkoLock.feeToken(), address(vault));

        // Step 5: bootstrap lock before first mint.
        govToken.mint(alice, 1000e18);
        vm.startPrank(alice);
        govToken.approve(address(netkoLock), type(uint256).max);
        netkoLock.createLock(1000e18, 52 weeks);
        vm.stopPrank();

        // Bob mints 100 shares at market open (10 bps fee = 0.1 share).
        for (uint256 i = 0; i < 2; i++) {
            stocks[i].mint(bob, 1000e18);
            vm.prank(bob);
            stocks[i].approve(address(vault), type(uint256).max);
        }
        vm.prank(bob);
        (uint256 net, uint256 feeShares) = vault.mint(100e18, bob, 100);
        assertEq(feeShares, 0.1e18);
        assertEq(net, 99.9e18);
        assertEq(vault.balanceOf(address(netkoLock)), 0.1e18);

        // Alice (sole locker) syncs and claims the fee shares.
        netkoLock.sync();
        assertEq(netkoLock.pendingFees(alice), 0.1e18);
        vm.prank(alice);
        assertEq(netkoLock.claim(), 0.1e18);
        assertEq(vault.balanceOf(alice), 0.1e18);

        // Claimed fee shares are ordinary backed shares: redeem them.
        vm.prank(alice);
        (uint256[] memory amountsOut,) = vault.redeem(0.1e18, alice, 100);
        // 10 bps redeem fee on 0.1 share = 0.0001 share back to the lock.
        assertEq(amountsOut[0], 0.0999e18);
        assertEq(stocks[0].balanceOf(alice), 0.0999e18);
        assertEq(vault.balanceOf(address(netkoLock)), 0.0001e18);
    }
}
