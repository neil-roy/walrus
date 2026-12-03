"""Annotate a `walrus store` debug log (and optionally node logs) with the write-path steps.

Usage (normally called by research/write-path.sh):
    python3 -I research/annotate_write_path.py CLIENT_LOG [NODE_LOG ...]

CLIENT_LOG must come from a store run with
    RUST_LOG=walrus_sdk=debug,walrus_core::encoding=debug,info
Node-side lines only appear if the nodes run with RUST_LOG=info,walrus_service::node=debug.
"""

import json
import re
import sys

# (step label, regex on the client log line, source file)
CLIENT_STEPS = [
    ("0 encoding config (n_shards, k_p, k_s)", r"creating new encoding config",
     "walrus-core/src/encoding/config.rs:468"),
    ("1 encode starts (no log line of its own)", r"storing \d+ files? on Walrus",
     "walrus-sdk/src/node_client.rs:3223 encode_blob -> walrus-core blob_encoding.rs:278 encode_with_metadata"),
    ("1 encode done / pipeline starts", r"selected store backend",
     "walrus-sdk/src/node_client.rs:2893 (encoding ran in spawn_blocking just before)"),
    ("1 encode: create encoder", r"creating new blob encoder",
     "walrus-core/src/encoding/blob_encoding.rs"),
    ("1 encode: RS over rows/cols", r"new\{symbol_size=\d+ n_source_symbols=\d+",
     "walrus-core/src/encoding/basic_encoding.rs"),
    ("1 encode: metadata + blob id", r"compute_metadata_from_symbol_hashes",
     "walrus-core/src/encoding/blob_encoding.rs"),
    ("2 status check (all nodes)", r"retrieved blob statuses",
     "walrus-sdk/src/node_client/store_pipeline.rs:84"),
    ("3 register on Sui", r"registering blob from scratch|finished registering blobs",
     "walrus-sdk/src/node_client/resource/owned_registration.rs + walrus-sui/src/client/owned_blob_ops.rs"),
    ("3b wait for nodes to see BlobRegistered", r"waiting to ensure that all storage nodes have seen",
     "walrus-sdk/src/node_client/store_pipeline.rs:524"),
    ("4 start distributed upload", r"starting distributed upload",
     "walrus-sdk/src/node_client.rs:1703 + walrus-sdk/src/uploader.rs"),
    ("   sliver write concurrency", r"computed sliver write concurrency",
     "walrus-sdk/src/config/communication_config.rs:423"),
    ("5 PUT metadata accepted by a node", r"finished storing metadata on node",
     "walrus-sdk/src/node_client/communication/node.rs:380"),
    ("6 PUT primary/secondary sliver", r"pair_index=SliverPairIndex\(\d+\) sliver_type=\w+",
     "walrus-sdk/src/node_client/communication/node.rs"),
    ("6 node finished all its slivers", r"store without confirmation succeeded",
     "walrus-sdk/src/node_client.rs:1785"),
    ("7 n-f shards reached (quorum event)", r"sending blob quorum reached event",
     "walrus-sdk/src/uploader.rs:281 (is_at_least_min_n_correct)"),
    ("7b tail window started", r"execute_time\{duration=[^ ]+ n_concurrent=\d+\}: walrus_sdk::utils: starting",
     "walrus-sdk/src/config/sliver_write_extra_time.rs (0.5 x t_quorum + 500ms)"),
    ("7b tail window ended", r"tail window completed",
     "walrus-sdk/src/uploader.rs:355"),
    ("8 GET signed confirmation", r"retrieving confirmation",
     "walrus-sdk/src/node_client/communication/node.rs:330"),
    ("9 confirmations -> certificate", r"finished sending blob data and collecting certificate",
     "walrus-sdk/src/node_client.rs:2153 confirmations_to_certificate"),
    ("9 certificate obtained", r"obtained \d+ blob certificate",
     "walrus-sdk/src/node_client/store_pipeline.rs:478"),
    ("10 certify_blob on Sui", r"finished certifying and extending blobs on Sui",
     "walrus-sdk/src/node_client/store_pipeline.rs:603 + walrus-sui owned_blob_ops.rs:684 certify_blobs"),
    ("   done", r"finished storing blobs",
     "walrus-service/src/client/cli/runner.rs (storing msg at :872)"),
]

