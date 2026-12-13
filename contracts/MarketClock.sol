// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title MarketClock
/// @notice Pure NYSE market-hours clock. A deterministic function of
///         block.timestamp: no oracle, no keeper, no admin.
///
/// @dev Fee schedule (basis points), pricing how stale the underlying stock
///      prices are:
///        market open                                            10 bps
///        trading day, within 2h before open / after close       25 bps
///        trading day, other closed hours                        50 bps
///        weekend or holiday                                    100 bps (cap)
///
///      NYSE regular hours are 09:30-16:00 ET, Mon-Fri, excluding holidays;
///      early-close days end at 13:00 ET. Holidays and early closes are a
///      hardcoded table for 2026-2028 from the official NYSE Group calendar
///      (announced 2025-12-23), including observed holidays. Outside that
///      range the clock fails safe: closed, at the cap fee. Unscheduled
///      closures are not modeled.
///
///      ET offset follows US DST rules: EDT (UTC-4) from the second Sunday of
///      March 07:00 UTC to the first Sunday of November 06:00 UTC, EST (UTC-5)
///      otherwise.
library MarketClock {
    uint256 internal constant MAX_FEE_BPS = 100;
    uint256 internal constant FEE_OPEN_BPS = 10;
    uint256 internal constant FEE_NEAR_BPS = 25;
    uint256 internal constant FEE_CLOSED_WEEKDAY_BPS = 50;

    uint256 internal constant OPEN_MINUTE = 570; // 09:30 ET
    uint256 internal constant CLOSE_MINUTE = 960; // 16:00 ET
    uint256 internal constant EARLY_CLOSE_MINUTE = 780; // 13:00 ET
    uint256 internal constant NEAR_WINDOW_MINUTES = 120;

    uint256 internal constant TABLE_FIRST_YEAR = 2026;
    uint256 internal constant TABLE_LAST_YEAR = 2028;

    /// @notice Fee in basis points at `ts`. Always one of 10/25/50/100.
    function feeBpsAt(uint256 ts) internal pure returns (uint256) {
        (uint256 year, uint256 month, uint256 day, uint256 weekday, uint256 minute, bool inRange) = _etParts(ts);
        if (!inRange) return MAX_FEE_BPS;
        // Weekend (0 = Sunday, 6 = Saturday) or holiday: cap fee all day.
        if (weekday == 0 || weekday == 6 || _isHoliday(year, month, day)) {
            return MAX_FEE_BPS;
        }
        uint256 closeMinute = _isEarlyClose(year, month, day) ? EARLY_CLOSE_MINUTE : CLOSE_MINUTE;
        if (minute >= OPEN_MINUTE && minute < closeMinute) return FEE_OPEN_BPS;
        if (minute >= OPEN_MINUTE - NEAR_WINDOW_MINUTES && minute < OPEN_MINUTE) return FEE_NEAR_BPS;
        if (minute >= closeMinute && minute < closeMinute + NEAR_WINDOW_MINUTES) return FEE_NEAR_BPS;
        return FEE_CLOSED_WEEKDAY_BPS;
    }

    /// @notice True iff the NYSE regular session is open at `ts`.
    /// @dev Defined via the fee so the two can never disagree.
    function isOpenAt(uint256 ts) internal pure returns (bool) {
        return feeBpsAt(ts) == FEE_OPEN_BPS;
    }

    // ------------------------------------------------------------------
    // Eastern Time conversion
    // ------------------------------------------------------------------

    /// @dev Converts a Unix timestamp to ET civil parts.
    ///      weekday: 0 = Sunday .. 6 = Saturday. minute: minute of ET day.
    ///      inRange is false when the ET year is outside the holiday table.
    function _etParts(uint256 ts)
        internal
        pure
        returns (uint256 year, uint256 month, uint256 day, uint256 weekday, uint256 minute, bool inRange)
    {
        if (ts < 5 hours) {
            // Before 1970-01-01 05:00 UTC; ET conversion would underflow.
            return (0, 0, 0, 0, 0, false);
        }
        uint256 offsetHours = _isEDT(ts) ? 4 : 5;
        uint256 et = ts - offsetHours * 1 hours;
        uint256 etDays = et / 1 days;
        minute = (et % 1 days) / 1 minutes;
        weekday = (etDays + 4) % 7; // 1970-01-01 was a Thursday
        (year, month, day) = _civilFromDays(etDays);
        inRange = year >= TABLE_FIRST_YEAR && year <= TABLE_LAST_YEAR;
    }

    /// @dev US daylight saving: EDT from the second Sunday of March 07:00 UTC
    ///      (02:00 EST) to the first Sunday of November 06:00 UTC (02:00 EDT).
    ///      Evaluated against the UTC year of `ts`; correct at year boundaries
    ///      because January and December are always EST.
    function _isEDT(uint256 ts) internal pure returns (bool) {
        (uint256 utcYear,,) = _civilFromDays(ts / 1 days);
        uint256 dstStart = _nthSundayTimestamp(utcYear, 3, 2) + 7 hours;
        uint256 dstEnd = _nthSundayTimestamp(utcYear, 11, 1) + 6 hours;
        return ts >= dstStart && ts < dstEnd;
    }

    /// @dev Timestamp of 00:00 UTC on the n-th Sunday of `month` in `year`.
    function _nthSundayTimestamp(uint256 year, uint256 month, uint256 n) internal pure returns (uint256) {
        uint256 firstDay = _daysFromCivil(year, month, 1);
        uint256 firstWeekday = (firstDay + 4) % 7; // 0 = Sunday
        uint256 firstSunday = firstDay + ((7 - firstWeekday) % 7);
        return (firstSunday + (n - 1) * 7) * 1 days;
    }

    /// @dev Days since 1970-01-01 for a Gregorian civil date (Hinnant).
    function _daysFromCivil(uint256 y, uint256 m, uint256 d) internal pure returns (uint256) {
        y -= m <= 2 ? 1 : 0;
        uint256 era = y / 400;
        uint256 yoe = y - era * 400; // [0, 399]
        uint256 mp = m > 2 ? m - 3 : m + 9; // Mar=0 .. Feb=11
        uint256 doy = (153 * mp + 2) / 5 + d - 1;
        uint256 doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
        return era * 146097 + doe - 719468;
    }

    /// @dev Gregorian civil date for days since 1970-01-01 (Hinnant).
    function _civilFromDays(uint256 z) internal pure returns (uint256 year, uint256 month, uint256 day) {
        z += 719468;
        uint256 era = z / 146097;
        uint256 doe = z - era * 146097; // [0, 146096]
        uint256 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
        uint256 y = yoe + era * 400;
        uint256 doy = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
        uint256 mp = (5 * doy + 2) / 153; // Mar=0 .. Feb=11
        day = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
        month = mp < 10 ? mp + 3 : mp - 9; // [1, 12]
        year = y + (month <= 2 ? 1 : 0);
    }

    // ------------------------------------------------------------------
    // NYSE holiday / early-close table, 2026-2028
    // Source: NYSE Group holiday and early closings calendar (2025-12-23).
    // ------------------------------------------------------------------

    function _isHoliday(uint256 year, uint256 month, uint256 day) internal pure returns (bool) {
        uint256 md = month * 100 + day;
        if (year == 2026) {
            // Jan 1, Jan 19, Feb 16, Apr 3 (Good Fri), May 25, Jun 19,
            // Jul 3 (Independence observed), Sep 7, Nov 26, Dec 25
            return md == 101 || md == 119 || md == 216 || md == 403 || md == 525 || md == 619 || md == 703
                || md == 907 || md == 1126 || md == 1225;
        }
        if (year == 2027) {
            // Jan 1, Jan 18, Feb 15, Mar 26 (Good Fri), May 31,
            // Jun 18 (Juneteenth observed), Jul 5 (Independence observed),
            // Sep 6, Nov 25, Dec 24 (Christmas observed)
            return md == 101 || md == 118 || md == 215 || md == 326 || md == 531 || md == 618 || md == 705
                || md == 906 || md == 1125 || md == 1224;
        }
        if (year == 2028) {
            // No New Year observance (Jan 1 is a Saturday).
            // Jan 17, Feb 21, Apr 14 (Good Fri), May 29, Jun 19, Jul 4,
            // Sep 4, Nov 23, Dec 25
            return md == 117 || md == 221 || md == 414 || md == 529 || md == 619 || md == 704 || md == 904
                || md == 1123 || md == 1225;
        }
        return false;
    }

    function _isEarlyClose(uint256 year, uint256 month, uint256 day) internal pure returns (bool) {
        uint256 md = month * 100 + day;
        if (year == 2026) return md == 1127 || md == 1224; // day after Thanksgiving, Christmas Eve
        if (year == 2027) return md == 1126; // day after Thanksgiving
        if (year == 2028) return md == 703 || md == 1124; // day before Independence Day, day after Thanksgiving
        return false;
    }
}
