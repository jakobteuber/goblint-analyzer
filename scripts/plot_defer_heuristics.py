#!/usr/bin/env python3
"""Plot the comparison of the work-list heuristics with and without deferring, with 4 domains.

Usage: ./scripts/plot_defer_heuristics.py [RESULT_DIR] [--sequential WORK_CSV] [--one-domain DIR] [--out DIR]
                                          [--format pdf,png]

RESULT_DIR is the $OUT of a scripts/parallel_timing.sh run whose configurations are
td_worklist_parallel_lateinfl_<h>@d and td_worklist_parallel_lateinfl_defer_<h>@d for several heuristics h
(default: tests/suite_result/parallel_defer_heuristics). Its per-run logs are read for the work-list and contention
statistics. For comparison with 1 domain:
  --sequential  work.csv of scripts/solver_runs.sh with td_worklist_<h> (default: solver_runs_concrat/work.csv).
                With 1 domain, td_worklist_parallel_lateinfl_<h> evaluates the same right-hand sides as td_worklist_<h>.
  --one-domain  a parallel_timing.sh result with td_worklist_parallel_lateinfl_fifo@1 and @4, for the work-list
                statistics with 1 domain (default: parallel_timing_concrat_late).
Writes to tests/suite_result/plots/<RESULT_DIR name> (default):
  defer-effect        per input: rhs and solve time with deferring relative to without, per heuristic
  defer-work-vs-time  per input: the median ratios of both against each other
  heuristic-spread    per input: rhs of each heuristic relative to FIFO, with 1 and with 4 domains
  heuristic-time      heatmap per heuristic and input: solve time relative to FIFO without deferring
  waiting             roots waiting in the work list when one is chosen (FIFO), with 1 and with 4 domains
  ratio-cdf_<metric>_<variant>  as the work-ratio-cdf of scripts/plot_results.py for the sequential runs: per
                      heuristic panel, the distribution over the inputs of the ratio to FIFO (rhs or solve time),
                      without and with deferring, each relative to FIFO of the same variant
  summary.csv         the numbers per input behind the charts
Requires matplotlib and pandas; the style is that of scripts/plot_results.py.
"""

import argparse
import re
import sys
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
import pandas as pd
from matplotlib.colors import LinearSegmentedColormap, LogNorm
from matplotlib.lines import Line2D
import matplotlib.ticker

sys.path.insert(0, str(Path(__file__).resolve().parent))
import plot_results as pr  # noqa: E402  (style, colors, footnote and save helpers)

ROOT = pr.ROOT
PREFIX = "td_worklist_parallel_lateinfl_"
# Late infl without deferring keeps its color of plot_parallel_timing.py (aqua); deferring is violet
# (categorical slot 7 of the reference palette, checked against aqua with the dataviz validator).
NO_DEFER = pr.ROLE_COLORS[2]
DEFER = "#6a4ce2"
STYLE = {
    False: dict(color=NO_DEFER, marker="o", markersize=6, linestyle="none"),
    True: dict(color=DEFER, marker="D", markersize=5.5, linestyle="none"),
}
LABEL = {False: "without deferring", True: "with deferring"}
HEURISTIC_LABELS = {
    "fifo": "FIFO", "lifo": "LIFO", "random": "random",
    "least_invalidated": "least invalidated", "most_invalidated": "most invalidated",
    "cheapest_first": "cheapest first", "costliest_first": "costliest first",
    "shallowest_created": "shallowest created", "deepest_created": "deepest created",
    "destabilizers_first": "destabilizers first", "destabilizers_last": "destabilizers last",
    "least_recently_fired": "least recently fired", "most_recently_fired": "most recently fired",
}

WORK_LIST = re.compile(r"solver work list: added = (\d+), chosen = (\d+), run = (\d+), roots = (\d+), "
                       r"max waiting = (\d+), decisions = (\d+), mean waiting = ([\d.]+), order bits = ([\d.]+)")
WORK_LIST_FIELDS = ["added", "chosen", "run", "roots", "max_waiting", "decisions", "mean_waiting", "order_bits"]
CONTENTION = re.compile(r"td_worklist_parallel contention: (.*)")


