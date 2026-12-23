"""Isolated 0.4.0 stand-in. Uses synthetic settings and credentials only."""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import check_handoff as gate


def test():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        settings, credential, candidate = [root / p for p in ("v0-settings", "v0-key", "v1-state")]
        settings.write_text("A")
        credential.write_text("A-test-key")
        candidate.write_text("isolated")
        evidence = dict.fromkeys(gate.REQUIRED, True)
        form = {"phase": "before_open", "baseline": "85a4653", "evidence": evidence}

        def check(expected):
            path = root / "facts.json"
            path.write_text(json.dumps(form))
            result = subprocess.run([sys.executable, gate.__file__, path], capture_output=True)
            assert result.returncode == expected, result.stdout

        check(0)
        for fact in gate.REQUIRED:
            for value in (False, None, 1, "true"):
                assert gate.examine({**form, "evidence": {**evidence, fact: value}}) == [fact]
            assert gate.examine({**form, "evidence": {k: True for k in evidence if k != fact}})
        form["phase"] = "active"
        check(1)
        form["phase"] = "before_open"
        old = root / "another-installation"
        old.mkdir()
        subprocess.run([sys.executable, "-c",
                        "from pathlib import Path\n"
                        "Path('../v0-settings').write_text('B')\n"
                        "Path('../v0-key').write_text('B-test-key')"], cwd=old, check=True)
        evidence["legacy_settings_unchanged"] = settings.read_text() == "A"
        evidence["legacy_credential_revalidated"] = credential.read_text() == "A-test-key"
        check(1)
        evidence["no_unrepresentable_revocations"] = False
        settings.write_text("A")
        credential.write_text("A-test-key")
        evidence["legacy_settings_unchanged"] = evidence["legacy_credential_revalidated"] = True
        check(1)
        assert candidate.read_text() == "isolated"
        print("PASS before-open handoff, changed credential, revocation, active and incomplete evidence")


if __name__ == "__main__":
    test()
