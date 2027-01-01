"""Build the Frontlines layout into ru_patch.gd before generating the payload manifest.

Usage: python3 build.py <original v1.5.4 ru_patch.gd> <new staging ru_patch.gd>

Take payload/files/neoru_loc/ru_patch.gd from the v1.5.4 release ZIP.
Use the same relative path in a separate staging tree, leaving the output
file absent. Regenerate payload/manifest.json with the new file's SHA-256.
"""

import argparse
import hashlib
import json
from pathlib import Path


BASE_SHA256 = "d0f38aeb532ce3e8f14ea5005ac1253b501477884a7f3299da4e473e8638d489"
HERE = Path(__file__).resolve().parent
ANCHOR = "\t_pending_nodes.append(node)\n\n\nfunc _should_prune_subtree"
HOOK = (
    '\tif node is Control and node.get_script() != null and '
    'node.get_script().resource_path == "res://scripts/ui/front_gen_view.gd":\n'
    '\t\t_use_front_rows(node)\n'
)


def build(source):
    if hashlib.sha256(source).hexdigest() != BASE_SHA256:
        raise ValueError("Expected the original ru_patch.gd from Defilade-RU v1.5.4")
    base = source.decode("utf-8")
    template = (HERE / "install.gd.in").read_text(encoding="utf-8")
    cells = (HERE / "cells.gd").read_text(encoding="utf-8")
    if base.count(ANCHOR) != 1 or template.count("__SOURCE__") != 1:
        raise ValueError("Missing or ambiguous layout insertion point")
    install = template.replace("__SOURCE__", json.dumps(cells, ensure_ascii=False))
    return (base.replace(ANCHOR, HOOK + ANCHOR) + install).encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("original", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        result = build(args.original.read_bytes())
        with args.output.open("xb") as out:
            out.write(result)
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
