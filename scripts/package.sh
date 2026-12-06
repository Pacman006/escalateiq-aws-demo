#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
python="${PYTHON_BIN:-.venv/bin/python}"
mkdir -p build
"$python" - <<'PY'
from pathlib import Path
import subprocess
import sys
import tempfile
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

root = Path.cwd()
build = root / "build"
with tempfile.TemporaryDirectory(prefix="package-", dir=build) as staging:
    staging = Path(staging)
    vendor = staging / "vendor"
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "--disable-pip-version-check", "--no-compile",
         "--only-binary", ":all:", "-r", str(root / "src" / "requirements.txt"), "--target",
         str(vendor)],
        check=True,
    )
    for function in ("ingest", "worker"):
        entries = {}
        for folder, base in ((vendor, vendor), (root / "src" / "common", root / "src"),
                             (root / "src" / function, root / "src")):
            for path in folder.rglob("*"):
                name = path.relative_to(base)
                if not path.is_file() or "__pycache__" in name.parts:
                    continue
                if name.parts[0] in {"bin", "Scripts"}:
                    continue
                # pip records generated script hashes and installation details in these files.
                if name.parts[0].endswith(".dist-info") and name.name in {
                    "RECORD", "INSTALLER", "REQUESTED",
                }:
                    continue
                entries[name.as_posix()] = path

        archive = staging / f"{function}.zip"
        with ZipFile(archive, "w", compression=ZIP_DEFLATED, compresslevel=9) as output:
            for name, path in sorted(entries.items()):
                info = ZipInfo(name, (1980, 1, 1, 0, 0, 0))
                info.create_system = 3
                info.external_attr = 0o100644 << 16
                output.writestr(info, path.read_bytes(), ZIP_DEFLATED, compresslevel=9)
        archive.replace(build / archive.name)
        print(f"Built build/{archive.name}")
PY
