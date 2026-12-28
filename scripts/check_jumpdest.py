"""Verify that the Swift JUMPDEST tests reject three source mutations."""
from pathlib import Path
import shutil
import subprocess
import tempfile


def run(root, mutant=None):
    result = subprocess.run(["swift", "test", "-j", "4", "--filter", "JumpdestTests"],
                            cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if mutant is None:
        if result.returncode or "Executed 3 tests, with 0 failures" not in result.stdout:
            raise SystemExit(result.stdout[-3000:])
        print("passed JUMPDEST baseline")
    elif result.returncode != 1 or "JumpdestTests.swift:" not in result.stdout or "XCTAssert" not in result.stdout:
        raise SystemExit(f"{mutant} survived or failed unexpectedly: {result.stdout[-3000:]}")
    else:
        print(f"rejected mutant: {mutant}")


mutants = {
    "omit PUSH32 at distance 32": ("Swift.min(pc, 32)", "Swift.min(pc, 31)"),
    "exclude last payload byte": ("byte >= 0x5F + distance", "byte > 0x5F + distance"),
    "scan too early": ("steps == 64", "steps == 63"),
}
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    for directory in ("Sources", "Tests"):
        shutil.copytree(directory, root / directory)
    shutil.copy("Package.swift", root)
    run(root)
    path = root / "Sources/GuillotineEVM/State.swift"
    source = path.read_text()
    for label, (old, new) in mutants.items():
        if source.count(old) != 1:
            raise SystemExit(f"refresh mutation site: {label}")
        path.write_text(source.replace(old, new))
        run(root, label)
