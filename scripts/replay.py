"""Reproduce Core in an offline, two-crate workspace without any host inputs."""
import os, pathlib, re, shutil, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[1]
names = ["duplix-types", "duplix-core"]
allowed = set(names + "base64 serde serde_core serde_derive serde_json itoa memchr zmij proc-macro2 unicode-ident quote syn unicode-segmentation".split())
with tempfile.TemporaryDirectory() as directory:
    path = pathlib.Path(directory)
    (path / "Cargo.toml").write_text('[workspace]\nmembers=["crates/*"]\nresolver="3"\n')
    for name in names:
        src = root / "crates" / name
        for file in (src / "src").rglob("*.rs"):
            if re.search(r'\b(unsafe|extern|thread_local|static mut|SystemTime|Instant|RandomState|rand|tokio|include_bytes)\b|\b(std|core)::(env|fs|net|io|time|process|thread|sync)|\b(env|option_env)!', file.read_text(encoding="utf-8").replace("unsafe_code","")):
                raise SystemExit(f"Inspect impure dependency: {file}")
        shutil.copytree(src, path / "crates" / name)
    lock = (root / "Cargo.lock").read_text().split("[[package]]")
    (path / "Cargo.lock").write_text("[[package]]".join([lock[0]] + [p for p in lock[1:] if re.search(r'name = "([^"]+)"',p)[1] in allowed]))
    for tz in ["UTC", "Asia/Shanghai"]:
        subprocess.run(["cargo","test","--frozen","--all-features","--quiet"],cwd=path,
                       env=dict(os.environ,TZ=tz),check=True)
