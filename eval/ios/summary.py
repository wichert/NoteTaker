"""What the iOS measuring mode measured, as the rows of docs/release/base-iphone.md. No dependencies.

usage:
  python3 summary.py measurements.jsonl [--json OUT.json]   # a recording's samples (eval/ios/pull.sh)
  python3 summary.py RECORDING_FOLDER [--json OUT.json]     # the same, in a pulled folder
  python3 summary.py --report REPORT.json                   # a measuring run (eval/ios/measure.sh)

measurements.jsonl (MeasurementProbe.swift) has a line per sample: every 10 s ("tick") and at
each change. A recording finished after a crash has more than one track, each starting with
"start". Per track it reports:
  - the length (wall time) and the audio recorded,
  - battery: % per hour while unplugged (only where the level is known: not in the simulator),
  - thermal: the time in each state (nominal, fair, serious, critical),
  - app state: the time in the background (screen locked or another app in front),
  - memory: the largest footprint sampled, and the peak since launch,
  - backlog: the largest backlog sampled (audio recorded but not yet transcribed),
  - the time in each phase (recording, paused_call, last_words, speakers, ...).
A sample's state counts until the next sample.
"""
import json
import os
import sys


def read_samples(path):
    if os.path.isdir(path):
        path = os.path.join(path, "measurements.jsonl")
    samples = []
    with open(path, encoding="utf-8") as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line:
                continue
            try:
                samples.append(json.loads(line))
            except json.JSONDecodeError:
                print(f"{path}:{n}: not JSON, skipped", file=sys.stderr)
    return samples


def tracks(samples):
    """Split at each "start": a recording finished after a crash is measured again."""
    out = []
    for s in samples:
        if s.get("event") == "start" or not out:
            out.append([])
        out[-1].append(s)
    return out


def durations(track, key):
    """Seconds spent with each value of `key`: a sample's value counts until the next sample."""
    spent = {}
    for a, b in zip(track, track[1:]):
        value = a.get(key)
        if value is None:
            continue
        spent[value] = spent.get(value, 0.0) + max(0.0, b["time"] - a["time"])
    return spent


def battery(track):
    """% per hour while unplugged, from the first to the last level known in an unplugged run."""
    used, hours = 0.0, 0.0
    for a, b in zip(track, track[1:]):
        if a.get("battery_state") != "unplugged" or b.get("battery_state") != "unplugged":
            continue
        if a.get("battery_level") is None or b.get("battery_level") is None:
            continue
        used += (a["battery_level"] - b["battery_level"]) * 100
        hours += (b["time"] - a["time"]) / 3600
    levels = [s["battery_level"] for s in track if s.get("battery_level") is not None]
    return {
        "known": bool(levels),
        "first_pct": round(levels[0] * 100, 1) if levels else None,
        "last_pct": round(levels[-1] * 100, 1) if levels else None,
        "unplugged_h": round(hours, 3),
        "pct_per_hour": round(used / hours, 2) if hours > 0.05 else None,
    }


def summarize(track):
    first, last = track[0], track[-1]
    wall = last["time"] - first["time"]
    recorded = max((s.get("recorded_s") or 0 for s in track), default=0)
    backlogs = [s["backlog_s"] for s in track if s.get("backlog_s") is not None]
    app = durations(track, "app_state")
    return {
        "recording": first.get("recording"),
        "kind": first.get("phase"),
        "outcome": last.get("event") if last.get("event") in ("ready", "failed", "stopped") else None,
        "samples": len(track),
        "wall_s": round(wall, 1),
        "recorded_s": round(recorded, 1),
        "battery": battery(track),
        "thermal_s": {k: round(v, 1) for k, v in durations(track, "thermal").items()},
        "thermal_worst": max((s.get("thermal", "nominal") for s in track),
                             key=["nominal", "fair", "serious", "critical", "unknown"].index),
        "app_state_s": {k: round(v, 1) for k, v in app.items()},
        "background_s": round(app.get("background", 0.0), 1),
        "phases_s": {k: round(v, 1) for k, v in durations(track, "phase").items()},
        "max_footprint_mb": round(max(s.get("footprint_mb", 0) for s in track), 1),
        "peak_footprint_mb": round(max(s.get("peak_footprint_mb", 0) for s in track), 1),
        "max_backlog_s": round(max(backlogs), 1) if backlogs else None,
        "low_power": any(s.get("low_power") for s in track),
        "events": sorted({s["event"] for s in track if s.get("event") not in ("tick",)}),
    }


def minutes(seconds):
    return f"{seconds / 60:.1f} min" if seconds else "0"


