// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {NetkoLock} from "../contracts/NetkoLock.sol";
import {MockGovToken} from "./mocks/MockGovToken.sol";

contract NetkoLockFuzzTest is Test {
    MockGovToken internal gov;
    MockGovToken internal fee;
    NetkoLock internal lock;
    address[3] internal actors;

    uint256 internal constant T0 = 1767623400;

    function setUp() public {
        vm.warp(T0);
        gov = new MockGovToken("Netko", "NETKO");
        fee = new MockGovToken("Netko Share", "NETKO-SHARE");
        lock = new NetkoLock(address(gov), address(fee));
        actors = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];
        for (uint256 i = 0; i < 3; i++) {
            gov.mint(actors[i], 10_000_000e18);
            vm.prank(actors[i]);
            gov.approve(address(lock), type(uint256).max);
        }
    }

    /// @notice Random operation sequences across 3 actors. Invariants after
    ///         every step:
    ///         - fee conservation: balance + claimedTotal == fees sent in
    ///         - solvency: sum(pendingFees) <= fee balance
    ///         - gov conservation: contract gov balance == sum locked amounts
    ///         - totalWeight == sum of weights
    function testFuzz_ConservationAndSolvency(uint256 seed) public {
        uint256 totalFeesSent = 0;
        uint256 rng = seed;
        for (uint256 step = 0; step < 32; step++) {
            rng = uint256(keccak256(abi.encode(rng, step)));
            address actor = actors[rng % 3];
            uint256 op = (rng >> 8) % 7;
            uint256 amt = 1e18 + ((rng >> 16) % 1000) * 1e18;
            uint256 dur = 1 weeks + ((rng >> 32) % 52) * 1 weeks;

            if (op == 0) {
                vm.prank(actor);
                try lock.createLock(amt, dur) {} catch {}
            } else if (op == 1) {
                vm.prank(actor);
                try lock.increaseAmount(amt) {} catch {}
            } else if (op == 2) {
                vm.prank(actor);
                try lock.extendDuration(dur) {} catch {}
            } else if (op == 3) {
                vm.prank(actor);
                try lock.withdraw() {} catch {}
            } else if (op == 4) {
                fee.mint(address(lock), amt);
                totalFeesSent += amt;
            } else if (op == 5) {
                try lock.sync() {} catch {}
            } else {
                vm.prank(actor);
                try lock.claim() {} catch {}
            }
            if (step % 4 == 3) vm.warp(block.timestamp + 1 weeks);

            // Invariants.
            assertEq(fee.balanceOf(address(lock)) + lock.claimedTotal(), totalFeesSent, "fee conservation");
            uint256 pendingSum = 0;
            uint256 lockedSum = 0;
            uint256 weightSum = 0;
            for (uint256 i = 0; i < 3; i++) {
                pendingSum += lock.pendingFees(actors[i]);
                (uint256 a, uint256 w,) = lock.locks(actors[i]);
                lockedSum += a;
                weightSum += w;
            }
            assertLe(pendingSum, fee.balanceOf(address(lock)), "solvency");
            assertEq(gov.balanceOf(address(lock)), lockedSum, "gov conservation");
            assertEq(lock.totalWeight(), weightSum, "weight accounting");
        }
    }

    /// @notice Two lockers, random amounts/durations/fees: claims are
    ///         pro-rata by weight within accumulator dust, and together
    ///         never exceed the fees sent.
    function testFuzz_ProRataFairness(uint256 amtA, uint256 amtB, uint256 durA, uint256 durB, uint256 feeAmt)
        public
    {
        amtA = bound(amtA, 52e18, 1_000_000e18);
        amtB = bound(amtB, 52e18, 1_000_000e18);
        durA = bound(durA, 1, 52) * 1 weeks;
        durB = bound(durB, 1, 52) * 1 weeks;
        feeAmt = bound(feeAmt, 1e15, 1_000_000e18);

        vm.prank(actors[0]);
        lock.createLock(amtA, durA);
        vm.prank(actors[1]);
        lock.createLock(amtB, durB);
        uint256 wA = lock.weightOf(actors[0]);
        uint256 wB = lock.weightOf(actors[1]);

        fee.mint(address(lock), feeAmt);
        lock.sync();

        uint256 pA = lock.pendingFees(actors[0]);
        uint256 pB = lock.pendingFees(actors[1]);
        // Exact pro-rata shares (floor). Accumulator dust per sync is bounded
        // by weight / 1e18 wei (the accPerWeight floor), which is at most
        // 1e-9 of a token even if the whole supply were locked.
        uint256 exactA = (feeAmt * wA) / (wA + wB);
        uint256 exactB = (feeAmt * wB) / (wA + wB);
        assertLe(pA, exactA + 2, "alice overpaid");
        assertGe(pA + wA / 1e18 + 2, exactA, "alice underpaid");
        assertLe(pB, exactB + 2, "bob overpaid");
        assertGe(pB + wB / 1e18 + 2, exactB, "bob underpaid");
        assertLe(pA + pB, feeAmt, "claims exceed fees");
    }

    /// @notice Weight only ever grows via top-up/extend, and equals the
    ///         documented additive formula.
    function testFuzz_WeightAdditive(uint256 amt, uint256 dur, uint256 topUp, uint256 warpWeeks) public {
        amt = bound(amt, 52e18, 1_000_000e18);
        topUp = bound(topUp, 1e18, 1_000_000e18);
        dur = bound(dur, 2, 52) * 1 weeks;
        warpWeeks = bound(warpWeeks, 0, 1);

        vm.prank(actors[0]);
        lock.createLock(amt, dur);
        uint256 w0 = lock.weightOf(actors[0]);
        assertEq(w0, (amt * dur) / 52 weeks);

        vm.warp(T0 + warpWeeks * 1 weeks);
        vm.prank(actors[0]);
        lock.increaseAmount(topUp);
        uint256 remaining = dur - warpWeeks * 1 weeks;
        assertEq(lock.weightOf(actors[0]), w0 + (topUp * remaining) / 52 weeks);
        assertGe(lock.weightOf(actors[0]), w0);
    }

    /// @notice Fees synced across a weight change split each tranche by the
    ///         weights of its own period.
    function testFuzz_TrancheSplitAcrossWeightChange(uint256 fee1, uint256 fee2) public {
        fee1 = bound(fee1, 1e18, 1_000_000e18);
        fee2 = bound(fee2, 1e18, 1_000_000e18);

        vm.prank(actors[0]);
        lock.createLock(100e18, 52 weeks); // weight 100
        vm.prank(actors[1]);
        lock.createLock(100e18, 52 weeks); // weight 100

        fee.mint(address(lock), fee1);
        lock.sync(); // 50/50

        vm.prank(actors[0]);
        lock.increaseAmount(200e18); // alice weight 300, bob 100

        fee.mint(address(lock), fee2);
        lock.sync(); // 75/25

        uint256 expectA = fee1 / 2 + (fee2 * 3) / 4;
        uint256 expectB = fee1 / 2 + fee2 / 4;
        // Dust bound: weight / 1e18 wei per sync (weights here <= 300e18).
        assertApproxEqAbs(lock.pendingFees(actors[0]), expectA, 1000);
        assertApproxEqAbs(lock.pendingFees(actors[1]), expectB, 1000);
    }
}
