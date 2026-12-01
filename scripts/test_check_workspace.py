import tempfile
import unittest
from pathlib import Path

from scripts.check_workspace import violations


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def write(self, path, content):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def fixture(self, members):
        self.write("moon.work", "members = [\n" +
                   "".join(f'  "./{member}",\n' for member in members) + "]\n")
        self.write("cetas-js/moon.mod", 'name = "colmugx/cetas-js"\nimport {\n'
                   '  "colmugx/posoco-ext-peer@0.1.0",\n'
                   '  "posoco/ext-llm@0.2.0",\n}\n')

    def test_missing_local_member(self):
        self.fixture(["cetas-js"])
        self.assertEqual(violations(self.root), [
            "./cetas-js: colmugx/posoco-ext-peer is not a workspace member"])

    def test_missing_checkout(self):
        self.fixture(["cetas-js", "extension/posoco-ext-peer"])
        self.assertIn("./extension/posoco-ext-peer: missing moon.mod (check submodule checkout)",
                      violations(self.root))

    def test_valid_closure_with_registry_dependency(self):
        self.fixture(["cetas-js", "extension/posoco-ext-peer"])
        self.write("extension/posoco-ext-peer/moon.mod",
                   'name = "colmugx/posoco-ext-peer"\n')
        self.assertEqual(violations(self.root), [])

    def test_duplicate_module(self):
        self.fixture(["cetas-js", "extension/posoco-ext-peer", "extension/duplicate"])
        for member in ("posoco-ext-peer", "duplicate"):
            self.write(f"extension/{member}/moon.mod", 'name = "colmugx/posoco-ext-peer"\n')
        self.assertIn("colmugx/posoco-ext-peer: duplicate workspace member",
                      violations(self.root)[0])


if __name__ == "__main__":
    unittest.main()
