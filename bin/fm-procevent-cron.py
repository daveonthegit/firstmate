#!/usr/bin/env python3
"""Cron-expression helper for bin/fm-procevent-cron.sh; not a user entry point.

Subcommands (all times are whole Unix epoch seconds, evaluated in the host's
local time zone, exactly like a classic crontab):

  next <expr> <after>
      Validate the expression and print the next fire time strictly after <after>.

  due <expr> <last> <now>
      When at least one fire time falls in (<last>, <now>], print
      `due <latest-slot> <missed>`, where <latest-slot> is the newest such
      fire time and <missed> counts the older ones it coalesces. Otherwise
      print `wait <next-slot>`.

Supported syntax: five fields (minute hour day-of-month month day-of-week),
each `*`, a number, a range `a-b`, a step `*/n` or `a-b/n`, or a
comma list of those. Months accept jan-dec and weekdays accept sun-sat; 0 and
7 are both Sunday. As in Vixie cron, a leading wildcard in either day field
requires both day fields to match. Otherwise either day field may match.
"""

from bisect import bisect_left
from calendar import timegm
from datetime import date
import sys
import time

MONTHS = ["jan", "feb", "mar", "apr", "may", "jun",
          "jul", "aug", "sep", "oct", "nov", "dec"]
DAYS = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
# (low, high, names, name-offset) per field.
FIELDS = [
    (0, 59, None, 0),
    (0, 23, None, 0),
    (1, 31, None, 0),
    (1, 12, MONTHS, 1),
    (0, 7, DAYS, 0),
]
DAY_SECONDS = 86400
EPOCH_ORDINAL = date(1970, 1, 1).toordinal()
SEARCH_DAYS = 146098


class CronError(ValueError):
    pass


def parse_value(token, low, high, names, offset):
    if names is not None and token.lower() in names:
        return names.index(token.lower()) + offset
    if not (token.isascii() and token.isdecimal()):
        raise CronError(f"not a number or name: {token!r}")
    value = int(token)
    if value < low or value > high:
        raise CronError(f"{value} is outside {low}-{high}")
    return value


def parse_field(text, index):
    low, high, names, offset = FIELDS[index]
    values = set()
    for part in text.split(","):
        if part == "":
            raise CronError("empty list element")
        step = 1
        if "/" in part:
            base, step_text = part.split("/", 1)
            if not (step_text.isascii() and step_text.isdecimal()) or int(step_text) == 0:
                raise CronError(f"bad step: {part!r}")
            step = int(step_text)
        else:
            base = part
        if base == "*":
            start, end = low, high
        elif "-" in base:
            a, b = base.split("-", 1)
            start = parse_value(a, low, high, names, offset)
            end = parse_value(b, low, high, names, offset)
            if start > end:
                raise CronError(f"descending range: {base!r}")
        else:
            if "/" in part:
                raise CronError(f"a step needs a wildcard or range: {part!r}")
            start = end = parse_value(base, low, high, names, offset)
        values.update(range(start, end + 1, step))
    if index == 4 and 7 in values:
        values.discard(7)
        values.add(0)
    return values, text.startswith("*")


def parse(expr):
    if "\n" in expr or "\r" in expr:
        raise CronError("schedule must be one line")
    parts = expr.split()
    if len(parts) != 5:
        raise CronError("schedule needs exactly five fields")
    return [parse_field(part, i) for i, part in enumerate(parts)]


def day_matches(parsed, day):
    _, _, (doms, dom_star), (months, _), (dows, dow_star) = parsed
    if day.month not in months:
        return False
    dom_ok = day.day in doms
    dow_ok = ((day.weekday() + 1) % 7) in dows
    return dom_ok and dow_ok if dom_star or dow_star else dom_ok or dow_ok


def utc_offset(epoch):
    return timegm(time.localtime(epoch)) - epoch


def offset_segments(start, end):
    offset = utc_offset(start)
    if offset != utc_offset(end - 1):
        low, high = start, end - 1
        while low + 1 < high:
            middle = (low + high) // 2
            if utc_offset(middle) == offset:
                low = middle
            else:
                high = middle
        yield start, high, offset
        start = high
        offset = utc_offset(start)
    yield start, end, offset


def slot_ranges(parsed, start, end):
    (minutes, _), (hours, _), *_ = parsed
    slots = sorted(hour * 3600 + minute * 60 for hour in hours for minute in minutes)
    while start < end:
        boundary = min(end, (start // DAY_SECONDS + 1) * DAY_SECONDS)
        for first, stop, offset in offset_segments(start, boundary):
            local_end = stop + offset
            local = first + offset
            while local < local_end:
                day_number = local // DAY_SECONDS
                midnight = day_number * DAY_SECONDS
                local_stop = min(local_end, midnight + DAY_SECONDS)
                if day_matches(parsed, date.fromordinal(day_number + EPOCH_ORDINAL)):
                    left = bisect_left(slots, local - midnight)
                    right = bisect_left(slots, local_stop - midnight)
                    if left < right:
                        base = midnight - offset
                        yield base + slots[left], base + slots[right - 1], right - left
                local = local_stop
        start = boundary


def next_after(parsed, after):
    start = after + 1
    for first, _, _ in slot_ranges(parsed, start, start + SEARCH_DAYS * DAY_SECONDS):
        return first
    raise CronError("schedule never fires")


def need_int(text, label):
    try:
        return int(text)
    except ValueError:
        raise CronError(f"{label} must be whole epoch seconds: {text!r}") from None


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    command, args = argv[1], argv[2:]
    try:
        if command == "next" and len(args) == 2:
            parsed = parse(args[0])
            after = need_int(args[1], "after")
            print(next_after(parsed, after))
            return 0
        if command == "due" and len(args) == 3:
            parsed = parse(args[0])
            last = need_int(args[1], "last")
            now = need_int(args[2], "now")
            count = 0
            for _, latest, size in slot_ranges(parsed, last + 1, now + 1):
                count += size
            if count:
                print(f"due {latest} {count - 1}")
            else:
                print(f"wait {next_after(parsed, last)}")
            return 0
    except (ValueError, OverflowError, OSError) as exc:
        print(f"invalid schedule: {exc}", file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
