"""Exercise the production lint in a throwaway copy. Never compile the injected source."""
import shutil
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory() as tmp:
    tree = Path(tmp)
    for source in ("Sources", "crates", "scripts", "spec", "Tests"):
        shutil.copytree(root / source, tree / source)
    lint = ["bash", "scripts/lint.sh", "--static"]
    subprocess.run(lint, cwd=tree, stdout=subprocess.DEVNULL, check=True)
    file = tree / "Sources/Duplix/Operator.swift"
    original = file.read_text()
    for guard, extra in [
        ("ax-enablement-guarded", "let flag = AXManualAccessibility"),
        ("ax-centralized", "AXUIElementSetAttributeValue(...)"),
        ("cgevent-post-centralized", "event.post(tap: .cghidEventTap)"),
        ("one-decision-loop", "let budget = TaskBudget()"),
        ("protocol-single-step", "let t = step(&state, input)"),
        ("no-stray-print", 'print("debug")'),
    ]:
        file.write_text(original + "\n" + extra + "\n")
        check = subprocess.run(lint, cwd=tree, text=True, capture_output=True)
        assert check.returncode and "LINT FAIL [" + guard + "]" in check.stderr, check.stderr
        print("PASS negative control", guard)
