import importlib.util
import plistlib
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("publish_sidestore", Path(__file__).with_name("publish-sidestore.py"))
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class EntitlementsTests(unittest.TestCase):
    def test_formats(self):
        value = {"test": True}
        xml = plistlib.dumps(value)
        for data in (xml, b"\xfa\xde\x71\x71\x00\x00\x00\x08" + xml, plistlib.dumps(value, fmt=plistlib.FMT_BINARY)):
            self.assertEqual(publisher.parse_entitlements(data), value)
        self.assertEqual(publisher.parse_entitlements(b""), {})
        with self.assertRaises(plistlib.InvalidFileException):
            publisher.parse_entitlements(b"not a plist")


if __name__ == "__main__":
    unittest.main()
