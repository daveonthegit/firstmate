#!/usr/bin/env python3
"""Cron-expression helper for bin/fm-procevent-cron.sh; not a user entry point.

Subcommands (all times are whole Unix epoch seconds, evaluated in the host's
local time zone, exactly like a classic crontab):

  validate <expr>
      Exit 0 when <expr> is a supported schedule, 2 with a one-line reason on
      stderr otherwise.

  next <expr> <after> [<count>]
      Print the next <count> (default 1) fire times strictly after <after>,
      one epoch per line.

  due <expr> <last> <now>
      When at least one fire time falls in (<last>, <now>], print
      `due <latest-slot> <missed>`, where <latest-slot> is the newest such
      fire time and <missed> counts the older ones it coalesces. Otherwise
      print `wait <next-slot>`.

Supported syntax: five fields (minute hour day-of-month month day-of-week),
each `*`, a number, a range `a-b`, a step `*/n` or `a-b/n` or `a/n`, or a
comma list of those. Months accept jan-dec and weekdays accept sun-sat; 0 and
7 are both Sunday. The macros @hourly, @daily, @midnight, @weekly, @monthly,
@yearly, and @annually are accepted. As in Vixie cron, when both day fields
are restricted a day matches if EITHER matches. Nothing here parses natural
language.
"""

import sys
import time

MONTHS = ["jan", "feb", "mar", "apr", "may", "jun",
          "jul", "aug", "sep", "oct", "nov", "dec"]
DAYS = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
MACROS = {
    "@hourly": "0 * * * *",
    "@daily": "0 0 * * *",
    "@midnight": "0 0 * * *",
    "@weekly": "0 0 * * 0",
    "@monthly": "0 0 1 * *",
    "@yearly": "0 0 1 1 *",
    "@annually": "0 0 1 1 *",
}
# (low, high, names, name-offset) per field.
FIELDS = [
    (0, 59, None, 0),
    (0, 23, None, 0),
    (1, 31, None, 0),
    (1, 12, MONTHS, 1),
    (0, 7, DAYS, 0),
]
# A minute-by-minute search never needs more than about four years to find a
# match for any valid expression (Feb 29 on a given weekday), so this bound
# only stops an impossible schedule such as `0 0 30 2 *`.
SEARCH_LIMIT_MINUTES = 4 * 366 * 24 * 60
# `due` coalesces at most this many missed slots before giving up counting.
MISSED_COUNT_LIMIT = 1_000_000


class CronError(ValueError):
    pass


def parse_value(token, low, high, names, offset):
    if names is not None and token.lower() in names:
        return names.index(token.lower()) + offset
    if not token.isdigit():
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
            if not step_text.isdigit() or int(step_text) == 0:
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
            start = parse_value(base, low, high, names, offset)
            end = high if "/" in part else start
        values.update(range(start, end + 1, step))
    if index == 4 and 7 in values:
        values.discard(7)
        values.add(0)
    return values, text == "*"


def parse(expr):
    if "\n" in expr or "\r" in expr:
        raise CronError("schedule must be one line")
    text = expr.strip()
    text = MACROS.get(text.lower(), text)
    parts = text.split()
    if len(parts) != 5:
        raise CronError("schedule needs exactly five fields or a supported @macro")
    parsed = [parse_field(part, i) for i, part in enumerate(parts)]
    return parsed


def matches(parsed, tm):
    (minutes, _), (hours, _), (doms, dom_star), (months, _), (dows, dow_star) = parsed
    if tm.tm_min not in minutes or tm.tm_hour not in hours or tm.tm_mon not in months:
        return False
    dom_ok = tm.tm_mday in doms
    dow_ok = ((tm.tm_wday + 1) % 7) in dows
    if dom_star or dow_star:
        return dom_ok and dow_ok
    return dom_ok or dow_ok


def next_after(parsed, after):
    candidate = (after // 60 + 1) * 60
    for _ in range(SEARCH_LIMIT_MINUTES):
        tm = time.localtime(candidate)
        if tm.tm_sec != 0:
            # A zone offset that is not a whole minute; realign to the local minute.
            candidate -= tm.tm_sec
            if candidate <= after:
                candidate += 60
            continue
        if matches(parsed, tm):
            return candidate
        candidate += 60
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
        if command == "validate" and len(args) == 1:
            parsed = parse(args[0])
            next_after(parsed, int(time.time()))
            return 0
        if command == "next" and len(args) in (2, 3):
            parsed = parse(args[0])
            after = need_int(args[1], "after")
            count = need_int(args[2], "count") if len(args) == 3 else 1
            if count < 1 or count > 100:
                raise CronError("count must be 1-100")
            for _ in range(count):
                after = next_after(parsed, after)
                print(after)
            return 0
        if command == "due" and len(args) == 3:
            parsed = parse(args[0])
            last = need_int(args[1], "last")
            now = need_int(args[2], "now")
            slot = next_after(parsed, last)
            if slot > now:
                print(f"wait {slot}")
                return 0
            missed = 0
            while missed < MISSED_COUNT_LIMIT:
                following = next_after(parsed, slot)
                if following > now:
                    break
                slot = following
                missed += 1
            print(f"due {slot} {missed}")
            return 0
    except CronError as exc:
        print(f"invalid schedule: {exc}", file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
