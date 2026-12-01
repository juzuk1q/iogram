#!/usr/bin/env python3
"""Convert an exteraGram BINOBJ mesh to Wavefront OBJ without changing its shape.

Format reference: exteraGram's ObjLoader.java, GPL-3.0-or-later:
https://github.com/exteraSquad/exteraGram/blob/main/TMessagesProj/src/main/java/org/telegram/ui/Components/Premium/GLIcon/ObjLoader.java
The input model is not bundled by this script.
"""

import argparse
import math
import struct
from pathlib import Path


class Reader:
    def __init__(self, data):
        self.data = data
        self.offset = 0

    def integer(self):
        if self.offset + 4 > len(self.data):
            raise ValueError("unexpected end of file")
        value = struct.unpack_from(">i", self.data, self.offset)[0]
        self.offset += 4
        return value

    def floats(self, width):
        count = self.integer()
        if count <= 0 or count % width or count > (len(self.data) - self.offset) // 4:
            raise ValueError("invalid float array")
        values = struct.unpack_from(">%df" % count, self.data, self.offset)
        self.offset += count * 4
        if not all(math.isfinite(value) for value in values):
            raise ValueError("non-finite coordinate")
        return [values[index:index + width] for index in range(0, count, width)]


def convert(source, destination, rear_only=False):
    reader = Reader(source.read_bytes())
    vertices = reader.floats(3)
    textures = reader.floats(2)
    normals = reader.floats(3)
    count = reader.integer()
    if count <= 0 or count % 3 or len(reader.data) - reader.offset != count * 12:
        raise ValueError("invalid triangle data")

    faces = []
    for _ in range(count):
        vertex, texture, normal = reader.integer(), reader.integer(), reader.integer()
        if not 0 <= vertex < len(vertices) or not 0 <= normal < len(normals):
            raise ValueError("invalid vertex or normal index")
        # ObjLoader substitutes zero for invalid texture indices.
        if not 0 <= texture < len(textures):
            raise ValueError("invalid texture index")
        faces.append((vertex + 1, texture + 1, normal + 1))

    triangles = [faces[index:index + 3] for index in range(0, count, 3)]
    if rear_only:
        # Select the rear-facing half by interpolated vertex normal, without
        # changing vertex positions, winding or the original normal vectors.
        triangles = [triangle for triangle in triangles
                     if sum(normals[normal - 1][2] for _, _, normal in triangle) < 0.0]
        if not triangles:
            raise ValueError("mesh has no rear-facing triangles")

    with destination.open("w", encoding="utf-8", newline="\n") as output:
        output.write("# Converted from exteraGram BINOBJ; see tools/convert_extera_arrow.py\n")
        for x, y, z in vertices:
            output.write("v %.9g %.9g %.9g\n" % (x, y, z))
        for u, v in textures:
            output.write("vt %.9g %.9g\n" % (u, 1.0 - v))
        for x, y, z in normals:
            output.write("vn %.9g %.9g %.9g\n" % (x, y, z))
        for triangle in triangles:
            output.write("f " + " ".join("%d/%d/%d" % face for face in triangle) + "\n")
    return len(vertices), len(triangles)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--rear-only", action="store_true", help="export only rear-facing triangles")
    args = parser.parse_args()
    vertices, triangles = convert(args.source, args.destination, rear_only=args.rear_only)
    print("Converted %d vertices and %d triangles" % (vertices, triangles))


if __name__ == "__main__":
    main()