def parse_log(path):
    row = {}
    text = path.read_text(errors="replace") if path.exists() else ""
    if m := WORK_LIST.search(text):
        row.update({k: float(v) for k, v in zip(WORK_LIST_FIELDS, m.groups())})
    if m := CONTENTION.search(text):
        for part in m.group(1).split(","):
            key, value = part.split("=")
            row[key.strip().replace(" ", "_")] = float(value)
    return row


def load(result):
    df = pd.read_csv(result / "timing.csv")
    df = df[df.config.str.startswith(PREFIX)]
    extra = [parse_log(result / "logs" / f"{r.input}.{r.config}.{r.round}.log") for r in df.itertuples()]
    df = pd.concat([df, pd.DataFrame(extra, index=df.index)], axis=1)
    rest = df.solver.str.removeprefix(PREFIX)
    df["defer"] = rest.str.startswith("defer_")
    df["heuristic"] = rest.str.removeprefix("defer_")
    return df


def medians(ok):
    """Median over the rounds per input, heuristic and deferring."""
    cols = ["walltime", "rhs", "run", "deferred", "destab_running", "mean_waiting", "decisions"]
    cols = [c for c in cols if c in ok]
    return ok.groupby(["input", "heuristic", "defer"])[cols].median()


def heuristic_order(heuristics):
    known = list(HEURISTIC_LABELS)
    return sorted(heuristics, key=lambda h: known.index(h) if h in known else len(known))


def geomean(xs):
    xs = np.asarray([x for x in xs if x > 0 and np.isfinite(x)])
    return float(np.exp(np.log(xs).mean())) if len(xs) else float("nan")


def rows_axis(ax, labels):
    """One row per label, the first at the bottom, with separators."""
    ax.set_yticks(range(len(labels)))
    ax.set_yticklabels(labels)
    ax.set_ylim(-0.6, len(labels) - 0.4)
    ax.grid(axis="y", visible=False)
    for i in range(len(labels) - 1):
        ax.axhline(i + 0.5, color=pr.GRID, linewidth=0.6)


def reference_line(ax, value=1.0, axis="x"):
    (ax.axvline if axis == "x" else ax.axhline)(value, color=pr.INK_MUTED, linewidth=1, linestyle="--", zorder=0.5)


RATIO_TICKS = [0.5, 0.6, 0.7, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 2, 2.5, 3, 4]


def ratio_axis(ax, axis="x", lo=None, hi=None):
    """Log scale for ratios, with the ticks of RATIO_TICKS in the range. Call after plotting."""
    (ax.set_xscale if axis == "x" else ax.set_yscale)("log", base=2)
    if lo is not None:
        (ax.set_xlim if axis == "x" else ax.set_ylim)(lo, hi)
    a, (l, h) = (ax.xaxis, ax.get_xlim()) if axis == "x" else (ax.yaxis, ax.get_ylim())
    ticks = [t for t in RATIO_TICKS if l <= t <= h]
    if len(ticks) > 7:  # keep 1 and thin out the others
        ticks = [t for t in ticks if t in (0.5, 0.8, 1, 1.25, 1.5, 2, 3, 4)]
    a.set_major_locator(matplotlib.ticker.FixedLocator(ticks))
    a.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{v:g}"))
    a.set_minor_locator(matplotlib.ticker.NullLocator())


def note(result, df, extra=""):
    machine = (result / "machine.txt").read_text() if (result / "machine.txt").exists() else ""
    cpus = re.search(r"^CPUS: (\S+)", machine, re.M)
    runs = df.groupby(["input", "config"]).size()
    two = sorted({h for (h, n) in df.groupby("heuristic").round.nunique().items() if n > 1})
    text = (f"{df.input.nunique()} Concrat inputs, {result.name}; 4 domains"
            + (f" pinned to CPUs {cpus.group(1)}, turbo off" if cpus else "")
            + f". {runs.min()}–{runs.max()} runs per input and configuration (2 for "
            + ", ".join(HEURISTIC_LABELS.get(h, h) for h in heuristic_order(two))
            + "); medians over the runs. Times are those of the solve phase.")
    return text + (f"\n{extra}" if extra else "")


def input_labels(inputs, single_task):
    return [f"{i}  (1 task)" if i in single_task else i for i in inputs]


