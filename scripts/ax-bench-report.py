#!/usr/bin/env python3
"""Summarize and compare scripts/ax-bench JSON results.

Usage: ax-bench-report.py [--check] RESULT.json...

Results with the same label (e.g. several rounds of one BetterSwiftAX ref) are merged. With more than
one label, prints p50 per label with the change against the first label, and flags probes whose
selected element differs between labels. --check exits 1 when any selection differs.

A change is marked ▲ (slower) or ▼ (faster) only when a Mann-Whitney U test puts it at p < 0.01 and,
with 3+ rounds per label, every round's median moved the same way; otherwise it's shown in
parentheses as noise. Samples within one run share a Messages instance, and instances differ more
than samples do, so the pooled test alone overstates confidence. Use --rounds 3 or more.
"""

import collections
import json
import math
import sys

SIGNIFICANCE = 0.01


def percentile(samples, p):
    if not samples:
        return None
    s = sorted(samples)
    rank = p * (len(s) - 1)
    lo, hi = int(rank), min(int(rank) + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (rank - lo)


def mann_whitney_p(x, y):
    """Two-sided p-value of a Mann-Whitney U test (normal approximation, tie-averaged ranks)."""
    n1, n2 = len(x), len(y)
    if n1 < 5 or n2 < 5:
        return 1.0
    pooled = sorted([(v, 0) for v in x] + [(v, 1) for v in y])
    rank_sum = 0.0
    i = 0
    while i < len(pooled):
        j = i
        while j + 1 < len(pooled) and pooled[j + 1][0] == pooled[i][0]:
            j += 1
        rank = (i + j) / 2 + 1
        rank_sum += rank * sum(1 for k in range(i, j + 1) if pooled[k][1] == 0)
        i = j + 1
    u = rank_sum - n1 * (n1 + 1) / 2
    sd = math.sqrt(n1 * n2 * (n1 + n2 + 1) / 12)
    if sd == 0:
        return 1.0
    return math.erfc(abs(u - n1 * n2 / 2) / sd / math.sqrt(2))


def consistent_across_rounds(base_rounds, rounds, slower):
    """True when every paired round's median moved in the same direction (needs 3+ pairs)."""
    pairs = [(b, r) for b, r in zip(base_rounds, rounds) if b and r]
    if len(pairs) < 3:
        return True
    return all((percentile(r, 0.5) > percentile(b, 0.5)) == slower for b, r in pairs)


def fmt_change(base, stats):
    base_p50, p50 = percentile(base["samples"], 0.5), percentile(stats["samples"], 0.5)
    change = f"{(p50 - base_p50) / base_p50 * 100:+.0f}%"
    slower = p50 > base_p50
    if mann_whitney_p(base["samples"], stats["samples"]) >= SIGNIFICANCE or not consistent_across_rounds(
        base["rounds"], stats["rounds"], slower
    ):
        return f"({change})"
    return f"{change} {'▲' if slower else '▼'}"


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
                    "rounds": [],
                },
            )
            merged["samples"] += probe["samplesMs"]
            merged["rounds"].append(probe["samplesMs"])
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
    width = max(18, *(len(n) for n in names))
    print(f"\n== p50 ms by BetterSwiftAX ref (change vs {base})")
    print(f"{'Probe':<44} " + " ".join(f"{n[:width]:>{width}}" for n in names) + "  Result")
    print("-" * (48 + (width + 1) * len(names) + 30))
    mismatches = []
    totals = {n: 0.0 for n in names}
    for probe in all_probes:
        cells, results = [], []
        base_samples = labels[base].get(probe, {}).get("samples", [])
        base_p50 = percentile(base_samples, 0.5)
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
                cells.append(f"{fmt_ms(p50)} {fmt_change(labels[base][probe], stats)}")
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
    print(f"\n▲/▼: p < {SIGNIFICANCE} (Mann-Whitney U) and the same direction in every round; (±n%): within noise")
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
