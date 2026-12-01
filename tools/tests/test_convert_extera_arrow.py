import importlib.util
import struct
import tempfile
import unittest
from pathlib import Path


MODULE_PATH = Path(__file__).resolve().parents[1] / "convert_extera_arrow.py"
SPEC = importlib.util.spec_from_file_location("convert_extera_arrow", MODULE_PATH)
converter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(converter)


def floats(values):
    return struct.pack(">i", len(values)) + struct.pack(">%df" % len(values), *values)


def model():
    vertices = floats([0, 0, 0, 1, 0, 0, 0, 1, 0])
    uv = floats([0, 0, 1, 0, 0, 1])
    normals = floats([0, 0, 1, 0, 0, -1])
    front = [(0, 0, 0), (1, 1, 0), (2, 2, 0)]
    back = [(0, 0, 1), (2, 2, 1), (1, 1, 1)]
    indices = b"".join(struct.pack(">iii", *item) for item in front + back)
    return vertices + uv + normals + struct.pack(">i", 6) + indices


class ConvertExteraArrowTests(unittest.TestCase):
    def test_rear_export_keeps_geometry_and_only_back_facing_triangle(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "input.binobj"
            full = Path(directory) / "full.obj"
            rear = Path(directory) / "rear.obj"
            source.write_bytes(model())
            self.assertEqual(converter.convert(source, full), (3, 2))
            self.assertEqual(converter.convert(source, rear, rear_only=True), (3, 1))
            lines = rear.read_text(encoding="utf-8").splitlines()
            self.assertIn("vt 0 1", lines)
            self.assertEqual([line for line in lines if line.startswith("f ")], ["f 1/1/2 3/3/2 2/2/2"])

    def test_truncated_input_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "input.binobj"
            source.write_bytes(model()[:-1])
            with self.assertRaises(ValueError):
                converter.convert(source, Path(directory) / "out.obj")


if __name__ == "__main__":
    unittest.main()