def plot_defer_effect(med, inputs, single_task, result, ok, out, formats):
    """Two panels: rhs and solve time with deferring relative to without, per input; a small dot per heuristic,
    a large one for the median over the heuristics."""
    fig, axes = plt.subplots(1, 2, figsize=(9, 0.42 * len(inputs) + 1.6), sharey=True)
    for ax, (col, title) in zip(axes, [("rhs", "Work: right-hand sides evaluated"), ("walltime", "Solve time")]):
        for y, inp in enumerate(inputs):
            m = med.loc[inp]
            ratios = (m.xs(True, level="defer")[col] / m.xs(False, level="defer")[col]).dropna()
            ax.plot(ratios.values, np.full(len(ratios), y), color=DEFER, marker="o", markersize=3.5,
                    linestyle="none", alpha=0.35)
            ax.plot([ratios.median()], [y], **STYLE[True])
        reference_line(ax)
        ax.set_title(title)
        ax.set_xlabel("with deferring / without (log scale)")
        ratio_axis(ax)
    rows_axis(axes[0], input_labels(inputs, single_task))
    handles = [Line2D([], [], color=DEFER, marker="o", markersize=3.5, linestyle="none", alpha=0.35, label="one heuristic"),
               Line2D([], [], label="median over the heuristics", **STYLE[True])]
    axes[1].legend(handles=handles, loc="lower right", fontsize=8)
    fig.suptitle("Deferring saves work, but rarely time", x=0.01, ha="left", fontweight="bold", fontsize=12)
    fig.tight_layout()
    pr.footnote(axes[0], note(result, ok, "Left of 1: deferring is better. Inputs by solve time, slowest on top."))
    pr.save(fig, out, "defer-effect", formats)


# Label offsets (points) for the inputs in the scatter plot, against overlaps.
SCATTER_LABELS = {
    "stud": (-7, 7, "right"), "wrk": (5, 8, "left"), "libaco": (7, 3, "left"), "snoopy": (7, -3, "left"),
    "snoopy-mini": (7, -9, "left"), "uthash": (-7, -9, "right"), "nnn-mini": (-7, 4, "right"),
    "C-Thread-Pool": (7, 3, "left"),
}


def plot_defer_work_vs_time(med, inputs, single_task, result, ok, out, formats):
    """Per input: the median ratios (with deferring / without) of rhs and solve time. Zoomed to the range of most
    inputs; one outside it is drawn at the edge, with its values."""
    lo, hi = 0.8, 1.3
    fig, ax = plt.subplots(figsize=(6.2, 5.6))
    ax.plot([lo, hi], [lo, hi], color=pr.INK_MUTED, linewidth=1, linestyle=":", zorder=0.5)
    ax.annotate("equal ratios", (1.12, 1.12), xytext=(6, -6), textcoords="offset points", fontsize=8,
                color=pr.INK_MUTED)
    reference_line(ax, axis="x")
    reference_line(ax, axis="y")
    ax.text(0.81, 1.27, "less work, more time", fontsize=8, color=pr.INK_MUTED, va="top")
    ax.text(0.905, 0.82, "less work, less time", fontsize=8, color=pr.INK_MUTED, va="bottom")
    for inp in inputs:
        if inp in single_task:
            continue
        m = med.loc[inp]
        r = m.xs(True, level="defer") / m.xs(False, level="defer")
        x, y = r.rhs.median(), r.walltime.median()
        if lo <= x <= hi and lo <= y <= hi:
            ax.plot([x], [y], **STYLE[True])
            dx, dy, ha = SCATTER_LABELS.get(inp, (7, 3, "left"))
            ax.annotate(inp, (x, y), xytext=(dx, dy), textcoords="offset points", fontsize=8, ha=ha,
                        color=pr.INK_SECONDARY)
        else:  # off scale: at the edge, hollow, with its values
            cx, cy = min(max(x, lo), hi * 0.985), min(max(y, lo), hi * 0.985)
            ax.plot([cx], [cy], **{**STYLE[True], "markerfacecolor": "none", "markeredgewidth": 1.5})
            ax.annotate(f"{inp}: off scale\n(work ×{x:.2f}, time ×{y:.2f})", (cx, cy), xytext=(-8, -2),
                        textcoords="offset points", fontsize=8, ha="right", va="top", color=pr.INK_SECONDARY)
    ratio_axis(ax, "x", lo, hi)
    ratio_axis(ax, "y", lo, hi)
    ax.set_xlabel("right-hand sides, with deferring / without (log scale)")
    ax.set_ylabel("solve time, with deferring / without (log scale)")
    ax.set_title("Less work does not mean less time")
    pr.footnote(ax, note(result, ok, "Median over the 13 heuristics per input; inputs with a single task left out."))
    pr.save(fig, out, "defer-work-vs-time", formats)


