#!/usr/bin/env python3
"""Reproducible PFAC GPU measurements: sweep, optional Nsight Compute profile, plots.

What it does
  1. Runs the gtest sweep (PfacGpu*TimeVariants) on the GPU host over ssh. The test times the kernel
     only, with CUDA events: 3 kernels x 2 escape checks x 6 launch sizes, 20 timed runs each.
  2. Optionally runs Nsight Compute (--profile) on the PfacGpu*ProfileOnce test. This needs GPU
     performance counter access on the host; without it the run is recorded as failed and skipped.
  3. Writes everything into one output directory: raw logs, CSV tables, metadata.json, summary.json and PNG plots.

Usage
  ~/.venvs/pfac/bin/python paper_notes_md/pfac_sweep.py                  # sweep + plots
  ~/.venvs/pfac/bin/python paper_notes_md/pfac_sweep.py --profile        # also profile
  ~/.venvs/pfac/bin/python paper_notes_md/pfac_sweep.py --from-dir DIR   # re-plot an earlier run, no GPU needed

Requirements: ssh access to the host (key based), the repo copied to the host and built there (tester),
matplotlib on the machine that runs this script.
"""
import argparse
import csv
import datetime as dt
import json
import re
import subprocess
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

REPO = Path(__file__).resolve().parent.parent
TIMING = re.compile(r"TIMING pattern (\S+) variant (\S+) escape (\S+) blocks (\d+) threads (\d+): ([\d.]+) ms")
VARIANTS = ["global", "registers-switch", "registers-masked"]
VARIANT_TITLE = {"global": "Global bitmap", "registers-switch": "Registers, switch", "registers-masked": "Registers, masked"}
COLORS = {"global": "#3d6fa8", "registers-switch": "#b3541e", "registers-masked": "#3f8a2b"}
ESCAPES = ["on-accept", "first"]
PROFILE_METRICS = [
    "gpu__time_duration.sum",
    "smsp__thread_inst_executed_per_inst_executed.ratio",  # active threads per executed warp instruction
    "sm__warps_active.avg.pct_of_peak_sustained_active",  # achieved occupancy
    "smsp__sass_branch_targets_threads_divergent.sum",    # divergent branch targets
]


def ssh(host, command, check=True):
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=30", host, command], capture_output=True, text=True)
    if check and result.returncode != 0:
        raise RuntimeError(f"remote command failed ({result.returncode}): {command}\n{result.stdout}\n{result.stderr}")
    return result


def local_git(*args):
    return subprocess.run(["git", "-C", str(REPO), *args], capture_output=True, text=True).stdout.strip()


def collect_metadata(host, remote_test_dir, args):
    gpu = ssh(host, "nvidia-smi --query-gpu=name,driver_version,compute_cap --format=csv,noheader").stdout.strip()
    return {
        "date": dt.datetime.now().isoformat(timespec="seconds"),
        "host": host,
        "gpu": gpu,
        "remote_test_dir": remote_test_dir,
        "local_commit": local_git("rev-parse", "HEAD"),
        "local_working_tree_dirty": bool(local_git("status", "--porcelain")),
        "note": "The host builds from an rsync of the working tree, not from git; see local_working_tree_dirty.",
        "pattern_argument": args.pattern,
        "timed_runs_per_point": 20,
        "profile_requested": args.profile,
    }


def run_sweep(host, remote_test_dir):
    cmd = f". ~/.profile; cd {remote_test_dir} && ./tester --gtest_filter='PfacGpu*TimeVariants'"
    return ssh(host, cmd).stdout


def parse_timing(log):
    rows = []
    for line in log.splitlines():
        m = TIMING.search(line)
        if m:
            pattern, variant, escape, blocks, threads, ms = m.groups()
            rows.append({"pattern": pattern, "variant": variant, "escape": escape,
                         "blocks": int(blocks), "threads": int(threads), "ms": float(ms)})
    if not rows:
        raise RuntimeError("no TIMING lines in the sweep output")
    return rows


