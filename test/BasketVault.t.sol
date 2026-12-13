// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BasketVaultBase} from "./BasketVaultBase.t.sol";
import {BasketVault} from "../contracts/BasketVault.sol";
import {MockStockToken} from "./mocks/MockStockToken.sol";

contract BasketVaultFlowTest is BasketVaultBase {
    // ------------------------------------------------------------------
    // Construction
    // ------------------------------------------------------------------

    function test_ConstructorStoresBasket() public view {
        assertEq(vault.name(), "Netko Share");
        assertEq(vault.symbol(), "NETKO-SHARE");
        assertEq(vault.decimals(), 18);
        assertEq(vault.feeRecipient(), feeRecipient);
        assertEq(vault.basketLength(), 7);
        (address[] memory tokens, uint256[] memory units) = vault.getBasket();
        uint256[] memory expected = _units();
        for (uint256 i = 0; i < 7; i++) {
            assertEq(tokens[i], address(stocks[i]));
            assertEq(units[i], expected[i]);
        }
        assertEq(vault.totalSupply(), 0);
    }

    function test_ConstructorRejectsLengthMismatch() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(stocks[0]);
        tokens[1] = address(stocks[1]);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        vm.expectRevert(BasketVault.LengthMismatch.selector);
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsEmptyBasket() public {
        address[] memory tokens = new address[](0);
        uint256[] memory units = new uint256[](0);
        vm.expectRevert(BasketVault.EmptyBasket.selector);
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsTooManyComponents() public {
        address[] memory tokens = new address[](17);
        uint256[] memory units = new uint256[](17);
        for (uint256 i = 0; i < 17; i++) {
            tokens[i] = address(uint160(0x1000 + i));
            units[i] = 1e18;
        }
        vm.expectRevert(BasketVault.TooManyComponents.selector);
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsZeroToken() public {
        address[] memory tokens = new address[](1);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsZeroUnit() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(stocks[0]);
        uint256[] memory units = new uint256[](1);
        vm.expectRevert(BasketVault.ZeroUnit.selector);
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsDuplicateToken() public {
        address[] memory tokens = new address[](2);
        tokens[0] = address(stocks[0]);
        tokens[1] = address(stocks[0]);
        uint256[] memory units = new uint256[](2);
        units[0] = 1e18;
        units[1] = 1e18;
        vm.expectRevert(abi.encodeWithSelector(BasketVault.DuplicateToken.selector, address(stocks[0])));
        new BasketVault(tokens, units, feeRecipient, "X", "X");
    }

    function test_ConstructorRejectsZeroFeeRecipient() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(stocks[0]);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        new BasketVault(tokens, units, address(0), "X", "X");
    }

    function test_SingleComponentBasketWorks() public {
        address[] memory tokens = new address[](1);
        tokens[0] = address(stocks[0]);
        uint256[] memory units = new uint256[](1);
        units[0] = 2e18;
        BasketVault single = new BasketVault(tokens, units, feeRecipient, "Single", "SGL");
        vm.startPrank(alice);
        stocks[0].approve(address(single), type(uint256).max);
        (uint256 net, uint256 fee) = single.mint(10e18, alice, 100);
        vm.stopPrank();
        assertEq(fee, 1e16); // 10 bps at open
        assertEq(net, 10e18 - 1e16);
        assertEq(stocks[0].balanceOf(address(single)), 20e18);
    }

    // ------------------------------------------------------------------
    // Mint
    // ------------------------------------------------------------------

    function test_MintAtOpenExactAmounts() public {
        uint256[] memory u = _units();
        uint256[] memory beforeBal = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);

        vm.prank(alice);
        (uint256 net, uint256 fee) = vault.mint(10e18, alice, 100);

        assertEq(fee, 1e16); // 10 shares * 10 bps
        assertEq(net, 9990000000000000000);
        assertEq(vault.balanceOf(alice), net);
        assertEq(vault.balanceOf(feeRecipient), fee);
        assertEq(vault.totalSupply(), 10e18);
        for (uint256 i = 0; i < 7; i++) {
            uint256 expectedDeposit = _ceilDiv(10e18 * u[i], 1e18);
            assertEq(beforeBal[i] - stocks[i].balanceOf(alice), expectedDeposit);
            assertEq(stocks[i].balanceOf(address(vault)), expectedDeposit);
        }
        // Hardcoded spot check (NVDA deposit for 10 shares).
        assertEq(stocks[0].balanceOf(address(vault)), 7859163784973278720);
        _assertBacking();
    }

    function test_MintEmitsEvents() public {
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Transfer(address(0), alice, 9990000000000000000);
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Transfer(address(0), feeRecipient, 1e16);
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Mint(alice, alice, 10e18, 1e16, 10);
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
    }

    function test_MintFeeFollowsClock() public {
        // Near bucket: 25 bps.
        vm.warp(T_NEAR);
        vm.prank(alice);
        (, uint256 feeNear) = vault.mint(10e18, alice, 100);
        assertEq(feeNear, 25e15); // 10 * 25 / 10000 = 0.025 share

        // Closed weekday: 50 bps.
        vm.warp(T_CLOSED);
        vm.prank(alice);
        (, uint256 feeClosed) = vault.mint(10e18, alice, 100);
        assertEq(feeClosed, 5e16);

        // Weekend: 100 bps cap.
        vm.warp(T_WEEKEND);
        vm.prank(alice);
        (, uint256 feeCap) = vault.mint(10e18, alice, 100);
        assertEq(feeCap, 1e17);
        _assertBacking();
    }

    function test_MintToAnotherAddress() public {
        vm.prank(alice);
        (uint256 net,) = vault.mint(10e18, bob, 100);
        assertEq(vault.balanceOf(bob), net);
        assertEq(vault.balanceOf(alice), 0);
    }

    function test_MintMaxFeeProtection() public {
        vm.warp(T_WEEKEND); // fee = 100 bps
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.FeeAboveMax.selector, 100, 50));
        vault.mint(10e18, alice, 50);
        // Exactly at the max succeeds.
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
    }

    function test_MintBelowMinSharesReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.BelowMinShares.selector, 1e15 - 1));
        vault.mint(1e15 - 1, alice, 100);
    }

    function test_MintExactlyMinShares() public {
        vm.prank(alice);
        (uint256 net, uint256 fee) = vault.mint(1e15, alice, 100);
        // fee = floor(1e15 * 10 / 10000) = 1e12
        assertEq(fee, 1e12);
        assertEq(net, 1e15 - 1e12);
        // NVDA deposit = ceil(1e15 * unit / 1e18), hardcoded:
        assertEq(stocks[0].balanceOf(address(vault)), 785916378497328);
        _assertBacking();
    }

    function test_MintZeroAddressReverts() public {
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.mint(10e18, address(0), 100);
    }

    // ------------------------------------------------------------------
    // Redeem
    // ------------------------------------------------------------------

    function test_RedeemAtOpenExactAmounts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        // Alice holds 9.99 shares; redeem all of them.
        uint256 sharesIn = vault.balanceOf(alice);
        uint256[] memory beforeBal = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);

        vm.prank(alice);
        (uint256[] memory amountsOut, uint256 fee) = vault.redeem(sharesIn, alice, 100);

        uint256 expectedFee = (sharesIn * 10) / 10_000;
        assertEq(fee, expectedFee);
        assertEq(vault.balanceOf(alice), 0);
        assertEq(vault.balanceOf(feeRecipient), 1e16 + expectedFee);
        assertEq(vault.totalSupply(), 1e16 + expectedFee);
        uint256[] memory u = _units();
        uint256 net = sharesIn - expectedFee;
        for (uint256 i = 0; i < 7; i++) {
            uint256 expected = (net * u[i]) / 1e18;
            assertEq(amountsOut[i], expected);
            assertEq(stocks[i].balanceOf(alice) - beforeBal[i], expected);
        }
        _assertBacking();
    }

    function test_RedeemHardcodedPayout() public {
        // Mint 10 at open (net 9.99), then redeem exactly 9.99 shares:
        // fee = floor(9.99e18 * 10 / 10000) = 9.99e15, net = 9.98001e18.
        // NVDA payout hardcoded from independent computation.
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        (uint256[] memory amountsOut, uint256 fee) = vault.redeem(9990000000000000000, alice, 100);
        assertEq(fee, 9990000000000000);
        uint256 net = 9990000000000000000 - 9990000000000000;
        assertEq(amountsOut[0], (net * 785916378497327872) / 1e18);
    }

    function test_RedeemEmitsEvents() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        uint256 sharesIn = vault.balanceOf(alice);
        uint256 fee = (sharesIn * 10) / 10_000;
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Transfer(alice, address(0), sharesIn - fee);
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Transfer(alice, feeRecipient, fee);
        vm.expectEmit(true, true, false, true, address(vault));
        emit BasketVault.Redeem(alice, alice, sharesIn, fee, 10);
        vm.prank(alice);
        vault.redeem(sharesIn, alice, 100);
    }

    function test_RedeemFeeFollowsClock() public {
        vm.prank(alice);
        vault.mint(100e18, alice, 100);
        vm.warp(T_WEEKEND);
        vm.prank(alice);
        (, uint256 fee) = vault.redeem(10e18, alice, 100);
        assertEq(fee, 1e17); // 100 bps
        _assertBacking();
    }

    function test_RedeemMaxFeeProtection() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.warp(T_CLOSED); // 50 bps
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.FeeAboveMax.selector, 50, 25));
        vault.redeem(1e18, alice, 25);
    }

    function test_RedeemBelowMinSharesReverts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.BelowMinShares.selector, 1e15 - 1));
        vault.redeem(1e15 - 1, alice, 100);
    }

    function test_RedeemMoreThanBalanceReverts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        uint256 bal = vault.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InsufficientShares.selector, bal, bal + 1));
        vault.redeem(bal + 1, alice, 100);
    }

    function test_RedeemToAnotherAddress() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        uint256 bobNvdaBefore = stocks[0].balanceOf(bob);
        vm.prank(alice);
        (uint256[] memory amountsOut,) = vault.redeem(5e18, bob, 100);
        assertEq(stocks[0].balanceOf(bob) - bobNvdaBefore, amountsOut[0]);
    }

    function test_FeeRecipientCanRedeemFeeShares() public {
        vm.prank(alice);
        vault.mint(100e18, alice, 100);
        uint256 feeShares = vault.balanceOf(feeRecipient);
        assertEq(feeShares, 1e17); // 100 shares * 10 bps = 0.1 share
        vm.prank(feeRecipient);
        (uint256[] memory amountsOut,) = vault.redeem(feeShares, feeRecipient, 100);
        assertGt(amountsOut[0], 0);
        _assertBacking();
    }

    function test_RoundtripAtOpenLosesOnlyFeesAndDust() public {
        uint256[] memory startBal = new uint256[](7);
        for (uint256 i = 0; i < 7; i++) startBal[i] = stocks[i].balanceOf(alice);
        vm.prank(alice);
        (uint256 net,) = vault.mint(10e18, alice, 100);
        vm.prank(alice);
        vault.redeem(net, alice, 100);
        // User never gains components; loss is two fees (~0.2% total) + dust.
        uint256[] memory u = _units();
        for (uint256 i = 0; i < 7; i++) {
            uint256 endBal = stocks[i].balanceOf(alice);
            assertLe(endBal, startBal[i]);
            uint256 loss = startBal[i] - endBal;
            // Loss bounded by 0.2% of the 10-share deposit (two 10 bps
            // fees) plus 2 wei dust.
            assertLe(loss, (10 * u[i]) / 500 + 2);
        }
        _assertBacking();
    }

    // ------------------------------------------------------------------
    // Previews and clock views
    // ------------------------------------------------------------------

    function test_PreviewMintMatchesActual() public {
        uint256[4] memory times = [T_OPEN, T_NEAR, T_CLOSED, T_WEEKEND];
        for (uint256 t = 0; t < 4; t++) {
            vm.warp(times[t]);
            (uint256[] memory amountsIn, uint256 feeShares, uint256 netShares, uint256 feeBps) =
                vault.previewMint(7e18);
            uint256[] memory beforeBal = new uint256[](7);
            for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);
            vm.prank(alice);
            (uint256 net, uint256 fee) = vault.mint(7e18, alice, 100);
            assertEq(fee, feeShares);
            assertEq(net, netShares);
            assertEq(vault.currentFeeBps(), feeBps);
            for (uint256 i = 0; i < 7; i++) {
                assertEq(beforeBal[i] - stocks[i].balanceOf(alice), amountsIn[i]);
            }
        }
    }

    function test_PreviewRedeemMatchesActual() public {
        vm.prank(alice);
        vault.mint(100e18, alice, 100);
        uint256[4] memory times = [T_OPEN, T_NEAR, T_CLOSED, T_WEEKEND];
        for (uint256 t = 0; t < 4; t++) {
            vm.warp(times[t]);
            (uint256[] memory amountsOut, uint256 feeShares, uint256 feeBps) = vault.previewRedeem(7e18);
            uint256[] memory beforeBal = new uint256[](7);
            for (uint256 i = 0; i < 7; i++) beforeBal[i] = stocks[i].balanceOf(alice);
            vm.prank(alice);
            (uint256[] memory actualOut, uint256 fee) = vault.redeem(7e18, alice, 100);
            assertEq(fee, feeShares);
            assertEq(vault.currentFeeBps(), feeBps);
            for (uint256 i = 0; i < 7; i++) {
                assertEq(actualOut[i], amountsOut[i]);
                assertEq(stocks[i].balanceOf(alice) - beforeBal[i], amountsOut[i]);
            }
        }
        _assertBacking();
    }

    function test_ClockViews() public {
        vm.warp(T_OPEN);
        assertEq(vault.currentFeeBps(), 10);
        assertTrue(vault.isMarketOpen());
        vm.warp(T_WEEKEND);
        assertEq(vault.currentFeeBps(), 100);
        assertFalse(vault.isMarketOpen());
    }

    // ------------------------------------------------------------------
    // ERC-8056 multiplier invariance
    // ------------------------------------------------------------------

    function test_MultiplierChangeDoesNotAffectRawAccounting() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        uint256 vaultNvda = stocks[0].balanceOf(address(vault));
        uint256 uiBefore = stocks[0].balanceOfUI(address(vault));

        // 2-for-1 split: multiplier doubles, raw balance unchanged.
        stocks[0].setUIMultiplier(2e18);
        assertEq(stocks[0].balanceOf(address(vault)), vaultNvda);
        assertEq(stocks[0].balanceOfUI(address(vault)), uiBefore * 2);

        // Redeem pays the same raw amount as it would have before the split.
        (uint256[] memory previewOut,,) = vault.previewRedeem(5e18);
        vm.prank(alice);
        (uint256[] memory amountsOut,) = vault.redeem(5e18, alice, 100);
        assertEq(amountsOut[0], previewOut[0]);
        uint256 net = 5e18 - (5e18 * 10) / 10_000;
        assertEq(amountsOut[0], (net * 785916378497327872) / 1e18);
        _assertBacking();
    }

    function test_MultiplierDecreaseKeepsBacking() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        // Reverse split / dividend adjustment down: multiplier halves.
        for (uint256 i = 0; i < 7; i++) stocks[i].setUIMultiplier(5e17);
        _assertBacking();
        uint256 bal = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(bal, alice, 100);
        _assertBacking();
    }

    // ------------------------------------------------------------------
    // Donations / surplus
    // ------------------------------------------------------------------

    function test_DonationBecomesSurplusAndDoesNotBreakRedeem() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        // Bob donates components directly to the vault.
        vm.startPrank(bob);
        for (uint256 i = 0; i < 7; i++) stocks[i].transfer(address(vault), 5e18);
        vm.stopPrank();
        _assertBacking();
        uint256 bal = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem(bal, alice, 100);
        _assertBacking();
        // Surplus (donation + dust) remains; only fee shares are outstanding.
        assertGt(stocks[0].balanceOf(address(vault)), 5e18);
    }

    // ------------------------------------------------------------------
    // ERC-20 share behavior
    // ------------------------------------------------------------------

    function test_ShareTransfer() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        assertTrue(vault.transfer(bob, 3e18));
        assertEq(vault.balanceOf(bob), 3e18);
        // Bob can redeem transferred shares.
        vm.prank(bob);
        vault.redeem(3e18, bob, 100);
        _assertBacking();
    }

    function test_ShareTransferInsufficientBalanceReverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InsufficientShares.selector, 0, 1));
        vault.transfer(bob, 1);
    }

    function test_ShareTransferZeroAddressReverts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.transfer(address(0), 1e18);
    }

    function test_ShareApproveAndTransferFrom() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        assertTrue(vault.approve(bob, 4e18));
        assertEq(vault.allowance(alice, bob), 4e18);
        vm.prank(bob);
        assertTrue(vault.transferFrom(alice, bob, 4e18));
        assertEq(vault.allowance(alice, bob), 0);
        assertEq(vault.balanceOf(bob), 4e18);
    }

    function test_ShareTransferFromMaxAllowanceNotDecremented() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        vault.approve(bob, type(uint256).max);
        vm.prank(bob);
        vault.transferFrom(alice, bob, 1e18);
        assertEq(vault.allowance(alice, bob), type(uint256).max);
    }

    function test_ShareTransferFromInsufficientAllowanceReverts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(bob);
        vm.expectRevert(BasketVault.InsufficientAllowance.selector);
        vault.transferFrom(alice, bob, 1e18);
    }

    function test_ShareApproveZeroAddressReverts() public {
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.approve(address(0), 1e18);
    }
}