def plot_heuristic_spread(med, seq, inputs, single_task, heuristics, result, ok, out, formats):
    """Per input: rhs of each heuristic relative to FIFO, with 1 domain (sequential runs) and with 4 domains."""
    fig, ax = plt.subplots(figsize=(7.5, 0.45 * len(inputs) + 1.6))
    four = med.xs(False, level="defer").rhs.unstack("heuristic")
    rows = {1: (+0.15, dict(color=NO_DEFER, marker="o", markersize=5.5, linestyle="none", markerfacecolor="none",
                            markeredgewidth=1.5)),
            4: (-0.15, dict(color=NO_DEFER, marker="o", markersize=5.5, linestyle="none"))}
    for y, inp in enumerate(inputs):
        for d, (off, style) in rows.items():
            table = seq if d == 1 else four
            if inp not in table.index or "fifo" not in table.columns:
                continue
            r = (table.loc[inp, [h for h in heuristics if h in table.columns]] / table.loc[inp, "fifo"]).dropna()
            ax.plot([r.min(), r.max()], [y + off] * 2, color=NO_DEFER, linewidth=2, alpha=0.45,
                    solid_capstyle="round")
            ax.plot(r.values, np.full(len(r), y + off), **style)
    reference_line(ax)
    rows_axis(ax, input_labels(inputs, single_task))
    ratio_axis(ax)
    ax.set_xlabel("right-hand sides relative to FIFO with the same number of domains (log scale)")
    ax.set_title("With 4 domains, the heuristics differ much less", pad=24)
    handles = [Line2D([], [], label="1 domain (sequential runs)", **rows[1][1]),
               Line2D([], [], label="4 domains", **rows[4][1])]
    pr.legend_above(ax, 2, handles=handles)
    pr.footnote(ax, note(result, ok, "One dot per heuristic (13), without deferring; the line spans them. "
                                     "1 domain: td_worklist_<h>, which evaluates the same right-hand sides."))
    pr.save(fig, out, "heuristic-spread", formats)


# Diverging: blue (faster than FIFO) <-> gray <-> red (slower), from the blue and red ramps of the reference palette.
DIVERGING = LinearSegmentedColormap.from_list(
    "faster_slower", ["#1b64be", "#84b9f3", "#efefef", "#f29b9b", "#c43535"])


def plot_heuristic_time(med, multi_task, heuristics, result, ok, out, formats):
    """Heatmaps, without and with deferring: solve time of each heuristic and input relative to FIFO without
    deferring on the same input."""
    fifo = med.xs(("fifo", False), level=("heuristic", "defer")).walltime
    inputs = list(reversed(multi_task))  # slowest first, left
    norm = LogNorm(vmin=1 / 1.4, vmax=1.4, clip=True)
    fig, axes = plt.subplots(1, 2, figsize=(12, 0.36 * len(heuristics) + 2.4), sharey=True)
    for ax, defer in zip(axes, (False, True)):
        grid = np.full((len(heuristics), len(inputs)), np.nan)
        for i, h in enumerate(heuristics):
            for j, inp in enumerate(inputs):
                try:
                    grid[i, j] = med.loc[(inp, h, defer), "walltime"] / fifo[inp]
                except KeyError:
                    pass
        ax.imshow(grid, cmap=DIVERGING, norm=norm, aspect="auto")
        for i in range(len(heuristics)):
            for j in range(len(inputs)):
                v = grid[i, j]
                if np.isfinite(v):
                    dark = abs(np.log2(v)) > 0.33
                    ax.text(j, i, f"{v:.2f}", ha="center", va="center", fontsize=7.5,
                            color=pr.SURFACE if dark else pr.INK)
        ax.set_xticks(range(len(inputs)))
        ax.set_xticklabels(inputs, rotation=40, ha="right")
        ax.set_yticks(range(len(heuristics)))
        ax.set_yticklabels([HEURISTIC_LABELS.get(h, h) for h in heuristics])
        ax.grid(False)
        ax.tick_params(length=0)
        for spine in ax.spines.values():
            spine.set_visible(False)
        ax.set_xticks(np.arange(len(inputs)) - 0.5, minor=True)
        ax.set_yticks(np.arange(len(heuristics)) - 0.5, minor=True)
        ax.grid(which="minor", color=pr.SURFACE, linewidth=2)
        ax.tick_params(which="minor", length=0)
        ax.set_title(LABEL[defer].capitalize())
    fig.suptitle("Solve time relative to FIFO without deferring, 4 domains", x=0.01, ha="left",
                 fontweight="bold", fontsize=12)
    fig.tight_layout()
    pr.footnote(axes[0], note(result, ok, "Blue: faster than FIFO without deferring on the same input, red: "
                                          "slower; colors saturate at ×0.71 and ×1.4. Inputs with a single task "
                                          "left out."))
    pr.save(fig, out, "heuristic-time", formats)


