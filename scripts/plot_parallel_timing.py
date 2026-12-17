#!/usr/bin/env python3
"""Plot the results of scripts/parallel_timing.sh.

Usage: ./scripts/plot_parallel_timing.py [RESULT_DIR ...] [--out DIR] [--format pdf,png]

RESULT_DIR is the $OUT of parallel_timing.sh (default: tests/suite_result/parallel_timing_concrat). Besides its
timing.csv, the per-run logs in RESULT_DIR/logs are read for the solver statistics that timing.csv lacks
(eval, iterate, the work-list statistics with order bits, postsolver time).
Several result directories are merged, e.g. a later run that adds configurations to an earlier one. A configuration
that an earlier directory already has (e.g. the baseline, run again as an anchor) is kept apart as
<config>#<directory name>, so that the later run can be checked against the earlier one; the baseline of the charts
is that of the first directory.
The merged table is written as timing_extended.csv next to the plots, in tests/suite_result/plots/<FIRST_RESULT_DIR name> (default):
  wall-time        median solve wall time per input and configuration, with the range over the rounds
  speedup          speedup of each configuration over the sequential baseline td_worklist_fifo@1
  scaling          speedup of each parallel solver with d domains over itself with 1 domain
  parallelism      CPU time / wall time of the runs with several domains
  rhs              right-hand side evaluations relative to the baseline, and solve time per rhs relative to it
  order-bits       order bits (information in the work-list decisions) of the work-list configurations
Requires matplotlib and pandas; the style is that of scripts/plot_results.py.
"""

import argparse
import math
import re
import sys
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from matplotlib.lines import Line2D

sys.path.insert(0, str(Path(__file__).resolve().parent))
import plot_results as pr  # noqa: E402  (style, colors, footnote and save helpers)

ROOT = pr.ROOT
BASELINE = "td_worklist_fifo@1"

# Colors mark the solver family, marker fill the number of domains (hollow: 1 domain, filled: several), so that the
# domain count does not depend on color. The baseline is neutral: it is the reference every chart is read against;
# a rerun of it (from a later result directory) is a hollow neutral diamond.
# Three families at most, the categorical slots 1-3, which are validated for all pairs (see plot_results.py).
NEUTRAL = "#6f6e69"
FAMILIES = [  # (solver name pattern, color), in plot order
    (r"td_worklist_parallel_(?!lateinfl_)", pr.ROLE_COLORS[0]),  # blue: parallel work list, early infl
    (r"td_worklist_parallel_lateinfl_", pr.ROLE_COLORS[2]),  # aqua: parallel work list, late infl
    (r"td_parallel_base$", pr.ROLE_COLORS[1]),  # orange: Kocal et al.
]


def parse_config(config):
    """solver@domains, optionally #label for a configuration that an earlier result directory already has."""
    name, _, label = config.partition("#")
    solver, d = name.split("@")
    return solver, int(d), label


def family(solver):
    for i, (pattern, _) in enumerate(FAMILIES):
        if re.match(pattern, solver):
            return i
    return -1


def family_color(solver):
    f = family(solver)
    return FAMILIES[f][1] if f >= 0 else NEUTRAL


def config_label(config):
    solver, d, label = parse_config(config)
    name = {"td_parallel_base": "parallel_base (Kocal et al.)"}.get(solver)
    if name is None:
        m = re.match(r"td_worklist_(parallel_)?(lateinfl_)?(.*)", solver)
        if m and m.group(1):
            name = f"worklist_parallel {m.group(3)}, {'late' if m.group(2) else 'early'} infl"
        elif m:
            name = f"worklist {m.group(3)} (sequential)"
        else:
            name = solver
    return f"{name} @{d}" + (f" (rerun: {label})" if label else "")


def marker_style(config, size=6):
    solver, d, label = parse_config(config)
    color = family_color(solver)
    is_base = f"{solver}@{d}" == BASELINE
    marker = "D" if is_base else ("o" if solver.startswith("td_worklist") else "s")
    filled = (d > 1 or is_base) and not label
    return dict(marker=marker, markersize=size, markeredgewidth=1.5, markeredgecolor=color,
                markerfacecolor=color if filled else pr.SURFACE, color=color, linestyle="none")


