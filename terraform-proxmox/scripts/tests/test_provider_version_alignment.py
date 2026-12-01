from pathlib import Path
import re
import unittest


ROOT = Path(__file__).resolve().parents[2]


class ProviderVersionAlignmentTests(unittest.TestCase):
    def test_root_vault_provider_upgrade_is_allowed_by_shared_module(self):
        root_versions = (ROOT / "versions.tf").read_text()
        module_versions = (ROOT / "modules/vault-proxmox-access/versions.tf").read_text()

        root_match = re.search(r'vault\s*=\s*\{.*?version\s*=\s*"([^"]+)"', root_versions, re.S)
        module_match = re.search(r'vault\s*=\s*\{.*?version\s*=\s*"([^"]+)"', module_versions, re.S)
        self.assertIsNotNone(root_match)
        self.assertIsNotNone(module_match)
        self.assertEqual(root_match.group(1), "5.14.0")
        self.assertEqual(module_match.group(1), ">= 5.14.0, < 6.0.0")


if __name__ == "__main__":
    unittest.main()