def plot_waiting(one, med, inputs, result, ok, out, formats):
    """Mean number of roots waiting when one is chosen, FIFO, 1 vs 4 domains."""
    four = med.xs(("fifo", False), level=("heuristic", "defer")).mean_waiting
    inputs = [i for i in inputs if i in one.index]
    fig, ax = plt.subplots(figsize=(7, 0.42 * len(inputs) + 1.6))
    for y, inp in enumerate(inputs):
        a, b = one.loc[inp], four.get(inp, np.nan)
        ax.plot([a, b], [y, y], color=NO_DEFER, linewidth=2, alpha=0.45, solid_capstyle="round")
        ax.plot([a], [y], color=NO_DEFER, marker="o", markersize=6, linestyle="none", markerfacecolor="none",
                markeredgewidth=1.5)
        ax.plot([b], [y], color=NO_DEFER, marker="o", markersize=6, linestyle="none")
    reference_line(ax)
    rows_axis(ax, inputs)
    ax.set_xscale("log", base=2)
    ax.xaxis.set_major_formatter(plt.FuncFormatter(lambda v, _: f"{v:g}"))
    ax.set_xlabel("roots in the work list when one is chosen, mean (log scale; 1: no choice)")
    ax.set_title("Fewer roots to choose from with 4 domains (FIFO)", pad=24)
    handles = [Line2D([], [], color=NO_DEFER, marker="o", markersize=6, linestyle="none", markerfacecolor="none",
                      markeredgewidth=1.5, label="1 domain"),
               Line2D([], [], color=NO_DEFER, marker="o", markersize=6, linestyle="none", label="4 domains")]
    pr.legend_above(ax, 2, handles=handles)
    pr.footnote(ax, note(result, ok, "1 domain: td_worklist_parallel_lateinfl_fifo@1 of the earlier "
                                     "1-vs-4-domain run."))
    pr.save(fig, out, "waiting", formats)