def shares(spent):
    total = sum(spent.values()) or 1
    return ", ".join(f"{k} {100 * v / total:.0f}%" for k, v in sorted(spent.items(), key=lambda x: -x[1])) or "-"


def row(s):
    b = s["battery"]
    if not b["known"]:
        bat = "not known (simulator)"
    elif b["pct_per_hour"] is None:
        bat = f"{b['first_pct']}% → {b['last_pct']}% (not unplugged long enough)"
    else:
        bat = f"{b['pct_per_hour']}%/h ({b['first_pct']}% → {b['last_pct']}%)"
    backlog = f"{s['max_backlog_s']} s" if s["max_backlog_s"] is not None else "-"
    return (f"| {s['kind']} | {minutes(s['wall_s'])} | {minutes(s['recorded_s'])} | {bat} | "
            f"{shares(s['thermal_s'])} | {minutes(s['background_s'])} | {s['max_footprint_mb']} MB "
            f"(peak {s['peak_footprint_mb']} MB) | {backlog} | {s['outcome'] or '-'} |")


HEADER = ("| Track | Wall time | Recorded | Battery | Thermal | In the background | Memory | Backlog max | End |\n"
          "|---|---|---|---|---|---|---|---|---|")


def report_summary(path):
    """A measuring run's report: the figures base-iphone.md's result tables take."""
    r = json.load(open(path, encoding="utf-8"))
    d = r.get("device", {})
    where = "simulator (this Mac's numbers, not a phone's)" if d.get("simulator") else "device"
    print(f"{r.get('run')} of {r.get('audio_file')} on {d.get('model')} iOS {d.get('os_version')}, {where}")
    if r.get("error"):
        print(f"  error: {r['error']}")
    if r.get("error_detail"):
        print(f"  in full: {r['error_detail']}")
    if r.get("reference_error"):
        print(f"  no WER, the reference could not be read: {r['reference_error']}")
    if "optimized" in r:
        print("  built " + ("with the optimizer, as a release" if r["optimized"]
                            else "WITHOUT the optimizer: slower than the app people get"))
    else:
        print("  optimizer not known (an older build of the app)")
    units = r.get("compute_units", {})
    print(f"  encoder on {units.get('asr_encoder', '?')}, audio session mode {r.get('audio_session_mode', '-')}")
    if r.get("audio_s"):
        print(f"  audio {r['audio_s'] / 60:.1f} min, {r.get('segments')} segments, {r.get('words')} words, state {r.get('state')}")
    if r.get("model_load_s") is not None:
        print(f"  models loaded in {r['model_load_s']:.1f} s")
    if r.get("run") == "import" and r.get("wall_s"):
        print(f"  import: {r['wall_s']:.1f} s, {r.get('rtfx', 0):.1f}× real time"
              f" (transcription {r.get('transcription_s', 0):.1f} s = {r.get('transcription_rtfx', 0):.1f}×,"
              f" speakers {r.get('speakers_s', 0):.1f} s alongside it, waited {r.get('speaker_wait_s', 0):.1f} s more)")
    if r.get("run") == "live" and r.get("wall_s"):
        # The report's speakers_s runs to the end: the speaker pass, then making audio.m4a.
        after, speakers = r.get("speakers_s", 0), (r.get("stats") or {}).get("speaker_pass_s", 0)
        print(f"  live at {r.get('speed')}×: {r['wall_s']:.1f} s; largest backlog {r.get('max_backlog_s', 0):.1f} s;"
              f" Stop to ready {r.get('stop_to_ready_s', 0):.1f} s (last words {r.get('last_words_s', 0):.1f} s,"
              f" speakers {speakers:.1f} s, audio.m4a and saving {max(0, after - speakers):.1f} s)")
        if r.get("stopped_by_app"):
            print(f"  stopped by the app: {r.get('recording_error', '')}")
    print(f"  memory: peak {r.get('peak_footprint_mb', 0):.0f} MB since launch,"
          f" largest sample {r.get('max_sampled_footprint_mb', 0) or 0:.0f} MB")
    samples = r.get("samples") or []
    if samples:
        s = summarize(samples)
        print(f"  thermal: {shares(s['thermal_s'])}; battery: {row(s).split(' | ')[3]}")


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    if args[0] == "--report":
        report_summary(args[1])
        return
    out = args[args.index("--json") + 1] if "--json" in args else None
    summaries = [summarize(t) for t in tracks(read_samples(args[0])) if len(t) > 0]
    print(HEADER)
    for s in summaries:
        print(row(s))
    if out:
        with open(out, "w", encoding="utf-8") as f:
            json.dump(summaries, f, indent=2, sort_keys=True)


if __name__ == "__main__":
    main()
