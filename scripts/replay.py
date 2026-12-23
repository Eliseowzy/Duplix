"""Build and run the decision kernel in an offline two-crate workspace."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CRATES = ["duplix-types", "duplix-core"]
ALLOWED = set(CRATES + """
base64 serde serde_core serde_derive serde_json itoa memchr zmij proc-macro2
unicode-ident quote syn unicode-segmentation
""".split())
# A deliberately narrow allowlist for std paths. Reject grouped imports of
# std itself too, which otherwise let env or fs slip past a substring match.
IMPURE = re.compile(
    r"\b(unsafe|extern|thread_local|static\s+mut|SystemTime|Instant|RandomState|rand|tokio)\b"
    r"|\b(std|core)\b(?!\s*::\s*(collections|mem)\s*::)"
    r"|\b(env|option_env|include|include_bytes|include_str|print|println|eprint|eprintln|dbg)\s*!"
    r"|#\s*\[\s*(path|repr\s*\(\s*C|link)\b"
)


def check_source(source):
    # The sole compiled resource is the versioned local tool schema.
    code = source.replace('include_str!("tools.json")', "")
    code = re.sub(r"(?m)^\s*//.*$", "", code)
    return IMPURE.search(code)


def audit(workspace):
    for negative in ("use std::{env, fs};", "std::time::Instant::now()", "include_bytes!(path)",
                     "use std as sys;", 'extern "C" {}', "println!(x)", "#[repr(C)]"):
        if not check_source(negative):
            raise SystemExit("purity guard failed its own negative controls")
    for name in CRATES:
        source = ROOT / "crates" / name
        if (source / "build.rs").exists():
            raise SystemExit(f"Host build script in {name}")
        for file in (source / "src").rglob("*.rs"):
            match = check_source(file.read_text(encoding="utf-8"))
            if match:
                raise SystemExit(f"Inspect impure dependency {file}: {match[0]}")
        shutil.copytree(source, workspace / "crates" / name)
    entries = (ROOT / "Cargo.lock").read_text(encoding="utf-8").split("[[package]]")
    filtered = [p for p in entries[1:] if re.search(r'name = "([^"]+)"', p)[1] in ALLOWED]
    (workspace / "Cargo.lock").write_text("[[package]]".join(entries[:1] + filtered), encoding="utf-8")
    metadata = json.loads(subprocess.check_output(
        ["cargo", "metadata", "--all-features", "--format-version", "1", "--frozen"], cwd=workspace))
    for package in metadata["packages"]:
        if package["name"] not in ALLOWED or (not package["source"] and package["name"] not in CRATES):
            raise SystemExit("unexpected dependency " + package["name"])
    print("Offline graph:", sorted(p["name"] for p in metadata["packages"]), flush=True)


with tempfile.TemporaryDirectory() as directory:
    path = Path(directory)
    (path / "Cargo.toml").write_text('[workspace]\nmembers=["crates/*"]\nresolver="3"\n', encoding="utf-8")
    audit(path)
    for zone in ["UTC", "Asia/Shanghai"]:
        print("Replay", zone, flush=True)
        subprocess.run(["cargo", "test", "--frozen", "--all-features", "--quiet"], cwd=path,
                       env=dict(os.environ, TZ=zone), check=True)
