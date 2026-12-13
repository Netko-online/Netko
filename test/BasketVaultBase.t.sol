// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BasketVault} from "../contracts/BasketVault.sol";
import {MockStockToken} from "./mocks/MockStockToken.sol";

/// @notice Shared setup: Magnificent-7 mock basket with the example units
///         from design.md §5 (equal weight, ~$700/share, reference prices
///         2026-12-11, multiplier assumed 1.0).
abstract contract BasketVaultBase is Test {
    BasketVault internal vault;
    MockStockToken[7] internal stocks;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal feeRecipient = makeAddr("feeRecipient");

    // Market-open default: Mon 2026-01-05 09:30 EST.
    uint256 internal constant T_OPEN = 1767623400;
    // Weekend cap-fee time: Sat 2026-01-03 12:00 EST.
    uint256 internal constant T_WEEKEND = 1767459600;
    // Near-bucket time: Mon 2026-01-05 07:30 EST.
    uint256 internal constant T_NEAR = 1767616200;
    // Closed-weekday time: Mon 2026-01-05 18:00 EST.
    uint256 internal constant T_CLOSED = 1767654000;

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

    function _symbols() internal pure returns (string[7] memory s) {
        s = ["NVDA", "AAPL", "MSFT", "AMZN", "GOOGL", "META", "TSLA"];
    }

    function setUp() public virtual {
        vm.warp(T_OPEN);
        string[7] memory syms = _symbols();
        address[] memory tokens = new address[](7);
        for (uint256 i = 0; i < 7; i++) {
            stocks[i] = new MockStockToken(syms[i], syms[i]);
            tokens[i] = address(stocks[i]);
        }
        vault = new BasketVault(tokens, _units(), feeRecipient, "Netko Share", "NETKO-SHARE");
        _fund(alice);
        _fund(bob);
    }

    function _fund(address user) internal {
        for (uint256 i = 0; i < 7; i++) {
            stocks[i].mint(user, 100_000e18);
            vm.prank(user);
            stocks[i].approve(address(vault), type(uint256).max);
        }
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    /// @notice Asserts the backing invariant for every component.
    function _assertBacking() internal view {
        uint256 supply = vault.totalSupply();
        uint256[] memory u = _units();
        for (uint256 i = 0; i < 7; i++) {
            uint256 required = (supply * u[i]) / 1e18;
            assertGe(stocks[i].balanceOf(address(vault)), required, "backing shortfall");
        }
    }
}
