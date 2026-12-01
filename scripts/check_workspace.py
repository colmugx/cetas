"""Check that Cetas' direct local MoonBit dependencies are in moon.work.

This is a deliberately narrow preflight for the repository's quoted
moon.work members and moon.mod import declarations, not a replacement for
Moon's full dependency resolver. Registry-owned packages are left to Moon.
"""
import re
from pathlib import Path
import sys


MEMBER = re.compile(r'^\s*"(\./[^"]+)"\s*,?\s*$', re.M)
NAME = re.compile(r'^\s*name\s*=\s*"([^"]+)"', re.M)
DEPENDENCY = re.compile(r'^\s*"([^"@]+)@[^"]+"\s*,?\s*$', re.M)
LOCAL_PREFIXES = ("colmugx/cetas-", "colmugx/posoco-ext-", "colmugx/posoco-kit-")


def local_dependency(name):
    return name.startswith(LOCAL_PREFIXES) or name == "colmugx/posoco-devkit"


def violations(root):
    errors = []
    members = MEMBER.findall((root / "moon.work").read_text(encoding="utf-8"))
    if not members:
        return ["moon.work contains no recognized members"]
    modules = {}
    products = []
    for member in members:
        manifest = root / member / "moon.mod"
        if not manifest.is_file():
            errors.append(f"{member}: missing moon.mod (check submodule checkout)")
            continue
        content = manifest.read_text(encoding="utf-8")
        match = NAME.search(content)
        if not match:
            errors.append(f"{member}: missing module name")
            continue
        name = match.group(1)
        if name in modules:
            errors.append(f"{name}: duplicate workspace member {modules[name]} and {member}")
        modules[name] = member
        if member.startswith("./cetas-"):
            products.append((member, content))
    for member, content in products:
        for name in DEPENDENCY.findall(content):
            if local_dependency(name) and name not in modules:
                errors.append(f"{member}: {name} is not a workspace member")
    return errors


def main():
    root = Path(__file__).resolve().parent.parent
    errors = violations(root)
    for error in errors:
        print(error, file=sys.stderr)
    if not errors:
        print("Cetas workspace local dependency closure: OK")
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
