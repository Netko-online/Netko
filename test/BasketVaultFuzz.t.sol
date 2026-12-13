// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BasketVaultBase} from "./BasketVaultBase.t.sol";

contract BasketVaultFuzzTest is BasketVaultBase {
    uint256 internal constant TS_2026_START = 1767225600; // 2026-01-01 00:00 UTC
    uint256 internal constant TS_2029_START = 1861920000; // 2029-01-01 00:00 UTC

    /// @notice Mint then immediately redeem at the same clock state: the user
    ///         can never end up with more of any component than they started
    ///         with, and the loss is bounded by the two fees plus dust.
    function testFuzz_RoundtripNeverGains(uint256 shares, uint256 ts) public {
        shares = bound(shares, 2e15, 10_000e18);
        ts = bound(ts, TS_2026_START, TS_2029_START);
        vm.warp(ts);
        uint256[] memory startBal = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) startBal[i] = stocks[i].balanceOf(alice);

        vm.prank(alice);
        (uint256 net,) = vault.mint(shares, alice, 100);
        vm.prank(alice);
        vault.redeem(net, alice, 100);

        uint256[] memory u = _units();
        for (uint256 i = 0; i < 7; i++) {
            uint256 endBal = stocks[i].balanceOf(alice);
            assertLe(endBal, startBal[i], "roundtrip gained components");
            uint256 loss = startBal[i] - endBal;
            // Two fees at the 100 bps cap on `shares`, plus rounding dust.
            uint256 maxLoss = (shares * 2 * u[i]) / 100 / 1e18 + 2;
            assertLe(loss, maxLoss, "roundtrip loss above fees+dust");
        }
        _assertBacking();
    }

    /// @notice Random sequence of mints/redeems by three actors at random
    ///         clock states: backing invariant and share conservation hold
    ///         after every operation.
    function testFuzz_BackingInvariantSequence(uint256 seed) public {
        address[3] memory actors = [alice, bob, feeRecipient];
        uint256 state = seed;
        for (uint256 step = 0; step < 24; step++) {
            state = uint256(keccak256(abi.encode(state, step)));
            address actor = actors[state % 3];
            uint256 ts = TS_2026_START + (state % (TS_2029_START - TS_2026_START));
            vm.warp(ts);
            bool doMint = (state >> 8) % 2 == 0;
            if (doMint && actor != feeRecipient) {
                uint256 shares = bound(state >> 16, 1e15, 1000e18);
                vm.prank(actor);
                vault.mint(shares, actor, 100);
            } else {
                uint256 bal = vault.balanceOf(actor);
                if (bal >= 1e15) {
                    uint256 shares = bound(state >> 16, 1e15, bal);
                    vm.prank(actor);
                    vault.redeem(shares, actor, 100);
                }
            }
            _assertBacking();
            uint256 sum = vault.balanceOf(alice) + vault.balanceOf(bob) + vault.balanceOf(feeRecipient);
            assertEq(sum, vault.totalSupply(), "share conservation");
        }
    }

    /// @notice Fee is always within the hard cap, at any timestamp.
    function testFuzz_FeeNeverExceedsCap(uint256 shares, uint256 ts) public {
        shares = bound(shares, 1e15, 10_000e18);
        ts = bound(ts, TS_2026_START, TS_2029_START + 365 days);
        vm.warp(ts);
        (, uint256 feeShares,, uint256 feeBps) = vault.previewMint(shares);
        assertLe(feeBps, 100);
        assertLe(feeShares, (shares * 100) / 10_000);
        vm.prank(alice);
        (, uint256 actualFee) = vault.mint(shares, alice, 100);
        assertEq(actualFee, feeShares);
    }

    /// @notice Previews exactly match actual mint/redeem movements.
    function testFuzz_PreviewMatchesActual(uint256 shares, uint256 ts) public {
        shares = bound(shares, 2e15, 5000e18);
        ts = bound(ts, TS_2026_START, TS_2029_START);
        vm.warp(ts);

        (uint256[] memory amountsIn, uint256 mintFee, uint256 netShares,) = vault.previewMint(shares);
        uint256[] memory beforeBal = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);
        vm.prank(alice);
        (uint256 net, uint256 fee) = vault.mint(shares, alice, 100);
        assertEq(net, netShares);
        assertEq(fee, mintFee);
        for (uint256 i = 0; i < 7; i++) {
            assertEq(beforeBal[i] - stocks[i].balanceOf(alice), amountsIn[i]);
        }

        (uint256[] memory amountsOut, uint256 redeemFee,) = vault.previewRedeem(net);
        for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);
        vm.prank(alice);
        (uint256[] memory actualOut, uint256 actualFee) = vault.redeem(net, alice, 100);
        assertEq(actualFee, redeemFee);
        for (uint256 i = 0; i < 7; i++) {
            assertEq(actualOut[i], amountsOut[i]);
            assertEq(stocks[i].balanceOf(alice) - beforeBal[i], amountsOut[i]);
        }
        _assertBacking();
    }

    /// @notice ERC-8056 multiplier changes never alter raw mint/redeem
    ///         amounts or break backing.
    function testFuzz_MultiplierInvariance(uint256 shares, uint256 multiplier) public {
        shares = bound(shares, 2e15, 5000e18);
        multiplier = bound(multiplier, 1e15, 100e18); // 0.001x .. 100x
        for (uint256 i = 0; i < 7; i++) stocks[i].setUIMultiplier(multiplier);

        (uint256[] memory amountsIn,,,) = vault.previewMint(shares);
        uint256[] memory u = _units();
        for (uint256 i = 0; i < 7; i++) {
            assertEq(amountsIn[i], _ceilDiv(shares * u[i], 1e18));
        }
        vm.prank(alice);
        (uint256 net,) = vault.mint(shares, alice, 100);
        _assertBacking();

        // Change the multiplier again between mint and redeem.
        for (uint256 i = 0; i < 7; i++) stocks[i].setUIMultiplier(1e18);
        (uint256[] memory amountsOut,,) = vault.previewRedeem(net);
        vm.prank(alice);
        (uint256[] memory actualOut,) = vault.redeem(net, alice, 100);
        for (uint256 i = 0; i < 7; i++) {
            assertEq(actualOut[i], amountsOut[i]);
        }
        _assertBacking();
    }
}