LOG_PATTERNS = {
    "solver work": re.compile(r"solver work: eval = (\d+), iterate = (\d+), rhs = (\d+)"),
    "work list": re.compile(r"solver work list: added = (\d+), chosen = (\d+), run = (\d+), roots = (\d+), "
                            r"max waiting = (\d+), decisions = (\d+), mean waiting = ([\d.]+), order bits = ([\d.]+)"),
    "postsolver": re.compile(r"^\s+postsolver\s+([\d.]+)s\s+([\d.]+)s"),
    "allocated": re.compile(r"^\s+solve\s+[\d.]+s\s+[\d.]+s\s+([\d.]+)MB"),
}
WORK_LIST_FIELDS = ["added", "chosen", "run", "roots", "max_waiting", "decisions", "mean_waiting", "order_bits"]


def parse_log(path):
    row = {}
    if not path.exists():
        return row
    for line in path.read_text(errors="replace").splitlines():
        if m := LOG_PATTERNS["solver work"].search(line):
            row["eval"], row["iterate"] = int(m.group(1)), int(m.group(2))
        elif m := LOG_PATTERNS["work list"].search(line):
            row.update({k: float(v) for k, v in zip(WORK_LIST_FIELDS, m.groups())})
        elif m := LOG_PATTERNS["postsolver"].match(line):
            row["postsolver_cputime"], row["postsolver_walltime"] = float(m.group(1)), float(m.group(2))
        elif m := LOG_PATTERNS["allocated"].match(line):
            row["solve_allocated_mb"] = float(m.group(1))
    return row


def load(result):
    df = pd.read_csv(result / "timing.csv")
    extra = [parse_log(result / "logs" / f"{r.input}.{r.config}.{r.round}.log") for r in df.itertuples()]
    df = pd.concat([df, pd.DataFrame(extra, index=df.index)], axis=1)
    df.insert(0, "result", result.name)
    return df


def load_all(results):
    """Merges the result directories; a configuration already in an earlier one gets #<directory name>."""
    frames, seen = [], set()
    for result in results:
        df = load(result)
        configs = set(df.config)
        df["config"] = [c if c not in seen else f"{c}#{result.name}" for c in df.config]
        seen |= configs
        frames.append(df)
    return pd.concat(frames, ignore_index=True)


def input_order(ok):
    """Inputs by the median wall time of the baseline, slowest on top."""
    base = ok[ok.config == BASELINE].groupby("input").walltime.median()
    rest = ok.groupby("input").walltime.median().drop(base.index, errors="ignore")
    return list(base.sort_values().index) + list(rest.sort_values().index)


def config_order(df):
    configs = list(dict.fromkeys(df.config))
    def key(c):
        solver, d, label = parse_config(c)
        f = family(solver)
        return (f"{solver}@{d}" != BASELINE, len(FAMILIES) if f < 0 else f, solver, d, label)
    return sorted(configs, key=key)


def legend(ax, configs, loc="lower right", suffix=None, title=None, **kw):
    """suffix: optional text per configuration, appended to its label (e.g. its geometric mean)."""
    suffix = suffix or {}
    handles = [Line2D([], [], label=config_label(c) + suffix.get(c, ""), **marker_style(c)) for c in configs]
    leg = ax.legend(handles=handles, loc=loc, fontsize=8, handletextpad=0.3, title=title, title_fontsize=8,
                    alignment="left", **kw)
    if title:
        leg.get_title().set_color(pr.INK_SECONDARY)


def offsets(n, spread=0.6):
    return np.linspace(-spread / 2, spread / 2, n) if n > 1 else np.zeros(1)


