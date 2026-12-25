"""Check the recorded acceptance matrix against the completed local run."""
import argparse
import collections
import json
from pathlib import Path
import re
import struct
import zlib


def preview_alpha(file):
    """The SDK renders intensity in alpha. A solid RGB plane alone proves nothing."""
    width, height = 576, 288
    raw = file.read_bytes()
    if (not raw.startswith(b"\x89PNG\r\n\x1a\n") or raw[12:16] != b"IHDR"
            or raw[16:29] != struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)):
        raise SystemExit(f"Invalid preview {file.name}")
    offset, compressed = 8, bytearray()
    while offset < len(raw):
        size = int.from_bytes(raw[offset:offset + 4], "big")
        end = offset + 8 + size
        chunk = raw[offset + 4:end]
        if end + 4 > len(raw) or zlib.crc32(chunk) != int.from_bytes(raw[end:end + 4], "big"):
            raise SystemExit(f"Invalid PNG checksum {file.name}")
        if chunk[:4] == b"IDAT":
            compressed.extend(chunk[4:])
        offset = end + 4
    stride = 1 + width * 4
    decoder = zlib.decompressobj()
    data = decoder.decompress(compressed, stride * height + 1)
    if not decoder.eof or len(data) != stride * height or chunk[:4] != b"IEND":
        raise SystemExit(f"Invalid PNG data {file.name}")
    mask = bytearray()
    prior = bytearray(width)
    for start in range(0, len(data), stride):
        mode = data[start]
        if mode > 4:
            raise SystemExit(f"Invalid PNG filter {file.name}")
        row = bytearray(data[start + 4:start + stride:4])
        for x, value in enumerate(row):
            left = row[x - 1] if x else 0
            up = prior[x]
            corner = prior[x - 1] if x else 0
            if mode == 4:
                prediction = left + up - corner
                delta = min((left, up, corner), key=lambda p: abs(prediction - p))
            else:
                delta = (0, left, up, (left + up) // 2)[mode]
            row[x] = (value + delta) % 256
        mask.extend(row)
        prior = row
    if min(mask) == max(mask):
        raise SystemExit(f"Empty SDK screen {file.name}")
    return bytes(mask)



root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser()
parser.add_argument("log", type=Path)
parser.add_argument("--require-complete", action="store_true", help="fail on pending numbered rows")
parser.add_argument("--evidence", type=Path, help="also verify the supplemental evidence directory")
args = parser.parse_args()
doc = (root / "spec/08-acceptance.md").read_text()
log = args.log.read_text()
expected = set()
for prefix, count, width in [
    ("ARCH-", 5, 3), ("INV-", 20, 3), ("EVAL-", 11, 3), ("ADAPT-", 13, 3),
    ("EXEC-", 9, 2), ("EVAL-", 8, 2), ("ADAPT-", 11, 2),
    ("EXEC-S", 10, 2), ("EVAL-S", 5, 2), ("ADAPT-S", 6, 2), ("X", 20, 2)
]:
    expected.update(f"{prefix}{i:0{width}d}" for i in range(1, count + 1))
matrix = {}
for key, status, note in re.findall(r"^\| ([^|\n]+) \| (通过|证据不足|不适用|不通过) \| ([^|\n]+) \|$", doc, re.M):
    for item in key.split("、"):
        if item in matrix or (status == "不适用" and item not in {"EXEC-09", "ADAPT-08", "ADAPT-09", "ADAPT-11", "ADAPT-009"}):
            raise SystemExit(f"Invalid status or duplicate {item}")
        matrix[item] = {"status": status, "evidence": note}
if set(matrix) != expected:
    raise SystemExit(f"Missing or unexpected records {set(matrix) ^ expected}")
for marker in ["ALL LINT AND CONTRACT CHECKS PASSED.", "Replay UTC", "Replay Asia/Shanghai",
               "PASS before-open handoff", "PASS stale session", "PASS late recipient requests 1",
               "PASS retry recipient requests 2", "G2 saturated stop", "clock_discontinuities_and_duplicate_time",
               "second_authorized_client_must_reconcile_before_new_run",
               "report_revisions_comparison_adoption_and_rollback_at_27_28_29",
               "retryRequiresAnUnexpiredOriginalCommandAndSafeReceipt() passed",
               "staleSettingsEditorCannotRebaseOntoAnotherApproval() passed",
               "asyncCommitChecksInputBeforeAndAfterDispatch() passed",
               "priority_fifo_timeout_and_close_wake",
               "checklistApprovalAffectsOnlyNewReviewRuns() passed",
               "guardedDesktopAdoptionSurvivesRollbackWithoutReusingOldGeneration() passed", "recordingAndInterpretationKeepTheOldBatchStopped() passed"]:
    if marker not in log:
        raise SystemExit(f"Missing local result {marker}")
# Count each suite once. Exclude the offline replays, subprocesses and doc tests.
groups = re.split(r"^\s*Running (?:unittests |tests/)|^\s*Doc-tests ", log, flags=re.M)
rust = 0
for part in groups[1:]:
    results = re.findall(r"^test result: ok\. (\d+) passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;", part, re.M)
    if results:
        rust += int(results[-1])
swift = sum(map(int, re.findall(r"Test run with (\d+) tests in \d+ suites passed", log)))
node = sum(map(int, re.findall(r"^ℹ pass (\d+)", log, re.M)))
candidate = re.search(r"代码为 `([a-f0-9]{40})`", doc)[1]
if (rust, swift, node) != (64, 141, 9) or log.count("ALL LINT AND CONTRACT CHECKS PASSED.") != 1:
    raise SystemExit(f"Incomplete or unexpected frozen suite results {rust}, {swift}, {node}")
checked = []
if args.evidence:
    evidence = args.evidence
    checks = {
        "bundles.log": [f"Duplix-embedded-{candidate[:7]}-universal strict signature",
                        "Duplix-baseline-85a4653-universal strict signature",
                        "arm64 runtime PASS", "x86_64 runtime PASS", "unchanged database",
                        "PASS original command lookup, rejected wrong command",
                        "PASS packaged companion, no approval no work"],
        "demo.log": ["G2 submission", "changed target, zero virtual writes", "PASS paired Mac and G2"],
        "increment.log": ["PASS archive change relink"],
        "pressure.log": ["G2 full visible", "G2 full accepted", "G2 full clean", "ℹ pass 1", "ℹ fail 0"],
        "pipeline.log": ["PASS detected forced JPEG copy and unchanged content",
                         "PASS per-frame delivery, stage counts, baseline parity and negative controls"],
        "bridge.log": ["PASS matching ABI borrow, reply and release counts"],
        "rust-extra.log": ["saturated_close_fences_waiters_and_task ... ok",
                           "checkpoint=journal-no-start last_revision=4 recipient=0", "local block through snapshot"],
    }
    for name, markers in checks.items():
        body = (evidence / name).read_text()
        for marker in markers:
            if marker not in body:
                raise SystemExit(f"Missing {name} result {marker}")
        checked.append(name)
    stages = ["idle", "detail", "list", "local", "prompt", "selection", "stopped"]
    if len({preview_alpha(evidence / "preview" / f"{stage}.png") for stage in stages}) != len(stages):
        raise SystemExit("Repeated SDK screens")
    for group, body in [("stop acceptance", log), ("full accepted", (evidence / "pressure.log").read_text())]:
        rows = re.findall(rf"G2 {group} ms \(n=30\) P50/P95/max ([0-9.]+)/([0-9.]+)/([0-9.]+)", body)
        if len(rows) != 1:
            raise SystemExit(f"Missing G2 timing {group}")
        median, p95, maximum = map(float, rows[0])
        if not 0 <= median <= p95 <= maximum < 1000 or p95 >= 250:
            raise SystemExit(f"Failed G2 stop threshold {group}")
    checked.append("G2 stop latency")
    checked.append("preview")
    load = (evidence / "load.log").read_text()
    ratio = re.search(r"^peak ratio ([0-9.]+)$", load, re.M)
    if not ratio or not 0 < float(ratio[1]) <= 1.20:
        raise SystemExit("Invalid media peak ratio")
    for mode in ["idle", "media", "journal", "full", "saturated"]:
        for op in ["start", "voiceBlock", "stop", "cleanup", "mainTickDelay"]:
            pattern = rf"^{mode} {op} ms \(n=30\) P50/P95/max ([0-9.]+)/([0-9.]+)/([0-9.]+)$"
            samples = re.findall(pattern, load, re.M)
            if len(samples) != 1:
                raise SystemExit(f"Expected one load result {mode} {op}")
            median, p95, maximum = map(float, samples[0])
            if not 0 <= median <= p95 <= maximum < 50 or (op != "mainTickDelay" and p95 >= 10):
                raise SystemExit(f"Failed threshold {mode} {op}")
    checked.append("load.log")
    # Foreground acceptance must use default application delivery in both
    # slices of the exact archive that passed the package checks.
    name = f"Duplix-embedded-{candidate[:7]}-universal.zip"
    hashes = (evidence / "SHA256SUMS").read_text().splitlines()
    digests = [row.split()[0] for row in hashes if row.endswith("  " + name)]
    if len(digests) != 1 or not re.fullmatch("[a-f0-9]{64}", digests[0]):
        raise SystemExit("Missing candidate digest")
    if f"{digests[0]}  {name}" not in (evidence / "bundles.log").read_text().splitlines():
        raise SystemExit("Panel archive does not match the package test")
    panel = (evidence / "panel.log").read_text().splitlines()
    passed = "PASS history, select all, pointer, glow, result cards and reset"
    if (not panel or panel[0] != f"verified {digests[0]}" or panel.count(passed) != 2
            or any("Window responder only" in line or "No key panel" in line for line in panel)
            or [line for line in panel if "--panel-test" in line] !=
               ["arm64 --panel-test exit=0", "x86_64 --panel-test exit=0"]):
        raise SystemExit("Incomplete foreground panel evidence")
    checked.append("panel.log")
    media = json.loads((evidence / "pipeline.json").read_text())
    versions = ["85a4653", candidate[:7]]
    modes = ["qwen", "gemini", "openai", "chat", "responses"]
    groups = {(g["version"], g["mode"]): g for g in media["groups"]}
    if (media["count"] != 120 or len(media["groups"]) != 10 or
            set(groups) != {(v, m) for v in versions for m in modes}):
        raise SystemExit("Incomplete media coverage")
    for route in modes:
        old, new = (groups[v, route] for v in versions)
        rows = new["rows"]
        audio = route in ("qwen", "gemini", "openai")
        if (len(rows) != 120 or old["rows"] != rows or old["patterns"] != new["patterns"]
                or len({r["jpegSHA256"] for r in rows}) != 120
                or len({r["audioSHA256"] for r in rows}) != (120 if audio else 1)
                or {r["pattern"] for r in rows} != set(range(len(new["patterns"])))):
            raise SystemExit(f"Unmatched media receipts {route}")
        for row in rows:
            if (not re.fullmatch("[a-f0-9]{64}", row["jpegSHA256"]) or not 50000 < row["bytes"] <= 180000
                    or not re.fullmatch("[a-f0-9]{64}" if audio else "-", row["audioSHA256"])):
                raise SystemExit(f"Invalid media receipt {route}")
        for pattern in new["patterns"]:
            if bool(pattern["sound"]) != audio:
                raise SystemExit(f"Unexpected audio coverage {route}")
            for stream in filter(None, [pattern["picture"], pattern["sound"]]):
                stages = stream["stages"]
                copies = [s for s in stages.values() if s["kind"].startswith("copy")]
                converted = [s for s in stages.values() if s["kind"].startswith("convert")]
                if (len(copies) != stream["copies"] or sum(s["n"] for s in copies) != stream["operations"]
                        or len(converted) != stream["conversions"]
                        or stages["hostTransfer"]["kind"] != "share" or stages["ffiInput"]["kind"] != "share"
                        or stages["swiftReply"]["kind"] != "copy"):
                    raise SystemExit(f"Invalid media counts {route}")
    if (media["control"]["stages"]["hostTransfer"]["kind"] != "copy" or
            media["control"]["copies"] != groups[candidate[:7], "qwen"]["patterns"][0]["picture"]["copies"] + 1):
        raise SystemExit("Forced JPEG copy undetected")
    checked.append("pipeline.json")
pending = [k for k, v in matrix.items() if v["status"] in {"证据不足", "不通过"}]
print(json.dumps({
    "candidate": candidate,
    "scope": "macOS synthetic, not a release approval",
    "supplemental_checks": checked,
    "tests": {"rust": rust, "swift": swift, "node": node},
    "counts": collections.Counter(v["status"] for v in matrix.values()),
    "pending": pending, "items": matrix
}, ensure_ascii=False, indent=2))
if args.require_complete and pending:
    raise SystemExit(1)