def write_csv(path, rows, fields):
    with open(path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        w.writerows(rows)


def run_profile(host, remote_test_dir, out_dir):
    metrics = ",".join(PROFILE_METRICS)
    cmd = (f". ~/.profile; cd {remote_test_dir} && $HOME/opt/nsight-compute/ncu --csv --page raw --metrics {metrics} "
           f"-k regex:pfac -c 6 ./tester --gtest_filter='PfacGpu*ProfileOnce'")
    result = ssh(host, cmd, check=False)
    (out_dir / "profile_raw.csv").write_text(result.stdout)  # the csv rows; error lines are removed by the reader
    (out_dir / "profile_stderr.log").write_text(result.stderr)
    output = result.stdout + result.stderr  # ncu reports its "==ERROR==" lines on stdout
    if result.returncode != 0 or "==ERROR==" in output or not read_profile_ok(out_dir / "profile_raw.csv"):
        errors = [l for l in output.splitlines() if "==ERROR==" in l or "error" in l.lower()]
        return {"ok": False, "reason": errors[0] if errors else f"exit code {result.returncode}, no kernel rows"}
    return {"ok": True}


def read_profile_ok(path):
    return path.exists() and any(l.startswith('"') for l in path.read_text().splitlines()[1:])


def read_profile(path):
    """Returns {kernel_name: {metric: value}} from the ncu raw CSV."""
    lines = [l for l in path.read_text().splitlines() if l.startswith('"')]
    kernels = {}
    for row in csv.DictReader(lines):
        name = row["Kernel Name"].split("(")[0]
        kernels.setdefault(name, {})[row["Metric Name"]] = float(row["Metric Value"].replace(",", ""))
    return kernels


def lookup(rows, pattern):
    return {(r["variant"], r["escape"], r["blocks"]): r["ms"] for r in rows if r["pattern"] == pattern}


def block_labels(rows, pattern):
    blocks = sorted({r["blocks"] for r in rows if r["pattern"] == pattern}, key=lambda b: (b == 0, b))
    return blocks, [("1/B*" if b == 0 else str(b)) for b in blocks]


def plot_panels(rows, pattern, out):
    blocks, labels = block_labels(rows, pattern)
    values = lookup(rows, pattern)
    x = list(range(len(blocks)))
    fig, axes = plt.subplots(1, 3, figsize=(12, 4), sharey=True)
    top = max(values.values()) * 1.08
    for ax, variant in zip(axes, VARIANTS):
        for escape, style in zip(ESCAPES, ["-", "--"]):
            ys = [values[(variant, escape, b)] for b in blocks]
            ax.plot(x, ys, style, color=COLORS[variant], marker="o", ms=4, label=escape)
        ax.set_title(VARIANT_TITLE[variant])
        ax.set_xticks(x, labels)
        ax.set_xlabel("blocks of 256 threads (*capped)")
        ax.grid(axis="y", alpha=0.3)
    axes[0].set_ylabel("kernel time (ms)")
    axes[0].set_ylim(0, top)
    axes[0].legend(title="escape check")
    fig.suptitle(f"PFAC kernel time against launch size, pattern '{pattern}'")
    fig.tight_layout()
    fig.savefig(out / "kernel_panels.png", dpi=160)
    plt.close(fig)


def plot_global_vs_masked(rows, pattern, out):
    blocks, labels = block_labels(rows, pattern)
    values = lookup(rows, pattern)
    x = list(range(len(blocks)))
    fig, ax = plt.subplots(figsize=(8, 4.5))
    for variant in ["global", "registers-masked"]:
        ys = [values[(variant, "on-accept", b)] for b in blocks]
        ax.plot(x, ys, "-o", color=COLORS[variant], ms=4, label=VARIANT_TITLE[variant] + ", on accept")
    ax.set_xticks(x, labels)
    ax.set_xlabel("blocks of 256 threads (*capped)")
    ax.set_ylabel("kernel time (ms)")
    ax.set_ylim(0, max(values[(v, "on-accept", b)] for v in ["global", "registers-masked"] for b in blocks) * 1.08)
    ax.grid(axis="y", alpha=0.3)
    ax.legend()
    ax.set_title(f"Global bitmap vs masked registers, pattern '{pattern}'")
    fig.tight_layout()
    fig.savefig(out / "global_vs_masked_on_accept.png", dpi=160)
    plt.close(fig)


def plot_escape_cost(rows, pattern, out):
    values = lookup(rows, pattern)
    width = 0.38
    fig, ax = plt.subplots(figsize=(7, 4))
    for i, escape in enumerate(ESCAPES):
        best = [min(v for (vv, ee, _), v in values.items() if vv == variant and ee == escape) for variant in VARIANTS]
        bars = ax.bar([j + (i - 0.5) * width for j in range(len(VARIANTS))], best, width,
                      label=escape, color=["#9aa6a0", "#3e4a44"][i])
        ax.bar_label(bars, fmt="%.2f", fontsize=8)
    ax.set_xticks(range(len(VARIANTS)), [VARIANT_TITLE[v] for v in VARIANTS])
    ax.set_ylabel("best kernel time (ms)")
    ax.legend(title="escape check")
    ax.set_title(f"Escape check cost at each kernel's best launch size, pattern '{pattern}'")
    fig.tight_layout()
    fig.savefig(out / "escape_check_cost.png", dpi=160)
    plt.close(fig)


def plot_profile(kernels, out):
    names = sorted(kernels)
    fig, axes = plt.subplots(1, 2, figsize=(11, 4))
    short = [n.replace("pfac", "") for n in names]
    time_us = [kernels[n].get("gpu__time_duration.sum", float("nan")) for n in names]
    eff = [kernels[n].get("smsp__thread_inst_executed_per_inst_executed.ratio", float("nan")) for n in names]
    axes[0].bar(short, time_us, color="#7a8782")
    axes[0].set_ylabel("gpu time (ns, as reported by ncu)")
    axes[1].bar(short, eff, color="#3f8a2b")
    axes[1].set_ylabel("active threads per warp instruction")
    for ax in axes:
        ax.tick_params(axis="x", rotation=30)
        ax.grid(axis="y", alpha=0.3)
    fig.suptitle("Nsight Compute, one launch per kernel at 8 blocks per SM")
    fig.tight_layout()
    fig.savefig(out / "profile.png", dpi=160)
    plt.close(fig)


def summarize(rows, pattern):
    values = lookup(rows, pattern)
    summary = {}
    for variant in VARIANTS:
        for escape in ESCAPES:
            (blocks, ms) = min(((b, v) for (vv, ee, b), v in values.items() if vv == variant and ee == escape), key=lambda t: t[1])
            summary[f"{variant}/{escape}"] = {"best_ms": ms, "best_blocks": blocks}
    return summary


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="atkemper")
    p.add_argument("--remote-test-dir", default="~/GPU_FSST-LIKE-Matching/build/test")
    p.add_argument("--pattern", default="the", help="pattern to plot (the sweep runs 'the', 'and' and 'ing')")
    p.add_argument("--profile", action="store_true", help="also run Nsight Compute (needs counter access)")
    p.add_argument("--out", type=Path, help="output directory (default: paper_notes_md/results/<timestamp>)")
    p.add_argument("--from-dir", type=Path, help="re-plot from an earlier run's timing.csv, no GPU needed")
    args = p.parse_args()

    if args.from_dir:
        out = args.from_dir
        with open(out / "timing.csv") as f:
            rows = [{**r, "blocks": int(r["blocks"]), "threads": int(r["threads"]), "ms": float(r["ms"])} for r in csv.DictReader(f)]
    else:
        out = args.out or REPO / "paper_notes_md" / "results" / dt.datetime.now().strftime("%Y%m%d-%H%M%S")
        out.mkdir(parents=True, exist_ok=True)
        meta = collect_metadata(args.host, args.remote_test_dir, args)
        log = run_sweep(args.host, args.remote_test_dir)
        (out / "sweep_raw.log").write_text(log)
        rows = parse_timing(log)
        write_csv(out / "timing.csv", rows, ["pattern", "variant", "escape", "blocks", "threads", "ms"])
        if args.profile:
            meta["profile"] = run_profile(args.host, args.remote_test_dir, out)
            if meta["profile"]["ok"]:
                kernels = read_profile(out / "profile_raw.csv")
                if kernels:
                    plot_profile(kernels, out)
        (out / "metadata.json").write_text(json.dumps(meta, indent=2))

    patterns = sorted({r["pattern"] for r in rows})
    if args.pattern not in patterns:
        raise SystemExit(f"pattern {args.pattern!r} not in the data; have {patterns}")
    plot_panels(rows, args.pattern, out)
    plot_global_vs_masked(rows, args.pattern, out)
    plot_escape_cost(rows, args.pattern, out)
    (out / "summary.json").write_text(json.dumps(summarize(rows, args.pattern), indent=2))
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