def dot_rows(ax, inputs, configs, values, ranges=None, size=6):
    """One row per input, one dot per configuration (offset vertically), with an optional range line."""
    offs = dict(zip(configs, offsets(len(configs))))
    for c in configs:
        st = marker_style(c, size)
        for i, inp in enumerate(inputs):
            v = values.get((inp, c))
            if v is None or not np.isfinite(v):
                continue
            y = i + offs[c]
            if ranges is not None and (inp, c) in ranges:
                lo, hi = ranges[(inp, c)]
                ax.plot([lo, hi], [y, y], color=st["color"], linewidth=2, solid_capstyle="round", alpha=0.6)
            ax.plot([v], [y], **st)
    ax.set_yticks(range(len(inputs)))
    ax.set_yticklabels(inputs)
    ax.set_ylim(-0.6, len(inputs) - 0.4)
    ax.grid(axis="y", visible=False)
    for i in range(len(inputs) - 1):
        ax.axhline(i + 0.5, color=pr.GRID, linewidth=0.6)


def reference_line(ax, x=1.0):
    ax.axvline(x, color=pr.INK_MUTED, linewidth=1, linestyle="--", zorder=0.5)


def footnote(fig, ax, results, df, extra=""):
    """results: the result directories, in the order they were merged."""
    sources, cpus = [], None
    for result in results:
        machine = (result / "machine.txt").read_text() if (result / "machine.txt").exists() else ""
        rounds = re.search(r"Complete rounds: (\d+)", machine)
        cpus = cpus or re.search(r"^CPUS: (\S+)", machine, re.M)
        n = rounds.group(1) if rounds else None
        sources.append(result.name + (f" ({n} complete round{'' if n == '1' else 's'})" if n else ""))
    runs = df.groupby(["input", "config"]).size()
    n_runs = f"{runs.min()}" if runs.min() == runs.max() else f"{runs.min()}–{runs.max()}"
    text = (f"{df.input.nunique()} Concrat inputs from {' + '.join(sources)}; {n_runs} runs per input and "
            f"configuration" + (f", pinned to CPUs {cpus.group(1)}, turbo off" if cpus else "") +
            ". Times are those of the solve phase." + (f"\n{extra}" if extra else ""))
    fig._footnote = (ax, text)


def geomean(xs):
    xs = [x for x in xs if x > 0 and np.isfinite(x)]
    return math.exp(sum(map(math.log, xs)) / len(xs)) if xs else float("nan")


def plot_wall_time(df, ok, result, out, formats):
    inputs, configs = input_order(ok)[::-1], config_order(df)
    g = ok.groupby(["input", "config"]).walltime
    med, lo, hi = g.median(), g.min(), g.max()
    fig, ax = plt.subplots(figsize=(8, 0.45 * len(inputs) + 1.4))
    dot_rows(ax, inputs, configs, med.to_dict(), {k: (lo[k], hi[k]) for k in med.index})
    ax.set_xscale("log")
    ax.xaxis.set_major_formatter(matplotlib_formatter_seconds())
    ax.set_xlabel("solve wall time (median; line: min–max over the rounds), log scale")
    ax.set_title("Wall time of the solve per input")
    legend(ax, configs, loc="upper left", bbox_to_anchor=(1.0, 1.0))
    footnote(fig, ax, result, ok)
    pr.save(fig, out, "wall-time", formats)


def matplotlib_formatter_seconds():
    import matplotlib.ticker as t
    return t.FuncFormatter(lambda v, _: f"{v:g} s")


def speedup_table(ok, configs, against):
    """Speedup (median wall of `against` / median wall of config) per input; `against` maps a config to its reference."""
    med = ok.groupby(["input", "config"]).walltime.median()
    vals = {}
    for (inp, c), w in med.items():
        ref = against(c)
        if ref is not None and (inp, ref) in med.index and c in configs:
            vals[(inp, c)] = med[(inp, ref)] / w
    return vals


def plot_speedup_rows(vals, inputs, configs, title, xlabel, name, result, ok, out, formats, extra=""):
    configs = [c for c in configs if any((i, c) in vals for i in inputs)]  # e.g. no run with 1 domain
    rows = inputs + ["geometric mean"]
    for c in configs:
        vals[("geometric mean", c)] = geomean([vals[(i, c)] for i in inputs if (i, c) in vals])
    fig, ax = plt.subplots(figsize=(8, 0.45 * len(rows) + 1.4))
    dot_rows(ax, rows[::-1], configs, vals)
    ax.axhline(0.5, color=pr.INK_MUTED, linewidth=1)  # separates the geometric mean (bottom row)
    ax.get_yticklabels()[0].set_fontweight("bold")
    reference_line(ax)
    ax.margins(x=0.08)
    pr.log2_ratio_axis(ax, "x")
    ax.set_xlabel(xlabel)
    ax.set_title(title)
    # The geometric means are the summary numbers of the chart. They are given in the legend: next to the dots of
    # the bottom row, where the configurations are only a tenth of a row apart, the labels would overlap.
    means = {c: f"  —  {vals[('geometric mean', c)]:.2f}×" for c in configs}
    legend(ax, configs, loc="upper left", bbox_to_anchor=(1.0, 1.0), suffix=means,
           title="configuration  —  geometric mean")
    footnote(fig, ax, result, ok, extra)
    pr.save(fig, out, name, formats)