NODE_STEPS = [
    ("N5 PUT metadata rejected (event not seen yet)", r"blob not registered and pending not allowed",
     "walrus-service/src/node.rs:3625 store_metadata"),
    ("N3 BlobRegistered event processed", r"BlobRegistered event received|Registered\(BlobRegistered",
     "walrus-service/src/node.rs:1708 + node/blob_event_processor.rs"),
    ("N6 store_sliver", r"store_sliver: resolved metadata",
     "walrus-service/src/node.rs:3723 store_sliver"),
    ("N6 sliver stored (HTTP 201)", r"sliver stored successfully",
     "walrus-service/src/node/server/routes.rs:311 put_sliver"),
    ("N8 sign storage confirmation", r"get_deletable_blob_confirmation|get_permanent_blob_confirmation",
     "walrus-service/src/node.rs:3781 compute_storage_confirmation"),
    ("N10 BlobCertified event processed", r"BlobCertified event received|Certified\(BlobCertified",
     "walrus-service/src/node.rs:1708 + node/blob_event_processor.rs:237"),
]

ANSI = re.compile(r"\x1b\[[0-9;]*m")
TS = re.compile(r"^(\d{4}-\d\d-\d\dT(\d\d:\d\d:\d\d\.\d+))Z")


def secs(hms):
    h, m, s = hms.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)


def main():
    client_log, node_logs = sys.argv[1], sys.argv[2:]
    events, blob_id = [], None
    for line in open(client_log, errors="replace"):
        line = ANSI.sub("", line)
        m = TS.match(line)
        if not blob_id:
            b = re.search(r"blob_id=([A-Za-z0-9_-]{43})", line)
            blob_id = b.group(1) if b else None
        if not m:
            continue
        for label, pat, src in CLIENT_STEPS:
            if re.search(pat, line):
                detail = ""
                # read fields from the event itself, not from enclosing spans like execute_time{duration=..}
                fields = line if label.startswith("7b tail window started") else re.split(r": walrus_[a-z_:]+: ", line)[-1]
                for key in ("reason:", "n_shards", "primary_source_symbols", "secondary_source_symbols", "duration", "sliver_len", "pair_index", "sliver_type", "node_index", "node"):
                    d = re.search(key + (r" (\S+)" if key.endswith(":") else r"=(\S+)"), fields)
                    if d:
                        detail += f" {key}={d.group(1)[:24]}"
                events.append((secs(m.group(2)), "client", label, detail.strip(), src))
                break
    if blob_id:
        for path in node_logs:
            name = path.rsplit("/", 1)[-1].replace(".log", "")
            for line in open(path, errors="replace"):
                if blob_id not in line:
                    continue
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                text = json.dumps(d)
                for label, pat, src in NODE_STEPS:
                    if re.search(pat, text):
                        f = d.get("fields", {})
                        detail = str(f.get("sliver_pair_index", "")).replace("SliverPairIndex", "pair")
                        events.append((secs(d["timestamp"][11:-1]), name, label, detail, src))
                        break
    if not events:
        print("no recognisable lines; was RUST_LOG=walrus_sdk=debug,walrus_core::encoding=debug,info set?")
        return
    events.sort(key=lambda e: e[0])
    t0 = events[0][0]
    print(f"blob_id: {blob_id}")
    print(f"{'t(ms)':>8}  {'who':<14} {'step':<44} {'detail':<46} source")
    last = None
    for t, who, label, detail, src in events:
        key = (who, label)
        # collapse long runs of identical sliver lines
        if key == last and label.startswith(("6 PUT", "N6", "8 GET")):
            continue
        last = key
        print(f"{(t - t0) * 1000:8.1f}  {who:<14} {label:<44} {detail[:46]:<46} {src}")


if __name__ == "__main__":
    main()
