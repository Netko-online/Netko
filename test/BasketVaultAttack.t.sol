// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BasketVaultBase} from "./BasketVaultBase.t.sol";
import {BasketVault} from "../contracts/BasketVault.sol";
import {MockStockToken, FeeOnTransferToken, FalseReturnToken, NoReturnToken, ReentrantToken} from "./mocks/MockStockToken.sol";

contract BasketVaultAttackTest is BasketVaultBase {
    function _singleTokenVault(address token) internal returns (BasketVault v) {
        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        v = new BasketVault(tokens, units, feeRecipient, "Attack Basket", "ATK");
    }

    // ------------------------------------------------------------------
    // Reentrancy
    // ------------------------------------------------------------------

    function test_ReentrancyOnMintBlocked() public {
        ReentrantToken evil = new ReentrantToken();
        BasketVault v = _singleTokenVault(address(evil));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(v), type(uint256).max);
        evil.arm(address(v), true); // catch mode: record the block
        vm.prank(alice);
        (uint256 net, uint256 fee) = v.mint(10e18, alice, 100);
        assertTrue(evil.reentryBlocked());
        assertFalse(evil.reentrySucceeded());
        // Outer mint completed correctly and exactly once.
        assertEq(fee, 1e16);
        assertEq(net, 10e18 - 1e16);
        assertEq(v.totalSupply(), 10e18);
        assertEq(evil.balanceOf(address(v)), 10e18);
    }

    function test_ReentrancyOnRedeemBlocked() public {
        ReentrantToken evil = new ReentrantToken();
        BasketVault v = _singleTokenVault(address(evil));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(v), type(uint256).max);
        vm.prank(alice);
        v.mint(10e18, alice, 100);
        evil.arm(address(v), true);
        uint256 bal = v.balanceOf(alice);
        vm.prank(alice);
        (uint256[] memory amountsOut,) = v.redeem(bal, alice, 100);
        assertTrue(evil.reentryBlocked());
        assertFalse(evil.reentrySucceeded());
        assertGt(amountsOut[0], 0);
        assertEq(v.balanceOf(alice), 0);
    }

    function test_ReentrancyPropagatingRevertsWholeMint() public {
        ReentrantToken evil = new ReentrantToken();
        BasketVault v = _singleTokenVault(address(evil));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(v), type(uint256).max);
        evil.arm(address(v), false); // propagate mode
        uint256 aliceBefore = evil.balanceOf(alice);
        // The inner mint hits the reentrancy guard; the revert propagates
        // through the token call, so the vault surfaces TransferFailed.
        // Either way the whole operation reverts atomically.
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.TransferFailed.selector, address(evil)));
        v.mint(10e18, alice, 100);
        // No state changed: no shares, no deposit taken.
        assertEq(v.totalSupply(), 0);
        assertEq(evil.balanceOf(alice), aliceBefore);
        assertEq(evil.balanceOf(address(v)), 0);
    }

    function test_ReentrancyPropagatingRevertsWholeRedeem() public {
        ReentrantToken evil = new ReentrantToken();
        BasketVault v = _singleTokenVault(address(evil));
        evil.mint(alice, 1000e18);
        vm.prank(alice);
        evil.approve(address(v), type(uint256).max);
        vm.prank(alice);
        v.mint(10e18, alice, 100);
        evil.arm(address(v), false);
        uint256 bal = v.balanceOf(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.TransferFailed.selector, address(evil)));
        v.redeem(bal, alice, 100);
        // Shares intact after the failed redeem.
        assertEq(v.balanceOf(alice), bal);
        assertEq(evil.balanceOf(address(v)), 10e18);
    }

    // ------------------------------------------------------------------
    // Non-standard component tokens
    // ------------------------------------------------------------------

    function test_FeeOnTransferComponentRevertsDeposit() public {
        FeeOnTransferToken feeToken = new FeeOnTransferToken();
        BasketVault v = _singleTokenVault(address(feeToken));
        feeToken.mint(alice, 1000e18);
        vm.prank(alice);
        feeToken.approve(address(v), type(uint256).max);
        // Deposit of 10e18 arrives as 9.9e18 -> shortfall revert.
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(BasketVault.DepositShortfall.selector, address(feeToken), 10e18, 99e17)
        );
        v.mint(10e18, alice, 100);
        assertEq(v.totalSupply(), 0);
    }

    function test_FalseReturnComponentReverts() public {
        FalseReturnToken falseToken = new FalseReturnToken();
        BasketVault v = _singleTokenVault(address(falseToken));
        falseToken.mint(alice, 1000e18);
        vm.prank(alice);
        falseToken.approve(address(v), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.TransferFailed.selector, address(falseToken)));
        v.mint(10e18, alice, 100);
    }

    function test_NoReturnComponentWorks() public {
        NoReturnToken noRet = new NoReturnToken();
        BasketVault v = _singleTokenVault(address(noRet));
        noRet.mint(alice, 1000e18);
        vm.prank(alice);
        noRet.approve(address(v), type(uint256).max);
        vm.prank(alice);
        (uint256 net,) = v.mint(10e18, alice, 100);
        assertEq(noRet.balanceOf(address(v)), 10e18);
        vm.prank(alice);
        (uint256[] memory amountsOut,) = v.redeem(net, alice, 100);
        assertGt(amountsOut[0], 0);
        assertEq(v.balanceOf(alice), 0);
    }

    // ------------------------------------------------------------------
    // Insufficient funds / allowance on mint
    // ------------------------------------------------------------------

    function test_MintWithoutAllowanceReverts() public {
        address carol = makeAddr("carol");
        for (uint256 i = 0; i < 7; i++) stocks[i].mint(carol, 1000e18);
        // No approvals given.
        vm.prank(carol);
        vm.expectRevert(); // mock allowance check
        vault.mint(10e18, carol, 100);
        assertEq(vault.totalSupply(), 0);
    }

    function test_MintWithoutBalanceReverts() public {
        address carol = makeAddr("carol");
        for (uint256 i = 0; i < 7; i++) {
            vm.prank(carol);
            stocks[i].approve(address(vault), type(uint256).max);
        }
        vm.prank(carol);
        vm.expectRevert(); // mock balance check
        vault.mint(10e18, carol, 100);
        assertEq(vault.totalSupply(), 0);
    }

    function test_PartialDepositFailureRollsBack() public {
        // Alice has everything except the last component: the whole mint
        // must revert and earlier component pulls must roll back.
        address carol = makeAddr("carol");
        for (uint256 i = 0; i < 6; i++) {
            stocks[i].mint(carol, 1000e18);
            vm.prank(carol);
            stocks[i].approve(address(vault), type(uint256).max);
        }
        vm.prank(carol);
        stocks[6].approve(address(vault), type(uint256).max);
        uint256 nvdaBefore = stocks[0].balanceOf(carol);
        vm.prank(carol);
        vm.expectRevert();
        vault.mint(10e18, carol, 100);
        assertEq(stocks[0].balanceOf(carol), nvdaBefore);
        assertEq(vault.totalSupply(), 0);
        for (uint256 i = 0; i < 7; i++) {
            assertEq(stocks[i].balanceOf(address(vault)), 0);
        }
    }

    // ------------------------------------------------------------------
    // No admin surface
    // ------------------------------------------------------------------

    function test_NoAdminFunctionsExist() public {
        // Common admin selectors must not exist on the vault.
        string[8] memory sigs = [
            "owner()",
            "pause()",
            "unpause()",
            "sweep(address)",
            "withdraw(address,uint256)",
            "setFeeRecipient(address)",
            "setUnits(uint256[])",
            "upgradeTo(address)"
        ];
        for (uint256 i = 0; i < sigs.length; i++) {
            (bool ok,) = address(vault).call(abi.encodeWithSignature(sigs[i], address(0), uint256(0)));
            assertFalse(ok, sigs[i]);
        }
    }

    function test_FeeRecipientHasNoSpecialPower() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        // Fee recipient cannot redeem Alice's shares.
        uint256 aliceBal = vault.balanceOf(alice);
        uint256 feeBal = vault.balanceOf(feeRecipient);
        vm.prank(feeRecipient);
        vm.expectRevert(abi.encodeWithSelector(BasketVault.InsufficientShares.selector, feeBal, aliceBal));
        vault.redeem(aliceBal, feeRecipient, 100);
    }

    function test_PlainEthTransferReverts() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
        assertEq(address(vault).balance, 0);
    }

    function test_RedeemZeroAddressReverts() public {
        vm.prank(alice);
        vault.mint(10e18, alice, 100);
        vm.prank(alice);
        vm.expectRevert(BasketVault.ZeroAddress.selector);
        vault.redeem(1e18, address(0), 100);
    }

    function test_AbsurdMintAmountReverts() public {
        // shares * unit would overflow: checked arithmetic must revert,
        // never wrap into a cheap mint.
        vm.prank(alice);
        vm.expectRevert();
        vault.mint(type(uint256).max / 1e15, alice, 100);
        assertEq(vault.totalSupply(), 0);
    }

    function test_FeeRecipientIsVaultStrandsFeesButBackingHolds() public {
        // Deployer error case: fee shares accrue to the vault itself and
        // can never be redeemed (the vault cannot move its own shares),
        // but backing and user redemption are unaffected.
        address[] memory tokens = new address[](1);
        tokens[0] = address(stocks[0]);
        uint256[] memory units = new uint256[](1);
        units[0] = 1e18;
        // Predict the vault address to pass it as its own fee recipient.
        address predicted = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        BasketVault v = new BasketVault(tokens, units, predicted, "Self Fee", "SELF");
        assertEq(address(v), predicted);
        vm.startPrank(alice);
        stocks[0].approve(address(v), type(uint256).max);
        (uint256 net,) = v.mint(10e18, alice, 100);
        (uint256[] memory amountsOut,) = v.redeem(net, alice, 100);
        vm.stopPrank();
        assertGt(amountsOut[0], 0);
        assertGt(v.balanceOf(address(v)), 0); // stranded fee shares
        assertGe(stocks[0].balanceOf(address(v)), v.totalSupply()); // unit = 1e18
    }
}