def plot_speedup(df, ok, result, out, formats):
    inputs, configs = input_order(ok), [c for c in config_order(df) if c != BASELINE]
    vals = speedup_table(ok, configs, lambda c: BASELINE)
    plot_speedup_rows(vals, inputs, configs, "Speedup over the sequential work-list solver (FIFO, 1 domain)",
                      "median wall time of worklist fifo @1 / median wall time (right of 1: faster), log scale",
                      "speedup", result, ok, out, formats)


def plot_scaling(df, ok, result, out, formats):
    inputs = input_order(ok)
    configs = [c for c in config_order(df) if parse_config(c)[1] > 1]
    vals = speedup_table(ok, configs, lambda c: parse_config(c)[0] + "@1")
    plot_speedup_rows(vals, inputs, configs, "Scaling: speedup over the same solver with 1 domain",
                      "median wall time @1 / median wall time @d (right of 1: faster), log scale",
                      "scaling", result, ok, out, formats,
                      extra="Each domain runs on its own E-core; d domains share one cluster's L2 cache.")


def plot_parallelism(df, ok, result, out, formats):
    inputs = input_order(ok)[::-1]
    configs = [c for c in config_order(df) if parse_config(c)[1] > 1]
    ratio = (ok.cputime / ok.walltime).groupby([ok.input, ok.config])
    med, lo, hi = ratio.median(), ratio.min(), ratio.max()
    fig, ax = plt.subplots(figsize=(8, 0.45 * len(inputs) + 1.4))
    dot_rows(ax, inputs, configs, med.to_dict(), {k: (lo[k], hi[k]) for k in med.index})
    d = max(parse_config(c)[1] for c in configs)
    reference_line(ax, 1)
    reference_line(ax, d)
    ax.set_xlim(0.8, d + 0.2)
    ax.set_xlabel(f"CPU time / wall time of the solve (1: sequential, {d}: all domains busy)")
    ax.set_title("Effective parallelism of the runs with several domains")
    legend(ax, configs, loc="upper left", bbox_to_anchor=(1.0, 1.0))
    footnote(fig, ax, result, ok)
    pr.save(fig, out, "parallelism", formats)


def plot_rhs(df, ok, result, out, formats):
    inputs = input_order(ok)[::-1]
    configs = [c for c in config_order(df) if c != BASELINE]
    g = ok.groupby(["input", "config"])
    rhs_med, rhs_lo, rhs_hi = g.rhs.median(), g.rhs.min(), g.rhs.max()
    per_rhs = g.apply(lambda x: (x.walltime / x.rhs).median(), include_groups=False)
    base_rhs = {i: rhs_med[(i, BASELINE)] for i in inputs if (i, BASELINE) in rhs_med}
    base_per = {i: per_rhs[(i, BASELINE)] for i in inputs if (i, BASELINE) in per_rhs}
    work = {(i, c): rhs_med[(i, c)] / base_rhs[i] for (i, c) in rhs_med.index if c in configs and i in base_rhs}
    work_rng = {(i, c): (rhs_lo[(i, c)] / base_rhs[i], rhs_hi[(i, c)] / base_rhs[i]) for (i, c) in work}
    cost = {(i, c): per_rhs[(i, c)] / base_per[i] for (i, c) in per_rhs.index if c in configs and i in base_per}

    fig, (a1, a2) = plt.subplots(1, 2, figsize=(11, 0.45 * len(inputs) + 1.6), sharey=True)
    dot_rows(a1, inputs, configs, work, work_rng)
    dot_rows(a2, inputs, configs, cost)
    for ax in (a1, a2):
        reference_line(ax)
        ax.margins(x=0.08)
        pr.log2_ratio_axis(ax, "x")
    a1.set_title("Work: rhs evaluations")
    a1.set_xlabel("rhs / rhs of worklist fifo @1 (median; line: min–max)")
    a2.set_title("Speed: wall time per rhs evaluation")
    a2.set_xlabel("(wall / rhs) / (wall / rhs) of worklist fifo @1")
    legend(a2, configs, loc="upper left", bbox_to_anchor=(1.0, 1.0))
    fig.suptitle("Where the speedup comes from: less work or faster work (left of 1: better)",
                 x=0.01, ha="left", fontsize=11, fontweight="bold", color=pr.INK)
    footnote(fig, a1, result, ok, extra="Speedup over the baseline = 1 / (work ratio × time-per-rhs ratio). "
             "Absolute rhs counts are in timing_extended.csv.")
    pr.save(fig, out, "rhs", formats)