def plot_ratio_cdfs(ok, result, out, formats):
    """The percentile curves of plot_results.py (plot_ratio_cdf), for the runs with 4 domains: per heuristic, the
    distribution over the inputs of its median rhs or solve time relative to FIFO's. Without the random
    order: with 2 runs per input, its best-worst band says little. Solvers are named td_worklist_<h>, so that the panels of plot_results.py
    apply."""
    n_inputs = ok.input.nunique()
    for metric, metric_label, what in [("rhs", "right-hand side evaluations", "Work"),
                                       ("walltime", "solve time", "Solve time")]:
        for defer in (False, True):
            d = ok[ok.defer == defer]
            med = d.groupby(["heuristic", "input"])[metric].median()
            fifo = med["fifo"]
            ratios = {f"td_worklist_{h}": (med[h] / fifo).dropna()
                      for h in med.index.get_level_values(0).unique() if h not in ("fifo", "random")}
            grid = pr.panels(list(ratios))
            variant = LABEL[defer]
            note = ("Left of 1: less than FIFO. Colors mark the direction within a panel, not the heuristic: blue the "
                    "first-named, orange the opposite.\n"
                    f"4 domains, {variant}; FIFO is also {variant}. Per input, the median over the runs "
                    f"(1 or 2, see defer-effect); {n_inputs} Concrat inputs, 3 of them a single task (ratio 1 for "
                    f"every heuristic).\nData: {result.relative_to(ROOT) if result.is_relative_to(ROOT) else result}"
                    "/timing.csv")
            pr.plot_ratio_cdf(ratios, grid, None, "FIFO", metric_label, pr.solver_label, note, out,
                              f"ratio-cdf_{metric}_{'defer' if defer else 'no-defer'}", formats,
                              heading=f"{what} of the work-list heuristics relative to FIFO, 4 domains, {variant}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    suite = ROOT / "tests" / "suite_result"
    parser.add_argument("result", nargs="?", type=Path, default=suite / "parallel_defer_heuristics")
    parser.add_argument("--sequential", type=Path, default=suite / "solver_runs_concrat" / "work.csv")
    parser.add_argument("--one-domain", type=Path, default=suite / "parallel_timing_concrat_late")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--format", default="pdf,png")
    args = parser.parse_args()
    result = args.result.resolve()
    out = (args.out or pr.RESULTS / "plots" / result.resolve().name).resolve()
    out.mkdir(parents=True, exist_ok=True)
    formats = args.format.split(",")

    df = load(result)
    ok = df[df.status == "ok"]
    med = medians(ok)
    heuristics = heuristic_order(ok.heuristic.unique())
    fifo_time = med.xs(("fifo", False), level=("heuristic", "defer")).walltime
    inputs = list(fifo_time.sort_values().index)  # slowest on top
    # Inputs whose whole solve is a single task: nothing to order, nothing to defer.
    tasks = ok.groupby("input")["run"].max()
    single_task = set(tasks[tasks <= 1].index)
    multi_task = [i for i in inputs if i not in single_task]

    seq = pd.DataFrame()
    if args.sequential.exists():
        w = pd.read_csv(args.sequential)
        w = w[(w.status == "ok") & w.solver.str.match(r"td_worklist_[a-z_]+(#1)?$")]
        w = w.assign(input=w.test.str.split("/").str[-1],
                     heuristic=w.solver.str.removeprefix("td_worklist_").str.removesuffix("#1"))
        seq = w[w.heuristic.isin(heuristics)].pivot_table(index="input", columns="heuristic", values="rhs")
    one = pd.Series(dtype=float)
    if args.one_domain.exists():
        vals = {}
        for inp in inputs:
            row = parse_log(args.one_domain / "logs" / f"{inp}.{PREFIX}fifo@1.1.log")
            if "mean_waiting" in row:
                vals[inp] = row["mean_waiting"]
        one = pd.Series(vals)

    plot_defer_effect(med, inputs, single_task, result, ok, out, formats)
    plot_defer_work_vs_time(med, inputs, single_task, result, ok, out, formats)
    if not seq.empty:
        plot_heuristic_spread(med, seq, inputs, single_task, heuristics, result, ok, out, formats)
    plot_heuristic_time(med, multi_task, heuristics, result, ok, out, formats)
    plot_ratio_cdfs(ok, result, out, formats)
    if not one.empty:
        plot_waiting(one, med, inputs, result, ok, out, formats)

    # The numbers behind the charts, per input (medians over the heuristics of the medians over the rounds).
    rows = []
    for inp in reversed(inputs):
        m = med.loc[inp]
        nd, de = m.xs(False, level="defer"), m.xs(True, level="defer")
        four = nd.rhs
        rows.append({
            "input": inp,
            "tasks": int(tasks[inp]),
            "rhs_1_domain_fifo": seq.loc[inp, "fifo"] if inp in seq.index else np.nan,
            "rhs_no_defer": nd.rhs.median(),
            "rhs_defer": de.rhs.median(),
            "rhs_ratio": (de.rhs / nd.rhs).median(),
            "time_no_defer": nd.walltime.median(),
            "time_defer": de.walltime.median(),
            "time_ratio": (de.walltime / nd.walltime).median(),
            "heuristic_rhs_spread_4": four.max() / four.min(),
            "heuristic_rhs_spread_1": (seq.loc[inp].max() / seq.loc[inp].min()) if inp in seq.index else np.nan,
            "tasks_run_no_defer": nd.run.median(),
            "tasks_run_defer": de.run.median(),
            "deferred": de.deferred.median() if "deferred" in de else np.nan,
            "mean_waiting_1_fifo": one.get(inp, np.nan),
            "mean_waiting_4_fifo": nd.loc["fifo", "mean_waiting"] if "mean_waiting" in nd else np.nan,
        })
    summary = pd.DataFrame(rows)
    summary.to_csv(out / "summary.csv", index=False, float_format="%.4g")
    print(f"  {out / 'summary.csv'}")


if __name__ == "__main__":
    main()
