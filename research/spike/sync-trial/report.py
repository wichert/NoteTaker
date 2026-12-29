#!/usr/bin/env python3
"""Tables from the sync trial's logs (README.md): report.py LOG.jsonl …"""
import json
import statistics
import sys
from collections import Counter, defaultdict

LIMIT = 1.5  # how long the real recorder check waits


def read(paths):
    for path in paths:
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    try:
                        yield json.loads(line)
                    except json.JSONDecodeError:
                        pass  # the last line, cut off
        except FileNotFoundError:
            print(f"(no {path})")


def spread(values):
    values = sorted(values)
    at = lambda q: values[min(len(values) - 1, int(q * len(values)))]
    return f"{statistics.median(values):7.2f} {at(0.9):7.2f} {values[-1]:7.2f}"


def main(paths):
    events = sorted(read(paths), key=lambda e: e["at"])
    # The iPhone's state over time, to tell what it was like when the Mac looked for it.
    states = [(e["at"], e["locked"]) for e in events if e["platform"] == "ios" and "locked" in e]
    # Only looks while the other device was recording all along can find it.
    changes = [(e["at"], e["device"], e["event"]) for e in events if e["event"] in ("record", "stop", "started")]
    def recording(look):
        on = set()
        for at, device, event in changes:
            if at > look["at"] - look["seconds"]:
                break
            (on.add if event == "record" else on.discard)(device)
        return bool(on - {look["device"]})
    looks = defaultdict(list)
    for e in (e for e in events if e["event"] == "look" and recording(e)):
        locked = None
        if e["platform"] == "mac":
            before = [s for s in states if s[0] <= e["at"]]
            locked = before[-1][1] if before and e["at"] - before[-1][0] < 90 else None
        looks[(e["platform"], {True: "locked", False: "unlocked", None: "-"}[locked])].append(e)
    print("Recorder check\nlooked on  iPhone     looks  found  <=1.5 s   median     90%     max  over")
    for (platform, state), rows in sorted(looks.items()):
        found = [r["seconds"] for r in rows if r["found"]]
        over = Counter(r.get("over", "") for r in rows if r["found"])
        print(f"{platform:9}  {state:9} {len(rows):6} {len(found):6} {sum(s <= LIMIT for s in found):8}  "
              f"{spread(found) if found else '      -       -       -'}  {' / '.join(f'{n} x {o}' for o, n in over.most_common())}")

    # The first look that finds an announcement with a new name: the Mac can't have remembered it (`-Readvertise`).
    cold, seen = [], set()
    for e in (e for e in events if e["event"] == "look" and e["found"]):
        announced = round(e["at"] - e["age"], 1)
        # Not when it was announced during the look: that measures the announcing.
        if (e["device"], announced) not in seen and e["age"] > e["seconds"] + 2:
            cold.append(e["seconds"])
        seen.add((e["device"], announced))
    if cold and sum(e["event"] == "advertising_stopped" for e in events) > 2:
        print(f"first look at a new announcement: {len(cold)}, {sum(s <= LIMIT for s in cold)} within "
              f"{LIMIT} s, median/90%/max {spread(cold)}")

    # Each announcement of the iPhone (`-Readvertise`): was it seen at all, and how soon?
    made = [e["at"] for e in events if e["platform"] == "ios" and e["event"] in ("record", "advertising_stopped")]
    if len(made) > 3:
        until = made[1:] + [max(e["at"] for e in events if e["platform"] == "ios")]
        rows = defaultdict(list)
        for start, end in zip(made, until):
            during = [e for e in events if e["event"] == "look" and e["platform"] == "mac"
                      and start + 2 <= e["at"] - e["seconds"] < end - LIMIT]
            if not during:
                continue
            fresh = [e for e in during if e["found"] and abs(e["at"] - e["age"] - start) < 1.5]
            wifi = any("en0" in e["over"] for e in fresh)
            rows["on the wifi" if wifi else "directly only" if fresh else "never seen"].append((during, fresh))
        print("\nannouncements, by how the Mac saw them (looks begun 2 s after or later)")
        for how, all_ in sorted(rows.items()):
            looks_, quick = sum(len(d) for d, _ in all_), [e["seconds"] for _, f in all_ for e in f]
            print(f"{how:14} {len(all_):4} announcements {looks_:5} looks, {sum(s <= LIMIT for s in quick):4} saw it "
                  f"within {LIMIT} s, {len(quick):4} at all")

    # A record sent while the receiving app wasn't running says nothing about iCloud: leave it out.
    joined, waiting = {}, 0
    for e in events:
        if e["event"] == "cloud":
            joined[e["device"]] = e["at"]
        elif e["event"] == "received" and e["at"] - e["seconds"] < joined.get(e["device"], 0):
            e["event"], waiting = "received_late", waiting + 1
    print("\niCloud                              n   median     90%     max  (seconds)")
    for platform in ("mac", "ios"):
        for event, label in [("sent", "queued to saved"), ("received", "sent there to here"),
                             ("send_now", "asked to send"), ("fetch_now", "asked to fetch")]:
            values = [e["seconds"] for e in events if e["platform"] == platform and e["event"] == event]
            if values:
                print(f"{platform:4} {label:26} {len(values):4} {spread(values)}")
    if waiting:
        print(f"  left out: {waiting} sent before the other app was started")
    failures = defaultdict(int)
    for e in events:
        if e.get("error") or e["event"].endswith("_failed"):
            failures[(e["platform"], e["event"], str(e.get("error"))[:100])] += 1
    for (platform, event, error), n in failures.items():
        print(f"  {n} x {platform} {event}: {error}")

    # Battery per recording off the charger.
    start = None
    for e in (e for e in events if e["platform"] == "ios"):
        if e["event"] == "record":
            start = e
        elif e["event"] == "stop" and start and not e.get("charging") and e["battery"] >= 0:
            hours = (e["at"] - start["at"]) / 3600
            if hours >= 0.25:
                print(f"\nBattery: {100 * (start['battery'] - e['battery']):.0f}% in {hours:.1f} h, "
                      f"{'advertising' if start['advertises'] else 'not advertising'}")
            start = None


main(sys.argv[1:])
