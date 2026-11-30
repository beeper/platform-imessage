#!/usr/bin/env python3
"""Summarize and compare scripts/ax-bench JSON results.

Usage: ax-bench-report.py [--check] RESULT.json...

Results with the same label (e.g. several rounds of one BetterSwiftAX ref) are merged. With more than
one label, prints p50 per label with the change against the first label, and flags probes whose
selected element differs between labels. --check exits 1 when any selection differs.
"""

import collections
import json
import sys


def percentile(samples, p):
    if not samples:
        return None
    s = sorted(samples)
    rank = p * (len(s) - 1)
    lo, hi = int(rank), min(int(rank) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (rank - lo)


def fmt_ms(value):
    return "-" if value is None else f"{value:.2f}"


def load(paths):
    # label -> probe name -> merged stats; dicts keep first-seen order
    labels = collections.OrderedDict()
    for path in paths:
        with open(path) as f:
            run = json.load(f)
        label = run["meta"].get("label") or path
        probes = labels.setdefault(label, collections.OrderedDict())
        for probe in run["probes"]:
            merged = probes.setdefault(
                probe["name"],
                {
                    "samples": [],
                    "failures": 0,
                    "fingerprints": collections.Counter(),
                    "error": None,
                    "stable": True,
                    "sameElement": True,
                },
            )
            merged["samples"] += probe["samplesMs"]
            merged["failures"] += probe["failures"]
            merged["fingerprints"].update(probe["fingerprints"])
            merged["error"] = merged["error"] or probe.get("error")
            merged["stable"] = merged["stable"] and probe["stable"]
            merged["sameElement"] = merged["sameElement"] and probe.get("sameElement", True)
    return labels


def result_of(stats):
    if stats["fingerprints"]:
        return stats["fingerprints"].most_common(1)[0][0]
    return f"error: {stats['error']}" if stats["error"] else "-"


def flags(stats):
    out = []
    if len(stats["fingerprints"]) > 1 or not stats["stable"]:
        out.append("unstable")
    if not stats["sameElement"]:
        out.append("new element each call")
    if stats["failures"]:
        out.append(f"{stats['failures']} failed")
    return f"  [{', '.join(out)}]" if out else ""


def single(label, probes):
    print(f"\n== {label}")
    print(f"{'Probe':<44} {'p50 ms':>9} {'p90 ms':>9} {'min':>8} {'max':>8} {'n':>5}  Result")
    print("-" * 118)
    for name, s in probes.items():
        print(
            f"{name:<44} {fmt_ms(percentile(s['samples'], 0.5)):>9} {fmt_ms(percentile(s['samples'], 0.9)):>9} "
            f"{fmt_ms(min(s['samples'], default=None)):>8} {fmt_ms(max(s['samples'], default=None)):>8} "
            f"{len(s['samples']):>5}  {result_of(s)}{flags(s)}"
        )


def compare(labels):
    names = list(labels)
    base = names[0]
    all_probes = list(collections.OrderedDict.fromkeys(p for probes in labels.values() for p in probes))
    width = max(14, *(len(n) for n in names))
    print(f"\n== p50 ms by BetterSwiftAX ref (change vs {base})")
    print(f"{'Probe':<44} " + " ".join(f"{n[:width]:>{width}}" for n in names) + "  Result")
    print("-" * (48 + (width + 1) * len(names) + 30))
    mismatches = []
    totals = {n: 0.0 for n in names}
    for probe in all_probes:
        cells, results = [], []
        base_p50 = percentile(labels[base].get(probe, {}).get("samples", []), 0.5)
        for n in names:
            stats = labels[n].get(probe)
            if not stats:
                cells.append("-")
                continue
            p50 = percentile(stats["samples"], 0.5)
            totals[n] += p50 or 0
            results.append((n, result_of(stats), flags(stats)))
            if n == base or not base_p50 or p50 is None:
                cells.append(fmt_ms(p50))
            else:
                cells.append(f"{fmt_ms(p50)} {(p50 - base_p50) / base_p50 * 100:+.0f}%")
        distinct = {r for _, r, _ in results}
        if len(distinct) > 1:
            mismatches.append(probe)
            summary = "≠ " + " | ".join(f"{n}: {r}" for n, r, _ in results)
        else:
            summary = (results[0][1] if results else "-") + "".join(f for _, _, f in results[:1])
        print(f"{probe:<44} " + " ".join(f"{c:>{width}}" for c in cells) + f"  {summary}")
    total_cells = [fmt_ms(totals[base])] + [
        f"{fmt_ms(totals[n])} {(totals[n] - totals[base]) / totals[base] * 100:+.0f}%" if totals[base] else fmt_ms(totals[n])
        for n in names[1:]
    ]
    print("-" * (48 + (width + 1) * len(names) + 30))
    print(f"{'sum of p50':<44} " + " ".join(f"{c:>{width}}" for c in total_cells))
    if mismatches:
        print(f"\n⚠️  selection differs between refs for: {', '.join(mismatches)}")
    else:
        print("\n✓ every probe selected the same element across refs")
    return mismatches


def main(argv):
    check = "--check" in argv
    paths = [a for a in argv if a != "--check"]
    if not paths:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    labels = load(paths)
    for label, probes in labels.items():
        single(label, probes)
    if len(labels) > 1:
        mismatches = compare(labels)
        if check and mismatches:
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
