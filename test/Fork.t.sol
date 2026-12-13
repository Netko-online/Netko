// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BasketVault} from "../contracts/BasketVault.sol";
import {NetkoLock} from "../contracts/NetkoLock.sol";
import {MockGovToken} from "./mocks/MockGovToken.sol";

interface IStockToken {
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
    function uiMultiplier() external view returns (uint256);
}

/// @notice Fork tests against the canonical Robinhood Chain (4663) stock
///         tokens. These prove the real tokens behave as the design assumes:
///         plain ERC-20, 18 decimals, readable ERC-8056 uiMultiplier, and a
///         full vault mint/redeem + fee flow using the real tokens.
///
///         Opt-in: set NETKO_FORK_RPC to a Robinhood Chain RPC endpoint.
///         Without it every test here skips, so the default suite stays
///         green offline. Skipped is NOT passed; see TEST-REPORT.md for the
///         recorded fork run.
///
///           NETKO_FORK_RPC=https://rpc.mainnet.chain.robinhood.com \
///             forge test --match-contract ForkTest -vv
contract ForkTest is Test {
    // Canonical stock tokens (design.md §1). Impostors exist; only these.
    address[7] internal canonical = [
        0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC, // NVDA
        0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9, // AAPL
        0xe93237C50D904957Cf27E7B1133b510C669c2e74, // MSFT
        0x12f190a9F9d7D37a250758b26824B97CE941bF54, // AMZN
        0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3, // GOOGL
        0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35, // META
        0x322F0929c4625eD5bAd873c95208D54E1c003b2d // TSLA
    ];
    string[7] internal symbols = ["NVDA", "AAPL", "MSFT", "AMZN", "GOOGL", "META", "TSLA"];

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    uint256 internal constant T_OPEN = 1767623400; // Mon 2026-01-05 09:30 EST

    function setUp() public {
        string memory rpc = vm.envOr("NETKO_FORK_RPC", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true, "NETKO_FORK_RPC not set: fork tests not run");
        }
        vm.createSelectFork(rpc);
        assertEq(block.chainid, 4663, "fork must be Robinhood Chain mainnet");
    }

    function _units() internal pure returns (uint256[] memory u) {
        u = new uint256[](7);
        u[0] = 785916378497327872; // NVDA
        u[1] = 293427230046948352; // AAPL
        u[2] = 225769308920145376; // MSFT
        u[3] = 391389432485322880; // AMZN
        u[4] = 371940787026705344; // GOOGL
        u[5] = 146077099493112448; // META
        u[6] = 287141790616206304; // TSLA
    }

    function testFork_CanonicalTokens_Behavior() public {
        for (uint256 i = 0; i < 7; i++) {
            IStockToken t = IStockToken(canonical[i]);
            assertGt(canonical[i].code.length, 0, "no code at canonical address");
            assertEq(t.symbol(), symbols[i]);
            assertEq(t.decimals(), 18);
            assertGt(t.totalSupply(), 0);
            uint256 mult = t.uiMultiplier();
            assertGt(mult, 0, "uiMultiplier must be readable and positive");
            emit log_named_string("symbol", symbols[i]);
            emit log_named_uint("  totalSupply", t.totalSupply());
            emit log_named_uint("  uiMultiplier", mult);
        }
    }

    function testFork_RealTokenTransferAndAllowance() public {
        IStockToken nvda = IStockToken(canonical[0]);
        deal(canonical[0], alice, 100e18);
        assertEq(nvda.balanceOf(alice), 100e18);

        vm.prank(alice);
        assertTrue(nvda.transfer(bob, 40e18));
        assertEq(nvda.balanceOf(alice), 60e18);
        assertEq(nvda.balanceOf(bob), 40e18);

        vm.prank(bob);
        nvda.approve(alice, 15e18);
        assertEq(nvda.allowance(bob, alice), 15e18);
        vm.prank(alice);
        assertTrue(nvda.transferFrom(bob, alice, 15e18));
        assertEq(nvda.balanceOf(alice), 75e18);

        // Over-balance transfer reverts (plain ERC-20 behavior).
        vm.prank(alice);
        vm.expectRevert();
        nvda.transfer(bob, 1000e18);
    }

    /// @notice Full documented deploy sequence on the fork, then mint/redeem
    ///         with the real canonical tokens and fee claim by a locker.
    function testFork_FullFlow_RealTokens() public {
        vm.warp(T_OPEN); // market open: 10 bps fee
        MockGovToken gov = new MockGovToken("Netko", "NETKO");

        address[] memory tokens = new address[](7);
        for (uint256 i = 0; i < 7; i++) tokens[i] = canonical[i];

        // Deploy sequence: predict vault, deploy lock, deploy vault, assert.
        uint64 nonce = vm.getNonce(address(this));
        address predictedVault = vm.computeCreateAddress(address(this), nonce + 1);
        NetkoLock netkoLock = new NetkoLock(address(gov), predictedVault);
        BasketVault vault =
            new BasketVault(tokens, _units(), address(netkoLock), "Netko Share", "NETKO-SHARE");
        assertEq(address(vault), predictedVault);
        assertEq(vault.feeRecipient(), address(netkoLock));
        assertEq(netkoLock.feeToken(), address(vault));

        // Bootstrap lock before first mint.
        gov.mint(alice, 1000e18);
        vm.startPrank(alice);
        gov.approve(address(netkoLock), type(uint256).max);
        netkoLock.createLock(1000e18, 52 weeks);
        vm.stopPrank();

        // Bob holds the real basket and mints 10 shares.
        for (uint256 i = 0; i < 7; i++) {
            deal(canonical[i], bob, 1000e18);
            vm.prank(bob);
            IStockToken(canonical[i]).approve(address(vault), type(uint256).max);
        }
        uint256[] memory units = _units();
        vm.prank(bob);
        (uint256 net, uint256 feeShares) = vault.mint(10e18, bob, 100);
        assertEq(feeShares, 0.01e18); // 10 bps of 10 shares
        assertEq(net, 9.99e18);
        for (uint256 i = 0; i < 7; i++) {
            uint256 expectedPull = (10e18 * units[i] + 1e18 - 1) / 1e18; // ceil
            assertEq(IStockToken(canonical[i]).balanceOf(address(vault)), expectedPull);
            assertEq(IStockToken(canonical[i]).balanceOf(bob), 1000e18 - expectedPull);
            // Backing invariant on real balances.
            assertGe(
                IStockToken(canonical[i]).balanceOf(address(vault)),
                (vault.totalSupply() * units[i]) / 1e18
            );
        }
        assertEq(vault.balanceOf(address(netkoLock)), 0.01e18);

        // Locker syncs and claims the fee shares.
        netkoLock.sync();
        assertEq(netkoLock.pendingFees(alice), 0.01e18);
        vm.prank(alice);
        assertEq(netkoLock.claim(), 0.01e18);
        assertEq(vault.balanceOf(alice), 0.01e18);

        // Bob redeems all net shares; components come back (minus 10 bps).
        vm.prank(bob);
        (uint256[] memory amountsOut, uint256 redeemFee) = vault.redeem(9.99e18, bob, 100);
        assertEq(redeemFee, (uint256(9.99e18) * 10) / 10_000);
        uint256 netRedeemed = 9.99e18 - redeemFee;
        for (uint256 i = 0; i < 7; i++) {
            assertEq(amountsOut[i], (netRedeemed * units[i]) / 1e18);
            assertGe(
                IStockToken(canonical[i]).balanceOf(address(vault)),
                (vault.totalSupply() * units[i]) / 1e18,
                "backing after redeem"
            );
        }
    }

    /// @notice Raw mint amounts are multiplier-invariant on the real tokens:
    ///         NVDA/AAPL multipliers are not exactly 1.0 (dividends folded
    ///         in), yet the vault pulls exactly ceil(shares * unit / 1e18)
    ///         raw tokens. (If every multiplier happens to be 1.0 at fork
    ///         time this still passes; the logged values show the state.)
    function testFork_MultiplierDoesNotAffectRawAmounts() public {
        vm.warp(T_OPEN);
        address[] memory tokens = new address[](7);
        for (uint256 i = 0; i < 7; i++) {
            tokens[i] = canonical[i];
            emit log_named_uint(string.concat(symbols[i], " uiMultiplier"), IStockToken(canonical[i]).uiMultiplier());
        }
        BasketVault vault =
            new BasketVault(tokens, _units(), makeAddr("feeRecipient"), "Netko Share", "NETKO-SHARE");
        for (uint256 i = 0; i < 7; i++) {
            deal(canonical[i], bob, 1000e18);
            vm.prank(bob);
            IStockToken(canonical[i]).approve(address(vault), type(uint256).max);
        }
        uint256[] memory units = _units();
        vm.prank(bob);
        vault.mint(1e18, bob, 100);
        for (uint256 i = 0; i < 7; i++) {
            assertEq(IStockToken(canonical[i]).balanceOf(address(vault)), units[i]);
        }
    }
}
