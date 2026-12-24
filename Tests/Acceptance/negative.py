"""Check a completed, trusted local run and mutate only private copies."""
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

report = Path(__file__).with_name("report.py").resolve()
source = Path(sys.argv[1]).resolve()


def run(folder, *options):
    return subprocess.run([sys.executable, str(report), str(folder / "verify.log"),
                           "--evidence", str(folder), *options], capture_output=True, text=True)


original = run(source)
original.check_returncode()
matrix = json.loads(original.stdout)
strict = run(source, "--require-complete")
if strict.returncode != int(bool(matrix["pending"])) or strict.stdout != original.stdout:
    raise SystemExit("Inconsistent release gate")
print("Validated local results", matrix["counts"], "pending", matrix["pending"])

with tempfile.TemporaryDirectory() as folder:
    work = Path(folder) / "negative"
    shutil.copytree(source, work)

    def check(name, before, after, message):
        target = work / name
        data = target.read_bytes()
        if before not in data or before == after:
            raise SystemExit(f"Missing control input {name}")
        target.write_bytes(data.replace(before, after, 1))
        result = run(work)
        if result.returncode != 1 or message not in result.stderr:
            raise SystemExit(f"Expected rejection for {name} {message}, got {result.stderr}")
        target.write_bytes(data)
        print("PASS rejected", name, message)

    check("panel.log", b"arm64 --panel-test exit=0", b"arm64 --panel-test exit=21", "Incomplete foreground")
    check("bundles.log", b"PASS original command lookup", b"FAIL original command lookup", "Missing bundles.log")
    check("bundles.log", b"PASS packaged companion", b"FAIL packaged companion", "Missing bundles.log")
    check("pressure.log", b"G2 full accepted", b"G2 full missing", "Missing pressure.log")
    timings = re.search(rb"G2 full accepted ms \(n=30\) P50/P95/max [0-9./]+", (work / "pressure.log").read_bytes())
    check("pressure.log", timings[0], b"G2 full accepted ms (n=30) P50/P95/max 1/251/252", "Failed G2 stop threshold")
    check("pipeline.json", matrix["candidate"][:7].encode(), b"invalid", "Incomplete media coverage")
    check("load.log", b"peak ratio ", b"peak ratio 9", "Invalid media peak ratio")
    check("preview/detail.png", (work / "preview/detail.png").read_bytes(),
          (work / "preview/list.png").read_bytes(), "Repeated SDK screens")
