// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {MarketClock} from "../contracts/MarketClock.sol";

/// @notice Exposes the internal library for direct vector testing.
contract MarketClockHarness {
    function feeBpsAt(uint256 ts) external pure returns (uint256) {
        return MarketClock.feeBpsAt(ts);
    }

    function isOpenAt(uint256 ts) external pure returns (bool) {
        return MarketClock.isOpenAt(ts);
    }
}

/// @notice Boundary vectors for the NYSE clock. Every timestamp below was
///         generated independently with Python zoneinfo (America/New_York)
///         from the official NYSE 2026-2028 holiday/early-close calendar,
///         not derived from the Solidity implementation.
contract MarketClockTest is Test {
    MarketClockHarness internal clock;

    uint256 internal constant OPEN_FEE = 10;
    uint256 internal constant NEAR_FEE = 25;
    uint256 internal constant CLOSED_FEE = 50;
    uint256 internal constant CAP_FEE = 100;

    function setUp() public {
        clock = new MarketClockHarness();
    }

    function _check(uint256 ts, uint256 expectedFee) internal view {
        assertEq(clock.feeBpsAt(ts), expectedFee);
        assertEq(clock.isOpenAt(ts), expectedFee == OPEN_FEE);
    }

    // ------------------------------------------------------------------
    // Bell boundaries, winter (EST) and summer (EDT)
    // ------------------------------------------------------------------

    function test_BellBoundariesWinter() public view {
        _check(1767623399, NEAR_FEE); // Mon 2026-01-05 09:29:59 EST
        _check(1767623400, OPEN_FEE); // Mon 2026-01-05 09:30:00 EST
        _check(1767646799, OPEN_FEE); // Mon 2026-01-05 15:59:59 EST
        _check(1767646800, NEAR_FEE); // Mon 2026-01-05 16:00:00 EST
    }

    function test_BellBoundariesSummer() public view {
        _check(1781530200, OPEN_FEE); // Mon 2026-06-15 09:30 EDT
        _check(1781530199, NEAR_FEE); // Mon 2026-06-15 09:29:59 EDT
        _check(1781553599, OPEN_FEE); // Mon 2026-06-15 15:59:59 EDT
        _check(1781553600, NEAR_FEE); // Mon 2026-06-15 16:00 EDT
    }

    function test_NearBucketBoundaries() public view {
        _check(1767616199, CLOSED_FEE); // Mon 2026-01-05 07:29:59 EST
        _check(1767616200, NEAR_FEE); // Mon 2026-01-05 07:30:00 EST
        _check(1767653999, NEAR_FEE); // Mon 2026-01-05 17:59:59 EST
        _check(1767654000, CLOSED_FEE); // Mon 2026-01-05 18:00:00 EST
    }

    // ------------------------------------------------------------------
    // Weekend fee steps: Friday evening -> Monday morning
    // ------------------------------------------------------------------

    function test_WeekendSteps() public view {
        _check(1767387600, NEAR_FEE); // Fri 2026-01-02 16:00 EST (close)
        _check(1767394800, CLOSED_FEE); // Fri 2026-01-02 18:00 EST
        _check(1767416400, CAP_FEE); // Sat 2026-01-03 00:00 EST
        _check(1767459600, CAP_FEE); // Sat 2026-01-03 12:00 EST
        _check(1767546000, CAP_FEE); // Sun 2026-01-04 12:00 EST
        _check(1767600000, CLOSED_FEE); // Mon 2026-01-05 03:00 EST
        _check(1767616200, NEAR_FEE); // Mon 2026-01-05 07:30 EST
        _check(1767623400, OPEN_FEE); // Mon 2026-01-05 09:30 EST
    }

    // ------------------------------------------------------------------
    // Every 2026 holiday at noon ET: closed at cap fee
    // ------------------------------------------------------------------

    function test_Holidays2026() public view {
        _check(1767286800, CAP_FEE); // Thu 2026-01-01 New Year's Day
        _check(1768842000, CAP_FEE); // Mon 2026-01-19 MLK Day
        _check(1771261200, CAP_FEE); // Mon 2026-02-16 Washington's Birthday
        _check(1775232000, CAP_FEE); // Fri 2026-04-03 Good Friday
        _check(1779724800, CAP_FEE); // Mon 2026-05-25 Memorial Day
        _check(1781884800, CAP_FEE); // Fri 2026-06-19 Juneteenth
        _check(1783094400, CAP_FEE); // Fri 2026-07-03 Independence Day observed
        _check(1788796800, CAP_FEE); // Mon 2026-09-07 Labor Day
        _check(1795712400, CAP_FEE); // Thu 2026-11-26 Thanksgiving
        _check(1798218000, CAP_FEE); // Fri 2026-12-25 Christmas
    }

    function test_HolidayEveAndAfter() public view {
        // Day before Independence Day observed is a normal full trading day.
        _check(1783008000, OPEN_FEE); // Thu 2026-07-02 12:00 EDT
        _check(1783022399, OPEN_FEE); // Thu 2026-07-02 15:59:59 EDT
        // Monday after Christmas is a normal trading day.
        _check(1798477200, OPEN_FEE); // Mon 2026-12-28 12:00 EST
        // New Year's Eve 2026 is a normal full trading day (no early close).
        _check(1798736400, OPEN_FEE); // Thu 2026-12-31 12:00 EST
        _check(1798750799, OPEN_FEE); // Thu 2026-12-31 15:59:59 EST
    }

    // ------------------------------------------------------------------
    // Early closes 2026
    // ------------------------------------------------------------------

    function test_EarlyCloseThanksgiving2026() public view {
        _check(1795626000, OPEN_FEE); // Wed 2026-11-25 12:00 EST (normal day)
        _check(1795802399, OPEN_FEE); // Fri 2026-11-27 12:59:59 EST
        _check(1795802400, NEAR_FEE); // Fri 2026-11-27 13:00:00 EST (early close)
        _check(1795809599, NEAR_FEE); // Fri 2026-11-27 14:59:59 EST
        _check(1795809600, CLOSED_FEE); // Fri 2026-11-27 15:00:00 EST
    }

    function test_EarlyCloseChristmasEve2026() public view {
        _check(1798135199, OPEN_FEE); // Thu 2026-12-24 12:59:59 EST
        _check(1798135200, NEAR_FEE); // Thu 2026-12-24 13:00:00 EST (early close)
    }

    // ------------------------------------------------------------------
    // DST transitions 2026
    // ------------------------------------------------------------------

    function test_DstSpringForward2026() public view {
        // Friday before: open bell is 14:30 UTC (EST).
        _check(1772807400, OPEN_FEE); // Fri 2026-03-06 09:30 EST
        _check(1772807399, NEAR_FEE); // Fri 2026-03-06 09:29:59 EST
        // DST begins Sun 2026-03-08. Monday open bell is 13:30 UTC (EDT).
        _check(1773062999, NEAR_FEE); // Mon 2026-03-09 09:29:59 EDT
        _check(1773063000, OPEN_FEE); // Mon 2026-03-09 09:30:00 EDT
    }

    function test_DstFallBack2026() public view {
        // Friday before: open bell is 13:30 UTC (EDT).
        _check(1793367000, OPEN_FEE); // Fri 2026-10-30 09:30 EDT
        _check(1793366999, NEAR_FEE); // Fri 2026-10-30 09:29:59 EDT
        // DST ends Sun 2026-11-01. Monday open bell is 14:30 UTC (EST).
        _check(1793629799, NEAR_FEE); // Mon 2026-11-02 09:29:59 EST
        _check(1793629800, OPEN_FEE); // Mon 2026-11-02 09:30:00 EST
    }

    // ------------------------------------------------------------------
    // Observed holidays and early closes, 2027-2028
    // ------------------------------------------------------------------

    function test_ObservedHolidays2027() public view {
        _check(1813334400, CAP_FEE); // Fri 2027-06-18 Juneteenth observed
        _check(1814803200, CAP_FEE); // Mon 2027-07-05 Independence Day observed
        _check(1829667600, CAP_FEE); // Fri 2027-12-24 Christmas observed
    }

    function test_NoNewYearObservance2028() public view {
        // Jan 1, 2028 is a Saturday: NYSE observes no holiday, so
        // Fri 2027-12-31 and Mon 2028-01-03 are normal trading days.
        _check(1830272400, OPEN_FEE); // Fri 2027-12-31 12:00 EST
        _check(1830531600, OPEN_FEE); // Mon 2028-01-03 12:00 EST
    }

    function test_EarlyClose2028() public view {
        _check(1846256399, OPEN_FEE); // Mon 2028-07-03 12:59:59 EDT
        _check(1846256400, NEAR_FEE); // Mon 2028-07-03 13:00:00 EDT (early close)
        _check(1846339200, CAP_FEE); // Tue 2028-07-04 Independence Day
    }

    // ------------------------------------------------------------------
    // Fail-safe outside the table range
    // ------------------------------------------------------------------

    function test_OutOfRangeFailsSafe() public view {
        _check(0, CAP_FEE);
        _check(3600, CAP_FEE);
        _check(1767225600, CAP_FEE); // 2026-01-01 00:00 UTC = 2025-12-31 19:00 EST
        _check(1893456000, CAP_FEE); // 2030-01-01 00:00 UTC
        // Plain weekday outside the table: Wed 2029-06-13 08:00 EDT must
        // still be cap fee (no calendar to verify against).
        _check(1876046400, CAP_FEE);
    }

    // ------------------------------------------------------------------
    // Fuzz: fee is always a schedule value, open iff lowest fee
    // ------------------------------------------------------------------

    function testFuzz_FeeAlwaysInSchedule(uint256 ts) public view {
        ts = bound(ts, 1767225600, 1893456000); // 2026-01-01 .. 2030-01-01 UTC
        uint256 fee = clock.feeBpsAt(ts);
        assertTrue(fee == 10 || fee == 25 || fee == 50 || fee == 100);
        assertEq(clock.isOpenAt(ts), fee == 10);
    }

    /// @notice Exhaustive sweep: noon ET on every day of 2026. Open (10 bps)
    ///         iff Monday-Friday and not an NYSE holiday; cap fee (100 bps)
    ///         on every weekend day and holiday. The holiday list here is
    ///         day-of-year, written independently of the contract's table.
    function test_NoonSweepEveryDay2026() public view {
        // 2026 NYSE holidays by day-of-year (2026 is not a leap year).
        uint256[10] memory holidays = [uint256(1), 19, 47, 93, 145, 170, 184, 250, 330, 359];
        uint256 epochDay2026 = 20454; // 2026-01-01
        // DST 2026: EDT from Mar 8 07:00 UTC to Nov 1 06:00 UTC.
        uint256 dstStart = 1772953200;
        uint256 dstEnd = 1793512800;
        for (uint256 doy = 1; doy <= 365; doy++) {
            uint256 day = epochDay2026 + doy - 1;
            uint256 weekday = (day + 4) % 7; // 0 = Sunday; epoch day 0 = Thursday
            // Noon ET in UTC: +17h under EST, +16h under EDT. Decide by
            // checking the EST candidate against the DST window (noon is
            // never inside the 2am transition hour, so this is exact).
            uint256 noonEst = day * 86400 + 17 * 3600;
            uint256 noon = (noonEst >= dstStart && noonEst < dstEnd) ? noonEst - 3600 : noonEst;
            bool isHoliday = false;
            for (uint256 h = 0; h < holidays.length; h++) {
                if (holidays[h] == doy) isHoliday = true;
            }
            bool expectOpen = weekday >= 1 && weekday <= 5 && !isHoliday;
            uint256 fee = clock.feeBpsAt(noon);
            if (expectOpen) {
                assertEq(fee, OPEN_FEE);
            } else {
                assertEq(fee, CAP_FEE);
            }
        }
    }
}