def plot_order_bits(df, ok, result, out, formats):
    wl = ok[ok.order_bits.notna()] if "order_bits" in ok else ok.iloc[0:0]
    if wl.empty:
        print("  (no work-list statistics in the logs: order-bits skipped)")
        return
    inputs = input_order(ok)[::-1]
    configs = [c for c in config_order(df) if c in set(wl.config)]
    g = wl.groupby(["input", "config"])
    bits, blo, bhi = g.order_bits.median(), g.order_bits.min(), g.order_bits.max()
    dec = g.decisions.median()
    fig, (a1, a2) = plt.subplots(1, 2, figsize=(11, 0.45 * len(inputs) + 1.6), sharey=True)
    dot_rows(a1, inputs, configs, bits.to_dict(), {k: (blo[k], bhi[k]) for k in bits.index})
    dot_rows(a2, inputs, configs, dec.to_dict())
    for ax, top in ((a1, bhi.max()), (a2, dec.max())):
        ax.set_xscale("symlog", linthresh=10)
        ax.set_xlim(-1, top * 1.6)
        ax.xaxis.set_major_locator(matplotlib.ticker.FixedLocator([0, 5, 10, 100, 1000, 10000]))
        ax.xaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{v:g}"))
    a1.set_title("Order bits")
    a1.set_xlabel("log2 of the number of possible choices, summed over the decisions (median; line: min–max)")
    a2.set_title("Decisions")
    a2.set_xlabel("choices among ≥ 2 waiting tasks (median)")
    legend(a2, configs, loc="upper left", bbox_to_anchor=(1.0, 1.0))
    fig.suptitle("How much the work-list order decides", x=0.01, ha="left", fontsize=11, fontweight="bold",
                 color=pr.INK)
    footnote(fig, a1, result, ok, extra="parallel_base has no work list and is not shown. Scale: linear below 10, "
             "logarithmic above.")
    pr.save(fig, out, "order-bits", formats)


import matplotlib  # noqa: E402
import matplotlib.ticker  # noqa: E402


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("results", nargs="*", type=Path, metavar="RESULT_DIR",
                        default=[ROOT / "tests/suite_result/parallel_timing_concrat"])
    parser.add_argument("--out", type=Path, help="output directory (default: tests/suite_result/plots/<FIRST_RESULT_DIR name>)")
    parser.add_argument("--format", default="pdf,png", help="comma-separated file formats (default: pdf,png)")
    args = parser.parse_args()
    results = [r.resolve() for r in args.results]
    out = (args.out or pr.RESULTS / "plots" / results[0].resolve().name).resolve()
    out.mkdir(parents=True, exist_ok=True)
    formats = args.format.split(",")

    df = load_all(results)
    df.to_csv(out / "timing_extended.csv", index=False)
    print(f"  {out / 'timing_extended.csv'}")
    ok = df[df.status == "ok"]
    for plot in (plot_wall_time, plot_speedup, plot_scaling, plot_parallelism, plot_rhs, plot_order_bits):
        plot(df, ok, results, out, formats)


if __name__ == "__main__":
    main()
