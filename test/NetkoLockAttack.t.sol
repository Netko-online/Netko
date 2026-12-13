// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {NetkoLock} from "../contracts/NetkoLock.sol";
import {MockGovToken, ReentrantLockToken} from "./mocks/MockGovToken.sol";
import {FeeOnTransferToken} from "./mocks/MockStockToken.sol";

contract NetkoLockAttackTest is Test {
    MockGovToken internal gov;
    MockGovToken internal fee;
    NetkoLock internal lock;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal attacker = makeAddr("attacker");

    uint256 internal constant T0 = 1767623400;

    function setUp() public {
        vm.warp(T0);
        gov = new MockGovToken("Netko", "NETKO");
        fee = new MockGovToken("Netko Share", "NETKO-SHARE");
        lock = new NetkoLock(address(gov), address(fee));
        gov.mint(alice, 1_000_000e18);
        gov.mint(bob, 1_000_000e18);
        gov.mint(attacker, 10_000_000e18);
        vm.prank(alice);
        gov.approve(address(lock), type(uint256).max);
        vm.prank(bob);
        gov.approve(address(lock), type(uint256).max);
        vm.prank(attacker);
        gov.approve(address(lock), type(uint256).max);
    }

    // ------------------------------------------------------------------
    // Reentrancy
    // ------------------------------------------------------------------

    function test_Reentrancy_GovTokenOnCreateLock_Blocked() public {
        ReentrantLockToken evil = new ReentrantLockToken();
        NetkoLock l = new NetkoLock(address(evil), address(fee));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(l), type(uint256).max);

        evil.arm(address(l), true, 3); // reenter createLock during transferFrom
        vm.prank(alice);
        l.createLock(100e18, 52 weeks);
        assertTrue(evil.reentryBlocked());
        assertFalse(evil.reentrySucceeded());
        assertEq(l.weightOf(alice), 100e18);
    }

    function test_Reentrancy_GovTokenOnCreateLock_PropagatingRevertsAtomically() public {
        ReentrantLockToken evil = new ReentrantLockToken();
        NetkoLock l = new NetkoLock(address(evil), address(fee));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(l), type(uint256).max);

        evil.arm(address(l), false, 3);
        vm.prank(alice);
        vm.expectRevert(); // guard revert surfaces through the token call
        l.createLock(100e18, 52 weeks);
        assertEq(l.weightOf(alice), 0);
        assertEq(evil.balanceOf(alice), 1000e18);
    }

    function test_Reentrancy_FeeTokenOnClaim_Blocked() public {
        ReentrantLockToken evilFee = new ReentrantLockToken();
        NetkoLock l = new NetkoLock(address(gov), address(evilFee));
        vm.prank(alice);
        gov.approve(address(l), type(uint256).max);
        vm.prank(alice);
        l.createLock(100e18, 52 weeks);
        evilFee.mint(address(l), 50e18);
        l.sync();

        evilFee.arm(address(l), true, 0); // reenter claim during payout
        vm.prank(alice);
        assertEq(l.claim(), 50e18);
        assertTrue(evilFee.reentryBlocked());
        assertFalse(evilFee.reentrySucceeded());
        assertEq(evilFee.balanceOf(alice), 50e18);
        // No double claim afterwards.
        vm.prank(alice);
        vm.expectRevert(NetkoLock.NothingToClaim.selector);
        l.claim();
    }

    function test_Reentrancy_GovTokenOnWithdraw_Blocked() public {
        ReentrantLockToken evil = new ReentrantLockToken();
        NetkoLock l = new NetkoLock(address(evil), address(fee));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(l), type(uint256).max);
        vm.prank(alice);
        l.createLock(100e18, 1 weeks);
        vm.warp(T0 + 1 weeks);

        evil.arm(address(l), true, 1); // reenter withdraw during payout
        vm.prank(alice);
        l.withdraw();
        assertTrue(evil.reentryBlocked());
        assertEq(evil.balanceOf(alice), 1000e18); // principal returned exactly once
    }

    // ------------------------------------------------------------------
    // Non-standard tokens
    // ------------------------------------------------------------------

    function test_FeeOnTransferGovToken_CreateLockReverts() public {
        FeeOnTransferToken fot = new FeeOnTransferToken();
        NetkoLock l = new NetkoLock(address(fot), address(fee));
        fot.mint(alice, 1000e18);
        vm.prank(alice);
        fot.approve(address(l), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.DepositShortfall.selector, 100e18, 99e18));
        l.createLock(100e18, 52 weeks);
        assertEq(l.weightOf(alice), 0);
    }

    // ------------------------------------------------------------------
    // Flash-lock / sniping economics
    // ------------------------------------------------------------------

    function test_FlashLock_CannotExitOrVoteCheaply() public {
        // Minimum lock is 1 week: no same-block or same-week exit.
        vm.prank(attacker);
        lock.createLock(5200e18, 1 weeks);
        // Weight is duration-priced: 5200 locked for 1 week weighs the same
        // as 100 locked for 52 weeks.
        assertEq(lock.weightOf(attacker), 100e18);
        vm.prank(attacker);
        vm.expectRevert(abi.encodeWithSelector(NetkoLock.LockNotExpired.selector, uint64(T0 + 1 weeks)));
        lock.withdraw();

        // A fresh minimum lock cannot vote on a fresh proposal: its unlock
        // is not past the 7-day voting end.
        vm.prank(alice);
        lock.createLock(100e18, 52 weeks);
        address[] memory tokens = new address[](1);
        tokens[0] = address(gov);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(attacker);
        vm.expectRevert(
            abi.encodeWithSelector(
                NetkoLock.LockEndsBeforeVoteEnd.selector, uint64(T0 + 1 weeks), uint64(T0 + 7 days)
            )
        );
        lock.castVote(id, true);
    }

    function test_FeeSnipe_BoundedByDurationWeight() public {
        // Alice locked long ago. A large fee lands; attacker locks the
        // minimum duration just before sync to snipe a share.
        vm.prank(alice);
        lock.createLock(100e18, 52 weeks); // weight 100
        fee.mint(address(lock), 100e18);

        vm.prank(attacker);
        lock.createLock(5200e18, 1 weeks); // weight 100, capital locked 1 week
        lock.sync();
        // Attacker captures half the fee, but paid for it: 52x Alice's
        // capital committed for a week, and Alice could have synced first
        // (sync is permissionless) to deny the snipe entirely.
        assertEq(lock.pendingFees(attacker), 50e18);
        assertEq(lock.pendingFees(alice), 50e18);
    }

    function test_FeeSnipe_DeniedByEarlySync() public {
        vm.prank(alice);
        lock.createLock(100e18, 52 weeks);
        fee.mint(address(lock), 100e18);
        lock.sync(); // anyone syncs before the attacker locks
        vm.prank(attacker);
        lock.createLock(5200e18, 1 weeks);
        assertEq(lock.pendingFees(attacker), 0);
        assertEq(lock.pendingFees(alice), 100e18);
    }

    // ------------------------------------------------------------------
    // Donations / stranded funds / no admin
    // ------------------------------------------------------------------

    function test_Donations_FeeDistributed_GovStranded() public {
        vm.prank(alice);
        lock.createLock(100e18, 52 weeks);
        // Fee-token donation goes to lockers via sync.
        fee.mint(address(lock), 10e18);
        lock.sync();
        assertEq(lock.pendingFees(alice), 10e18);
        // Gov-token donation is stranded: no sweep exists, locks unaffected.
        gov.mint(address(lock), 999e18);
        assertEq(gov.balanceOf(address(lock)), 100e18 + 999e18);
        vm.warp(T0 + 52 weeks);
        vm.prank(alice);
        lock.withdraw();
        assertEq(gov.balanceOf(address(lock)), 999e18); // still stranded, by design
    }

    function test_NoAdminSurface() public {
        string[8] memory fns = [
            "owner()",
            "pause()",
            "unpause()",
            "setGovToken(address)",
            "setFeeToken(address)",
            "sweep(address)",
            "rescue(address,uint256)",
            "upgradeTo(address)"
        ];
        for (uint256 i = 0; i < fns.length; i++) {
            bytes memory data = abi.encodeWithSignature(fns[i], address(0), uint256(0));
            (bool ok,) = address(lock).call(data);
            assertFalse(ok, fns[i]);
        }
    }

    function test_PlainEthRejected() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(lock).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_VoteWeight_WithdrawAfterVoteEndDoesNotRewriteTally() public {
        // Voter lock must extend past voting end; after the end they may
        // withdraw once expired, but the recorded tally stands.
        vm.prank(alice);
        lock.createLock(100e18, 2 weeks);
        address[] memory tokens = new address[](1);
        tokens[0] = address(gov);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        vm.prank(alice);
        uint256 id = lock.propose(tokens, units, bytes32("v2"));
        vm.prank(alice);
        lock.castVote(id, true);
        vm.warp(T0 + 2 weeks);
        vm.prank(alice);
        lock.withdraw();
        (,,,, uint256 forW,,,,) = lock.getProposal(id);
        assertEq(forW, (uint256(100e18) * 2) / 52);
        assertEq(uint256(lock.proposalState(id)), uint256(NetkoLock.ProposalState.Passed));
    }
}
