"""Build a separate installer from an unpacked Defilade-RU v1.3 release."""

import argparse
import hashlib
import json
import shutil
from pathlib import Path

HERE = Path(__file__).resolve().parent
HOOK = """func _on_node_added(node: Node) -> void:
\tif node == null or not is_instance_valid(node):
\t\treturn
"""
ATTACH = """\tif node is CanvasLayer and TutorialCaptions.matches(node):
\t\tnode.add_child.call_deferred(TutorialCaptions.new(self))
"""


def build(source: Path, dest: Path) -> None:
    if source == dest or source in dest.parents or dest.exists():
        raise SystemExit("Choose a new output directory outside the release.")
    payload = source / "payload"
    manifest = json.loads((payload / "manifest.json").read_bytes())
    if (manifest.get("game"), manifest.get("version")) != ("Defilade", "1.3"):
        raise SystemExit("Expected an unpacked Defilade-RU v1.3 release.")
    entries = {item["path"]: item for item in manifest["entries"]}
    patch = "neoru_loc/ru_patch.gd"
    base = (payload / "files" / patch).read_bytes()
    if hashlib.sha256(base).hexdigest() != entries[patch]["sha256"]:
        raise SystemExit("ru_patch.gd does not match the release manifest.")
    text = base.decode("utf-8").replace("\r\n", "\n")
    if text.count(HOOK) != 1 or "TutorialCaptions" in text:
        raise SystemExit("Expected the original v1.3 UI hook in ru_patch.gd.")
    fragment = (HERE / "tutorial_captions.gd").read_text(encoding="utf-8")
    text = text.replace(HOOK, HOOK + ATTACH) + "\n\n" + fragment
    files = {patch: text.encode("utf-8")}
    for name in ("ru_RU.json", "ru_dict.json"):
        data = (HERE.parent / "translations" / name).read_bytes().replace(b"\r\n", b"\n")
        json.loads(data)
        files["neoru_loc/" + name] = data
    for path, data in files.items():
        entries[path]["sha256"] = hashlib.sha256(data).hexdigest()

    shutil.copytree(source, dest)
    for path, data in files.items():
        (dest / "payload" / "files" / path).write_bytes(data)
    (dest / "payload" / "manifest.json").write_bytes(
        (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    build(args.source.resolve(), args.dest.resolve())
