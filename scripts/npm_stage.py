#!/usr/bin/env python3
"""Stage the npm package for cetas from the release dist and helper artifacts (stdlib only).

Usage:
  npm_stage.py --staging DIR --out DIR --version X.Y.Z

Inputs:
  - `cetas-js-dist.tar.gz` (platform-independent Node.js bundle built by release.yml)
  - `fuwabox-helper-darwin-arm64.tar.gz` and `fuwabox-helper-linux-x64.tar.gz`
    (Unix sandbox helpers; Windows skips local fuwabox in favor of fuwapod).
Output: one publishable directory — @posoco/cetas, whose `cetas` bin runs
`dist/cetas.js` under plain Node.js (>= 24) and bundles Unix `fuwabox-helper`
binaries under `dist/native/<target>/fuwabox-helper`.
"""
import argparse
import json
import re
import shutil
import sys
import tarfile
from pathlib import Path

SEMVER = re.compile(r"^\d+\.\d+\.\d+$")
DESCRIPTION = "Cetas terminal host — provider-neutral Posoco agent (JS bundle for Node.js)"
REPO_URL = "git+https://github.com/colmugx/cetas.git"
REPO_HOME = "https://github.com/colmugx/cetas"
DIST_ARTIFACT = "cetas-js-dist.tar.gz"
FUWABOX_TARGETS = ("darwin-arm64", "linux-x64")

# Keep in sync with cetas-js/package.json dependencies. pi-tui ships native
# .node prebuilds inside the package, so one dependency serves every platform.
# ws backs the Board dashboard: Node ships no WebSocket server, and the
# transport resolves it at runtime (ui/workflow-board-server.ts) rather than
# bundling it into dist/cetas.js.
PI_TUI_RANGE = "^1.3.0"
WS_RANGE = "^8.22.0"

README = f"""# cetas

Cetas terminal host — a provider-neutral Posoco agent, distributed as a
minified JS bundle that runs under plain Node.js ({REPO_HOME}).

## Install

    npm install -g @posoco/cetas

Requires Node.js >= 24 (engines is enforced). The package ships the bundled
`fuwabox-helper` binaries for macOS arm64 and Linux x64 under `dist/native/`;
Windows uses PowerShell (`ps1`) and skips local Fuwabox.

The host checks this registry once a day for a newer release and prints a
one-line notice; set `CETAS_NO_UPDATE_CHECK=1` to disable.
"""


def die(msg, code=1):
    sys.stderr.write(f"error: {msg}\n")
    sys.exit(code)


def write_json(path, doc):
    path.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")


def extract_entry(archive, entry_name, dest):
    """Extract a single named file from a .tar.gz archive and mark it executable."""
    if not archive.is_file():
        die(f"missing artifact: {archive}")
    with tarfile.open(archive) as tf:
        members = [
            m
            for m in tf.getmembers()
            if m.isfile() and Path(m.name).name == entry_name
        ]
        if not members:
            die(f"{archive}: no '{entry_name}' entry")
        src = tf.extractfile(members[0])
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(src.read())
    dest.chmod(0o755)


def extract_dist(archive, dest):
    """Pull dist/cetas.js (or a bare cetas.js) out of the dist artifact."""
    extract_entry(archive, "cetas.js", dest)


def stage(out, staging, version):
    pkg_dir = out / "cetas"
    (pkg_dir / "dist").mkdir(parents=True)
    extract_dist(staging / DIST_ARTIFACT, pkg_dir / "dist" / "cetas.js")
    for target in FUWABOX_TARGETS:
        helper_archive = staging / f"fuwabox-helper-{target}.tar.gz"
        extract_entry(
            helper_archive,
            "fuwabox-helper",
            pkg_dir / "dist" / "native" / target / "fuwabox-helper",
        )
    license_src = Path(__file__).resolve().parent.parent / "LICENSE"
    if not license_src.is_file():
        die(f"missing LICENSE next to the repo root: {license_src}")
    shutil.copy(license_src, pkg_dir / "LICENSE")
    write_json(
        pkg_dir / "package.json",
        {
            "name": "@posoco/cetas",
            "version": version,
            "description": DESCRIPTION,
            "license": "Apache-2.0",
            "repository": {"type": "git", "url": REPO_URL},
            "publishConfig": {"access": "public"},
            "type": "module",
            "bin": {"cetas": "dist/cetas.js"},
            "files": ["dist"],
            "engines": {"node": ">=24"},
            "dependencies": {
                "@earendil-works/pi-tui": PI_TUI_RANGE,
                "ws": WS_RANGE,
            },
        },
    )
    (pkg_dir / "README.md").write_text(README)
    return pkg_dir


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--staging", required=True, type=Path, help="dir with the flattened release artifacts")
    ap.add_argument("--out", required=True, type=Path, help="dir to write the publishable package into")
    ap.add_argument("--version", required=True, help="release version (X.Y.Z, from the cetas-v tag)")
    args = ap.parse_args()

    if not SEMVER.match(args.version):
        die(f"bad version: {args.version}")
    artifact = args.staging / DIST_ARTIFACT
    if not artifact.is_file():
        die(f"missing artifact: {artifact}")
    if args.out.exists():
        shutil.rmtree(args.out)

    pkg_dir = stage(args.out, args.staging, args.version)
    size = (pkg_dir / "dist" / "cetas.js").stat().st_size / 1024 / 1024
    print(f"✓ @posoco/cetas (JS bundle + Unix fuwabox-helper)  {size:.1f} MB")


if __name__ == "__main__":
    main()
