#!/usr/bin/env python3
"""Markdown comparison report for a research/compare.sh output folder.

    python3 research/compare_report.py research/out/compare-<timestamp> > report.md
    python3 research/compare_report.py pass1 pass2 pass3 > report.md   # several passes merged

Reads <dir>/<variant>/<suite>/*.csv, <dir>/decode*/decode.csv and <dir>/resources.csv; any missing piece
is skipped. Times are medians over all runs of all passes (min-max in brackets). With several folders,
a last section compares the passes with each other.
"""

import csv
import statistics
import sys
from collections import defaultdict
from pathlib import Path

VARIANT_ORDER = ["upstream", "ks-off", "ks"]


DIRS = []


def rows(rel):
    """Rows of <dir>/<rel> for every folder in DIRS, each tagged with its pass number in "_pass"."""
    out = []
    for i, d in enumerate(DIRS, 1):
        for path in sorted(d.glob(str(rel))):
            for r in csv.DictReader(open(path)):
                r["_pass"] = i
                out.append(r)
    return out


def num(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def fmt_size(b):
    b = int(b)
    for unit, factor in (("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)):
        if b >= factor:
            return f"{b / factor:.3g} {unit}"
    return f"{b} B"


def fmt_bytes(b):
    return "" if b is None else f"{int(b):,}"


def summary(values, unit="ms"):
    v = [x for x in map(num, values) if x is not None]
    if not v:
        return "–"
    med = statistics.median(v)
    if unit == "ms" and med >= 1000:
        s = f"{med / 1000:.2f} s"
        rng = f" [{min(v) / 1000:.2f}–{max(v) / 1000:.2f}]" if len(v) > 1 else ""
    else:
        s = f"{med:.0f} {unit}"
        rng = f" [{min(v):.0f}–{max(v):.0f}]" if len(v) > 1 else ""
    return s + rng


def table(header, body):
    out = ["| " + " | ".join(header) + " |", "|" + "|".join("---" for _ in header) + "|"]
    out += ["| " + " | ".join(str(c) for c in r) + " |" for r in body]
    return "\n".join(out)


def variants_in():
    found = {p.name for d in DIRS for p in d.iterdir() if p.is_dir() and p.name in VARIANT_ORDER}
    return sorted(found, key=VARIANT_ORDER.index)


def write_section(variants):
    data = {v: rows(Path(v) / "write" / "write.csv") for v in variants}
    if not any(data.values()):
        return None
    out = ["## Write path and time to confirmation",
           "Time to confirmation = from the start of `walrus store` until the certify transaction on Sui "
           "finished (the blob is officially stored). For ks, pruning runs after that: *time to pruned* is "
           "from the start of the store until every node answered the prune request. Store wall time "
           "includes process start-up and, for ks, the pruning.", ""]
    sizes = sorted({int(r["size_bytes"]) for rs in data.values() for r in rs})
    body = []
    for size in sizes:
        for v in variants:
            rs = [r for r in data[v] if int(r["size_bytes"]) == size and r["roundtrip"] != "FAILED"]
            if not rs:
                continue
            failed = sum(1 for r in data[v] if int(r["size_bytes"]) == size and r["roundtrip"] != "OK")
            fallback = sum(int(r["read_fallback"] or 0) > 0 for r in rs)
            body.append([fmt_size(size), v,
                         summary(r["to_certified_ms"] for r in rs),
                         summary(r["upload_cert_ms"] for r in rs),
                         summary(r["register_ms"] for r in rs),
                         summary(r["certify_ms"] for r in rs),
                         summary(r["prune_ms"] for r in rs),
                         summary(r["to_pruned_ms"] for r in rs),
                         summary(r["store_wall_ms"] for r in rs),
                         summary(r["read_wall_ms"] for r in rs),
                         f"{fallback}/{len(rs)}",
                         ", ".join(sorted({r["pruned_nodes"] for r in rs if r["pruned_nodes"]})) or "–",
                         failed or ""])
    out.append(table(["size", "variant", "to confirmation", "upload→cert", "register", "certify",
                      "prune", "to pruned", "store wall", "read", "read fallback", "nodes pruned",
                      "failures"], body))
    return "\n".join(out)


def storage_section(variants):
    theory, blobs, disk = [], defaultdict(list), defaultdict(list)
    for v in variants:
        base = Path(v) / "storage"
        theory += rows(base / "storage-theory.csv")
        blobs[v] = rows(base / "storage-blobs.csv")
        disk[v] = rows(base / "storage-disk.csv")
    if not theory and not any(blobs.values()):
        return None
    out = ["## Storage", ""]
    if theory:
        seen, body = set(), []
        for r in theory:
            key = (r["n_shards"], r["size_bytes"])
            if key in seen:
                continue
            seen.add(key)
            size = int(r["size_bytes"])
            full, ks = int(r["full_bytes"]), int(r["ks_bytes"])
            body.append([fmt_size(size), r["n_shards"], r["symbol_size"], fmt_bytes(r["primary_sliver"]),
                         fmt_bytes(r["secondary_sliver"]), fmt_bytes(full), f"{full / size:.1f}x",
                         fmt_bytes(ks), f"{ks / size:.1f}x", r["ks_saving_pct"] + "%"])
        out += ["### Theory (from the encoding parameters)",
                "Full RS2 = every node keeps primary + secondary slivers; KS = primaries pruned. "
                "Metadata is counted once per node.", "",
                table(["blob", "shards", "symbol B", "primary sliver B", "secondary sliver B",
                       "full RS2 B", "expansion", "KS B", "expansion", "saving"], body), ""]
    if any(blobs.values()):
        per = defaultdict(lambda: defaultdict(lambda: [0, 0, 0, 0]))
        for v, rs in blobs.items():
            for r in rs:
                t = per[(int(r["size_bytes"]), v)][r["blob_id"]]
                for i, c in enumerate(("primary_bytes", "secondary_bytes", "metadata_bytes", "total_bytes")):
                    t[i] += int(r[c] or 0)
        theory_by_size = {int(r["size_bytes"]): r for r in theory}
        body = []
        for (size, v), by_blob in sorted(per.items(), key=lambda kv: (kv[0][0], VARIANT_ORDER.index(kv[0][1]))):
            p, s, m, tot = (statistics.median(x[i] for x in by_blob.values()) for i in range(4))
            t = theory_by_size.get(size)
            expected = int(t["ks_bytes"] if v == "ks" else t["full_bytes"]) if t else None
            body.append([fmt_size(size), v, fmt_bytes(p), fmt_bytes(s), fmt_bytes(m), fmt_bytes(tot),
                         f"{tot / size:.1f}x", f"{tot / expected:.3f}" if expected else "–"])
        out += ["### In practice (bytes the nodes actually serve per blob)",
                "Summed over all nodes; sliver bytes include ~6-7 B of BCS framing each, so measured/theory "
                "is slightly above 1.", "",
                table(["blob", "variant", "primary B", "secondary B", "metadata B", "total B", "expansion",
                       "measured/theory"], body), ""]
    if any(disk.values()):
        body = []
        for v, rs in disk.items():
            per_pass = defaultdict(lambda: defaultdict(int))
            for r in rs:
                per_pass[r["_pass"]][r["when"]] += int(r["disk_bytes"])
            for p, tot in sorted(per_pass.items()):
                b = tot.get("before", 0)
                body.append([v, p, fmt_bytes(b), f"+{tot.get('after_store', 0) - b:,}",
                             f"+{tot.get('after_settle', 0) - b:,}"])
        out += ["### Disk (RocksDB directories of all nodes)",
                "Growth while the storage suite ran. Coarse: includes WAL, event and metadata tables, and "
                "RocksDB only frees deleted primaries when it compacts.", "",
                table(["variant", "pass", "before", "after stores", "after settle"], body)]
    return "\n".join(out)


def faults_section(variants):
    body = []
    for v in variants:
        for r in rows(Path(v) / "faults" / "faults.csv"):
            body.append([v, r["_pass"], r["nodes_down"], f"{r['shards_up']}/{r['n_shards']}",
                         "OK" if r["read_ok"] == "1" else "FAIL", r["read_ms"],
                         "yes" if int(r["read_fallback"] or 0) else "",
                         "OK" if r["store_ok"] == "1" else "FAIL", r["store_ms"], r["prune_result"]])
    if not body:
        return None
    return "\n".join(["## Fault tolerance",
                      "Nodes stopped one at a time. The read is of a blob stored with all nodes up (pruned "
                      "for ks); the store is of a new blob. Reads need n-2f primaries, or n-f secondaries "
                      "once pruned; stores need n-f shards; pruning needs all n.", "",
                      table(["variant", "pass", "nodes down", "shards up", "read", "read ms", "secondary fallback",
                             "store", "store ms", "prune"], body)])


def repair_section(variants):
    body = []
    for v in variants:
        for r in rows(Path(v) / "repair" / "repair.csv"):
            body.append([v, r["_pass"], r["mode"], r["label"], r["prune_at_store"].replace(";", " "), r["pairs"],
                         r["primary_recovered_s"] or "never", r["secondary_recovered_s"] or "never",
                         f"{r['final_primary']}/{r['pairs']}", f"{r['final_secondary']}/{r['pairs']}"])
    if not body:
        return None
    return "\n".join(["## Recovery of a node's slivers",
                      "Seconds until the node stored every primary / secondary sliver of the pairs it owns "
                      "(\"never\" = not within the timeout). A pruned blob's secondaries can't be "
                      "recovered because that needs the other nodes' primaries.", "",
                      table(["variant", "pass", "mode", "blob", "prune at store", "pairs", "primaries back (s)",
                             "secondaries back (s)", "final primaries", "final secondaries"], body)])


def decode_section():
    rs = rows(Path("decode*") / "decode.csv")
    if not rs:
        return None
    to_ms = {"ns": 1e-6, "µs": 1e-3, "us": 1e-3, "ms": 1.0, "s": 1000.0}
    by = defaultdict(dict)
    for r in rs:
        by[(int(r["n_shards"]), r["check"], size_key(r["size"]))][r["axis"]] = float(r["time_mid"]) * to_ms.get(r["unit"], float("nan"))
    body = []
    for (n, check, size), v in sorted(by.items()):
        p, s = v.get("primary"), v.get("secondary")
        body.append([n, fmt_size(size), check, f"{p:.3f}" if p else "–", f"{s:.3f}" if s else "–",
                     f"{s / p:.2f}x" if p and s else "–"])
    return "\n".join(["## Client decode time (Criterion, offline)",
                      "Decoding from the minimum number of primary slivers (normal read) vs secondary "
                      "slivers (read after pruning). Same code in both variants. A primary decode uses n-2f slivers "
                      "of k_s symbols, a secondary decode n-f slivers of k_p symbols.", "",
                      table(["shards", "blob", "check", "primary ms", "secondary ms", "secondary/primary"], body)])


def resources_section():
    body = []
    for r in rows(Path("resources.csv")):
        c0, c1 = num(r["cpu_s_before"]), num(r["cpu_s_after"])
        body.append([r["variant"], r["_pass"], r["suite"], r["wall_s"], f"{c1 - c0:.0f}" if c0 is not None and c1 is not None else "–",
                     f"{int(r['rss_kb_after'] or 0) // 1024}"])
    if not body:
        return None
    return "\n".join(["## Node resources per suite",
                      "CPU seconds used by all walrus-node processes during the suite, and their total "
                      "resident memory at the end.", "",
                      table(["variant", "pass", "suite", "wall s", "node CPU s", "node RSS MiB"], body)])


def size_key(label):
    units = {"B": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30}
    for unit in ("KiB", "MiB", "GiB", "B"):
        if label.endswith(unit):
            return int(float(label[: -len(unit)]) * units[unit])
    return int(label)


def consistency_section(variants):
    if len(DIRS) < 2:
        return None
    out = ["## Consistency across passes",
           "Each pass is a fresh chain and deployment. Medians per pass for the 1 MiB blob, and the fault "
           "thresholds, should agree if the results are reproducible.", ""]
    body = []
    for v in variants:
        w = [r for r in rows(Path(v) / "write" / "write.csv") if r["size_bytes"] == "1048576" and r["roundtrip"] == "OK"]
        f = rows(Path(v) / "faults" / "faults.csv")
        for p in range(1, len(DIRS) + 1):
            wp = [r for r in w if r["_pass"] == p]
            fp = [r for r in f if r["_pass"] == p]
            last_store = min((int(r["shards_up"]) for r in fp if r["store_ok"] == "1"), default=None)
            last_read = min((int(r["shards_up"]) for r in fp if r["read_ok"] == "1"), default=None)
            if not wp and not fp:
                continue
            body.append([v, p, summary(r["to_certified_ms"] for r in wp), summary(r["prune_ms"] for r in wp),
                         summary(r["read_wall_ms"] for r in wp), last_store or "–", last_read or "–"])
    out.append(table(["variant", "pass", "to confirmation (1 MiB)", "prune", "read",
                      "fewest shards up with store OK", "fewest shards up with read OK"], body))
    return "\n".join(out)


def main():
    DIRS.extend(Path(a) for a in (sys.argv[1:] or ["."]))
    variants = variants_in()
    print("# Walrus vs KS pruning: benchmark report\n\nFolders: " + ", ".join(f"`{d}`" for d in DIRS) + "  ")
    for d in DIRS:
        meta = d / "meta.txt"
        if meta.is_file():
            print("```\n" + meta.read_text().strip() + "\n```")
    print("\nVariants: **upstream** = original Walrus; **ks-off** = the fork without pruning (cost of the "
          "code alone); **ks** = the fork with nodes pruning and `walrus store` pruning automatically.\n")
    for section in (write_section(variants), storage_section(variants), faults_section(variants),
                    repair_section(variants), decode_section(), consistency_section(variants),
                    resources_section()):
        if section:
            print(section + "\n")


if __name__ == "__main__":
    main()
