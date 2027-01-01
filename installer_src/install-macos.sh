#!/bin/sh
set -eu

# Defilade - Русификатор v1.5.4 (macOS Apple Silicon / Intel)
# Устанавливает neoru_loc/, безопасный загрузчик libsentry и запись NeoLocRu в override.cfg.

APP_ID="5246700"
GAME_BIN="Defilade"
PCK_FILE="Defilade.pck"
APP_NAME="Defilade.app"
SENTRY_DYLIB="libsentry.macos.release.dylib"
SENTRY_ORIG="libsentry_orig.dylib"
BACKUP_DIR="ru_backup_orig"
STATE_FILE="defilade_loader_state.json"

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PAYLOAD_DIR="$SCRIPT_DIR/payload"

MODE="install"
export NEORU_VOICE="${NEORU_VOICE:-auto}"
GAME_DIR=""

usage() {
    cat <<EOF
Defilade - Русификатор для macOS

Для установки с голосом добавьте --voice. Для установки без него добавьте --no-voice.
Использование:
  sh install-macos.sh --install [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --uninstall [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --status [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --interactive [--game-dir "/путь/к/Defilade.app"]
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --voice) export NEORU_VOICE=yes; shift ;;
        --no-voice) export NEORU_VOICE=no; shift ;;
        --install|-i)
            MODE="install"
            shift
            ;;
        --uninstall|-u)
            MODE="uninstall"
            shift
            ;;
        --status|-s)
            MODE="status"
            shift
            ;;
        --interactive)
            MODE="interactive"
            shift
            ;;
        --game-dir|-g)
            if [ $# -lt 2 ]; then
                echo "Ошибка: укажите путь после $1" >&2
                exit 1
            fi
            GAME_DIR="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            GAME_DIR="$1"
            shift
            ;;
    esac
done

if [ "$MODE" != "status" ] && command -v xattr >/dev/null 2>&1; then
    for q_file in "$SCRIPT_DIR/install-macos.sh" "$SCRIPT_DIR/install-macos.command"; do
        if [ -f "$q_file" ] && [ ! -L "$q_file" ]; then
            xattr -ds com.apple.quarantine "$q_file" 2>/dev/null || true
        fi
    done
    if [ -d "$PAYLOAD_DIR" ] && [ ! -L "$PAYLOAD_DIR" ]; then
        xattr -drs com.apple.quarantine "$PAYLOAD_DIR" 2>/dev/null || true
    fi
fi

_is_good_python() {
    cand="$1"
    [ -n "$cand" ] || return 1
    resolved="$(command -v "$cand" 2>/dev/null || true)"
    [ -n "$resolved" ] && [ -x "$resolved" ] || return 1
    if [ "$resolved" = "/usr/bin/python3" ] || [ "$resolved" = "/usr/bin/python" ]; then
        xcode-select -p >/dev/null 2>&1 || return 1
    fi
    "$resolved" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1
}

PYTHON_BIN=""
for p in python3 /opt/homebrew/bin/python3 /usr/local/bin/python3 /Library/Frameworks/Python.framework/Versions/Current/bin/python3 /usr/bin/python3 python; do
    if _is_good_python "$p"; then
        PYTHON_BIN="$(command -v "$p")"
        break
    fi
done
if [ -z "$PYTHON_BIN" ]; then
    echo "Ошибка: не найден рабочий Python 3.9+." >&2
    echo "Установите Xcode Command Line Tools (xcode-select --install) или Python 3 (python.org / brew install python)." >&2
    exit 1
fi

PY_CODE=$(cat <<'PY'
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

(
    _,
    mode,
    explicit_dir_s,
    script_dir_s,
    payload_dir_s,
    app_id,
    app_name,
    game_bin,
    pck_file,
    sentry_name,
    sentry_orig_name,
    backup_name,
    state_name,
) = sys.argv

SCRIPT_DIR = Path(script_dir_s)
PAYLOAD_DIR = Path(payload_dir_s)
AUTOLOAD_KEY = "NeoLocRu"
AUTOLOAD_LINE = 'NeoLocRu="*res://neoru_loc/ru_patch.gd"'
LOADER_MARKER = b"[neoru_loader]"
THIRD_PARTY_SIGS = (b"defiladese", b"defilade_se", b"libsentry_orig")
VDF_PATH_RE = re.compile(r'"path"\s+"([^"]+)"')
ACF_DIR_RE = re.compile(r'"installdir"\s+"([^"]+)"')


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def atomic_write(dst: Path, data: bytes) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    import tempfile
    if dst.is_symlink() or (dst.exists() and not dst.is_file()):
        raise SystemExit(f"Небезопасный путь {dst}")
    with tempfile.NamedTemporaryFile(dir=dst.parent, delete=False) as out:
        tmp = Path(out.name)
        try:
            out.write(data)
            out.close()
            tmp.replace(dst)
        finally:
            tmp.unlink(missing_ok=True)


def is_valid_app_bundle(cand: Path) -> bool:
    if not cand.is_dir():
        return False
    if "demo" in cand.name.lower() or "demo" in cand.parent.name.lower():
        return False
    bin_path = cand / "Contents" / "MacOS" / game_bin
    pck_path = cand / "Contents" / "Resources" / pck_file
    return bin_path.is_file() and pck_path.is_file()


def resolve_app_bundle(raw_path: Path) -> Path | None:
    cand = raw_path.expanduser().resolve()
    if is_valid_app_bundle(cand):
        return cand
    nested = cand / app_name
    if is_valid_app_bundle(nested):
        return nested
    for parent in cand.parents:
        if parent.name == app_name and is_valid_app_bundle(parent):
            return parent
    return None


def _collect_steam_libraries() -> list[Path]:
    home = Path.home()
    roots = [
        home / "Library" / "Application Support" / "Steam",
        home / ".steam" / "steam",
        home / ".local" / "share" / "Steam",
    ]
    libs: list[Path] = []
    seen: set[str] = set()

    def add_lib(p: Path) -> None:
        key = str(p)
        if key not in seen and p.is_dir():
            seen.add(key)
            libs.append(p)

    for root in roots:
        if not root.is_dir():
            continue
        add_lib(root)
        vdf = root / "steamapps" / "libraryfolders.vdf"
        if vdf.is_file():
            text = vdf.read_text("utf-8", errors="ignore")
            for match in VDF_PATH_RE.finditer(text):
                raw = match.group(1).replace("\\\\", "/")
                add_lib(Path(raw))
    return libs


def detect_app_bundle(explicit_dir: str) -> Path | None:
    if explicit_dir.strip():
        return resolve_app_bundle(Path(explicit_dir.strip()))

    for lib in _collect_steam_libraries():
        sa = lib / "steamapps"
        if not sa.is_dir():
            continue
        acf = sa / f"appmanifest_{app_id}.acf"
        if acf.is_file():
            m = ACF_DIR_RE.search(acf.read_text("utf-8", errors="ignore"))
            if m:
                install_dir = m.group(1).strip()
                if "demo" not in install_dir.lower():
                    found = resolve_app_bundle(sa / "common" / install_dir)
                    if found:
                        return found
        found = resolve_app_bundle(sa / "common" / "Defilade")
        if found:
            return found

    for fallback in (
        Path("/Applications") / app_name,
        SCRIPT_DIR / app_name,
        SCRIPT_DIR.parent / app_name,
    ):
        found = resolve_app_bundle(fallback)
        if found:
            return found
    return None


def merge_override(path: Path) -> None:
    lines = path.read_text(encoding="utf-8-sig").splitlines() if path.is_file() else []
    out: list[str] = []
    in_auto = False
    saw_auto = False
    wrote = False
    for line in lines:
        t = line.strip()
        if t.startswith("[") and t.endswith("]"):
            if in_auto and not wrote:
                out.append(AUTOLOAD_LINE)
                wrote = True
            in_auto = t == "[autoload]"
            if in_auto:
                saw_auto = True
            out.append(line)
            continue
        if in_auto and "=" in t and t.split("=", 1)[0].strip() == AUTOLOAD_KEY:
            if not wrote:
                out.append(AUTOLOAD_LINE)
                wrote = True
            continue
        out.append(line)
    if in_auto and not wrote:
        out.append(AUTOLOAD_LINE)
    if not saw_auto:
        if out and out[-1].strip():
            out.append("")
        out.extend(["[autoload]", "", AUTOLOAD_LINE])
    atomic_write(path, ("\n".join(out).rstrip("\n") + "\n").encode("utf-8"))


def remove_from_override(path: Path) -> bool:
    if not path.is_file():
        return False
    lines = path.read_text(encoding="utf-8-sig").splitlines()
    out: list[str] = []
    in_auto = False
    remaining_auto = 0
    other_lines = 0
    for line in lines:
        t = line.strip()
        if t.startswith("[") and t.endswith("]"):
            in_auto = t == "[autoload]"
            if not in_auto:
                other_lines += 1
            out.append(line)
            continue
        if in_auto and "=" in t and t.split("=", 1)[0].strip() == AUTOLOAD_KEY:
            continue
        if in_auto and t and not t.startswith((";", "#")):
            remaining_auto += 1
        elif not in_auto and t:
            other_lines += 1
        out.append(line)
    if remaining_auto == 0 and other_lines == 0:
        path.unlink()
        return False
    if remaining_auto == 0:
        cleaned: list[str] = []
        skip_sec = False
        for line in out:
            t = line.strip()
            if t.startswith("[") and t.endswith("]"):
                skip_sec = t == "[autoload]"
                if not skip_sec:
                    cleaned.append(line)
                continue
            if not skip_sec:
                cleaned.append(line)
        out = cleaned
    atomic_write(path, ("\n".join(out).strip() + "\n").encode("utf-8"))
    return remaining_auto > 0


def has_autoload_entry(path: Path) -> bool:
    if not path.is_file():
        return False
    in_auto = False
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        t = line.strip()
        if t.startswith("[") and t.endswith("]"):
            in_auto = t == "[autoload]"
            continue
        if in_auto and "=" in t and t.split("=", 1)[0].strip() == AUTOLOAD_KEY:
            return True
    return False


def _allowed_bridge_targets(macos_dir: Path) -> list[Path]:
    targets: list[Path] = []
    seen: set[str] = set()
    env_dir = os.environ.get("NEORU_DEFILADESE_MODS_DIR", "").strip()
    cands = [
        macos_dir / "mods" / "neoru_loc_bridge",
        Path.home() / "Library" / "Application Support" / "Godot" / "app_userdata" / "Defilade" / "mods" / "neoru_loc_bridge",
    ]
    if env_dir:
        cands.insert(0, Path(env_dir) / "neoru_loc_bridge")
    for cand in cands:
        key = str(cand)
        if key not in seen:
            seen.add(key)
            targets.append(cand)
    return targets


def _bridge_targets(macos_dir: Path) -> list[Path]:
    env_dir = os.environ.get("NEORU_DEFILADESE_MODS_DIR", "").strip()
    if env_dir:
        return [Path(env_dir) / "neoru_loc_bridge"]
    targets = [macos_dir / "mods" / "neoru_loc_bridge"]
    app_mods = Path.home() / "Library" / "Application Support" / "Godot" / "app_userdata" / "Defilade" / "mods"
    if _dir_has_entries(app_mods / "DefiladeSE") or _dir_has_entries(app_mods / "defilade_se"):
        targets.append(app_mods / "neoru_loc_bridge")
    return targets


def _dir_has_entries(path: Path) -> bool:
    try:
        return path.is_dir() and not path.is_symlink() and any(path.iterdir())
    except OSError:
        return False


def _has_explicit_se(macos_dir: Path) -> bool:
    if any(
        (
            (macos_dir / "DefiladeSE.dylib").is_file(),
            (macos_dir / "DefiladeSE.dll").is_file(),
            _dir_has_entries(macos_dir / "mods" / "DefiladeSE"),
            _dir_has_entries(macos_dir / "mods" / "defilade_se"),
        )
    ):
        return True
    env_dir = os.environ.get("NEORU_DEFILADESE_MODS_DIR", "").strip()
    mods_dir = (
        Path(env_dir)
        if env_dir
        else Path.home() / "Library" / "Application Support" / "Godot" / "app_userdata" / "Defilade" / "mods"
    )
    return _dir_has_entries(mods_dir / "DefiladeSE") or _dir_has_entries(mods_dir / "defilade_se")


def clear_quarantine(target: Path) -> None:
    if sys.platform != "darwin" or not target.exists():
        return
    xattr_bin = shutil.which("xattr") or "/usr/bin/xattr"
    if Path(xattr_bin).is_file():
        subprocess.run([xattr_bin, "-dr", "com.apple.quarantine", str(target)], capture_output=True, check=False)


def adhoc_sign_dylib(dylib_path: Path) -> None:
    if sys.platform != "darwin" or not dylib_path.is_file():
        return
    codesign_bin = shutil.which("codesign") or "/usr/bin/codesign"
    if not Path(codesign_bin).is_file():
        raise RuntimeError("Не найден инструмент codesign для подписи загрузчика macOS.")
    proc = subprocess.run([codesign_bin, "--force", "--sign", "-", str(dylib_path)], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"Ошибка ad-hoc codesign для {dylib_path}: {proc.stderr.strip()}")


def bundle_paths(app_bundle: Path) -> dict[str, Path]:
    macos_dir = app_bundle / "Contents" / "MacOS"
    frameworks_dir = app_bundle / "Contents" / "Frameworks"
    backup_dir = macos_dir / backup_name
    return {
        "macos_dir": macos_dir,
        "frameworks_dir": frameworks_dir,
        "backup_dir": backup_dir,
        "state_path": backup_dir / state_name,
        "override_path": macos_dir / "override.cfg",
        "loc_dir": macos_dir / "neoru_loc",
        "live_dylib": frameworks_dir / sentry_name,
        "orig_dylib": frameworks_dir / sentry_orig_name,
    }


def read_state(state_path: Path) -> dict:
    if not state_path.is_file():
        return {}
    try:
        return json.loads(state_path.read_text("utf-8"))
    except Exception:
        return {}


KNOWN_BRIDGE_FILES = ("mod.json", "se_bridge.gd")
KNOWN_LOC_FALLBACK_FILES = (
    "ru_patch.gd",
    "first_battle.gd",
    "first_battle.ru",
    "ru_RU.json",
    "ru_dict.json",
    "ru_patterns.json",
    "fonts/FiraSans-Medium.ttf",
    "fonts/FiraSans-Bold.ttf",
)


def _reject_symlink_path(path: Path) -> None:
    if path.is_symlink():
        raise SystemExit(f"Ошибка безопасности: обнаружена символическая ссылка в целевом пути: {path}")


def _prune_empty_dirs(root: Path, subdirs: list[Path] | None = None) -> None:
    if root.is_symlink() or not root.is_dir():
        return
    if subdirs:
        for d in sorted(set(subdirs), key=lambda x: len(x.parts), reverse=True):
            if d.is_dir() and not d.is_symlink() and not any(d.iterdir()):
                d.rmdir()
    if root.is_dir() and not root.is_symlink() and not any(root.iterdir()):
        root.rmdir()



def lesson_data(payload: Path) -> bytes | None:
    base = payload / "files/neoru_loc/first_battle.ru"
    voice = os.environ.get("NEORU_VOICE") == "yes"
    if not base.exists() and not voice and not (payload / "voice").exists():
        return None
    entries = json.loads((payload / "manifest.json").read_bytes())["entries"]
    entry = next((e for e in entries if e.get("path") == "neoru_loc/first_battle.ru"), {})
    selected = payload / "voice/neoru_loc/first_battle.ru" if voice else base
    if not base.is_file() or not selected.is_file() or selected.is_symlink() or base.is_symlink():
        raise SystemExit("Файл обучения отсутствует. Распакуйте архив целиком.")
    data = selected.read_bytes()
    if hashlib.sha256(data).hexdigest() != entry.get("voice_sha256" if voice else "sha256"):
        raise SystemExit("Не совпала контрольная сумма файла обучения.")
    return data


def _plan_payload_files(
    src_root: Path,
    dst_root: Path,
    previous=None,
    legacy_owned: set[str] | None = None,
    include_lesson: bool = True,
) -> tuple[list[str], list[Path], list[tuple[Path, bytes]]]:
    lesson = lesson_data(PAYLOAD_DIR) if include_lesson else None
    _reject_symlink_path(dst_root)
    if dst_root.exists() and not dst_root.is_dir():
        raise SystemExit(f"Небезопасный путь {dst_root}")
    installed: list[str] = []
    dirs_to_create: list[Path] = [dst_root]
    pending: list[tuple[Path, bytes]] = []
    allowed_legacy = legacy_owned or set()
    for src_file in sorted(p for p in src_root.rglob("*") if p.is_file()):
        rel = src_file.relative_to(src_root)
        cur = dst_root
        for part in rel.parts[:-1]:
            cur = cur / part
            _reject_symlink_path(cur)
            if cur.exists() and not cur.is_dir():
                raise SystemExit(f"Небезопасный путь {cur}")
            if cur not in dirs_to_create:
                dirs_to_create.append(cur)
        dst_file = dst_root / rel
        _reject_symlink_path(dst_file)
        if dst_file.exists() and not dst_file.is_file():
            raise SystemExit(f"Небезопасный путь {dst_file}")
        data = lesson if rel.as_posix() == "first_battle.ru" and lesson is not None else src_file.read_bytes()
        rel_key = rel.as_posix()
        if src_file.is_symlink() or (
            dst_file.exists()
            and rel_key not in allowed_legacy
            and sha256_hex(dst_file.read_bytes()) not in (sha256_hex(data), (previous or {}).get(rel_key))
        ):
            raise SystemExit(f"Файл изменён или принадлежит другой установке {dst_file}")
        pending.append((dst_file, data))
        installed.append(rel_key)
    return installed, dirs_to_create, pending


def _commit_payload_files(dirs_to_create: list[Path], pending: list[tuple[Path, bytes]]) -> None:
    for folder in dirs_to_create:
        folder.mkdir(parents=True, exist_ok=True)
    for dest, data in pending:
        atomic_write(dest, data)


def _remove_known_files_safe(root: Path, rel_paths: list[str] | tuple[str, ...]) -> None:
    if root.is_symlink() or not root.is_dir():
        return
    parent_dirs: list[Path] = []
    for rel in rel_paths:
        if Path(rel).is_absolute() or ".." in Path(rel).parts:
            raise SystemExit("Недопустимый путь в состоянии установки")
        target = root / rel
        if any((root / p).is_symlink() for p in Path(rel).parents):
            raise SystemExit("Ссылка внутри каталога установки")
        if target.is_symlink():
            continue
        if target.is_file():
            target.unlink()
            cur = target.parent
            while cur != root and cur.is_relative_to(root):
                parent_dirs.append(cur)
                cur = cur.parent
    _prune_empty_dirs(root, parent_dirs)


def cleanup_stale_bridges(macos_dir: Path, prev_state: dict) -> None:
    allowed = {str(p): p for p in _allowed_bridge_targets(macos_dir)}
    bridge_src = PAYLOAD_DIR / "loader" / "defilade_se_bridge"
    seen: set[str] = set()
    ordered: list[Path] = []
    for raw in list(prev_state.get("bridge_dirs", [])) + list(allowed.keys()):
        key = str(raw)
        if key in allowed and key not in seen:
            seen.add(key)
            ordered.append(allowed[key])
    for sp in ordered:
        if sp.is_symlink() or not sp.is_dir() or sp.parent.is_symlink():
            continue
        owned: list[str] = []
        for fname in KNOWN_BRIDGE_FILES:
            fp = sp / fname
            if not fp.is_file() or fp.is_symlink():
                continue
            src = bridge_src / fname
            raw_bytes = fp.read_bytes()
            legacy = fname == "mod.json" and raw_bytes.strip() == b'{"id":"neoru_loc_bridge"}'
            if legacy or (src.is_file() and sha256_hex(raw_bytes) == sha256_hex(src.read_bytes())):
                owned.append(fname)
        _remove_known_files_safe(sp, owned)


def _is_genuine_dylib(data: bytes) -> bool:
    return bool(data) and (LOADER_MARKER not in data) and not any(
        sig in data.lower() for sig in THIRD_PARTY_SIGS
    )


def _preserve_prev_dylib(src: Path, backup_dir: Path) -> None:
    if not src.is_file() or src.is_symlink():
        return
    data = src.read_bytes()
    dst = backup_dir / f"libsentry_orig.prev.{sha256_hex(data)[:8]}.dylib"
    if not dst.exists():
        atomic_write(dst, data)


def check_targets(p, state, uninstall=False) -> dict[str, object]:
    for path in (p["backup_dir"], p["loc_dir"], p["state_path"], p["orig_dylib"], p["live_dylib"],
                 p["override_path"], p["backup_dir"] / sentry_name, p["macos_dir"] / "mods"):
        _reject_symlink_path(path)
    plan: dict[str, object] = {
        "adopt_orig_bytes": None,
        "archive_stale_orig": False,
    }
    if uninstall:
        return plan
    orig = p["orig_dylib"]
    live = p["live_dylib"]
    private = p["backup_dir"] / sentry_name
    live_bytes = live.read_bytes() if live.is_file() else b""
    live_is_ours = bool(live_bytes) and (LOADER_MARKER in live_bytes)
    live_is_3p = bool(live_bytes) and not live_is_ours and any(sig in live_bytes.lower() for sig in THIRD_PARTY_SIGS)
    se_active = live_is_3p or (p["macos_dir"] / "DefiladeSE.dylib").is_file() or (p["macos_dir"] / "DefiladeSE.dll").is_file()
    if live_is_ours:
        cand_bytes = b""
        if orig.is_file() and _is_genuine_dylib(orig.read_bytes()):
            cand_bytes = orig.read_bytes()
        elif private.is_file() and _is_genuine_dylib(private.read_bytes()):
            cand_bytes = private.read_bytes()
        if not cand_bytes:
            raise SystemExit("Повреждён или отсутствует резерв. Выполните проверку файлов игры в Steam и повторите установку.")
        plan["adopt_orig_bytes"] = cand_bytes
    elif orig.exists() and not se_active:
        orig_bytes = orig.read_bytes() if orig.is_file() else b""
        if _is_genuine_dylib(orig_bytes) and orig_bytes == live_bytes:
            return plan
        if orig_bytes:
            prev_dst = p["backup_dir"] / f"libsentry_orig.prev.{sha256_hex(orig_bytes)[:8]}.dylib"
            _reject_symlink_path(prev_dst)
        plan["archive_stale_orig"] = True
    return plan


def do_install(app_bundle: Path) -> None:
    p = bundle_paths(app_bundle)
    src_files = PAYLOAD_DIR / "files" / "neoru_loc"
    if not src_files.is_dir():
        raise SystemExit(f"Не найдены файлы локализации: {src_files}")
    loader_src = PAYLOAD_DIR / "loader" / sentry_name
    if not loader_src.is_file():
        raise SystemExit(f"Не найден загрузчик macOS: {loader_src}")

    _reject_symlink_path(p["backup_dir"])
    old = read_state(p["state_path"])
    target_plan = check_targets(p, old)

    loader_bytes = loader_src.read_bytes()
    loader_sha = sha256_hex(loader_bytes)
    prev_state = old
    created_orig = bool(prev_state.get("created_sentry_orig", False))
    orig_sha = str(prev_state.get("orig_sentry_sha256", ""))

    live_bytes = p["live_dylib"].read_bytes() if p["live_dylib"].is_file() else b""
    live_is_ours = bool(live_bytes) and (LOADER_MARKER in live_bytes)
    live_low = live_bytes.lower()
    live_is_third_party = bool(live_bytes) and not live_is_ours and any(sig in live_low for sig in THIRD_PARTY_SIGS)
    has_explicit_se = _has_explicit_se(p["macos_dir"])
    se_active = live_is_third_party or (p["macos_dir"] / "DefiladeSE.dylib").is_file() or (p["macos_dir"] / "DefiladeSE.dll").is_file()

    def _has_verified_legacy_bridge() -> bool:
        if not (se_active and prev_state.get("mode") == "defilade_se_bridge"):
            return False
        recorded = prev_state.get("bridge_dirs")
        if not isinstance(recorded, list):
            return False
        recorded_set = {str(x) for x in recorded if isinstance(x, str)}
        for bdir in _bridge_targets(p["macos_dir"]):
            if str(bdir) in recorded_set and bdir.is_dir() and not bdir.is_symlink():
                m_f = bdir / "mod.json"
                g_f = bdir / "se_bridge.gd"
                if m_f.is_file() and not m_f.is_symlink() and g_f.is_file() and not g_f.is_symlink():
                    return True
        return False

    legacy_owned: set[str] = set()
    if (
        prev_state.get("schema") == "NEORU_DEFILADE_LOADER_V1"
        and not prev_state.get("loc_hashes")
        and (live_is_ours or _has_verified_legacy_bridge())
    ):
        raw_inst = prev_state.get("installed_loc_files")
        known_set = set(KNOWN_LOC_FALLBACK_FILES)
        if isinstance(raw_inst, list) and raw_inst:
            legacy_owned = {str(x) for x in raw_inst if isinstance(x, str)} & known_set
        else:
            legacy_owned = known_set

    installed_loc_files, loc_dirs, loc_pending = _plan_payload_files(
        src_files, p["loc_dir"], prev_state.get("loc_hashes"), legacy_owned, include_lesson=True
    )

    bridge_plans: list[tuple[Path, list[Path], list[tuple[Path, bytes]]]] = []
    if se_active and not live_is_ours:
        bridge_src = PAYLOAD_DIR / "loader" / "defilade_se_bridge"
        if not bridge_src.is_dir():
            raise SystemExit(f"Не найдены файлы моста DefiladeSE: {bridge_src}")
        for dst_b in _bridge_targets(p["macos_dir"]):
            _, b_dirs, b_pending = _plan_payload_files(bridge_src, dst_b, include_lesson=False)
            bridge_plans.append((dst_b, b_dirs, b_pending))

    # All preflight checks passed; begin mutations.
    if target_plan["archive_stale_orig"]:
        _preserve_prev_dylib(p["orig_dylib"], p["backup_dir"])
        if p["orig_dylib"].is_file() and not p["orig_dylib"].is_symlink():
            p["orig_dylib"].unlink()

    _commit_payload_files(loc_dirs, loc_pending)

    if se_active and not live_is_ours:
        installed_bridges: list[str] = []
        for dst_b, b_dirs, b_pending in bridge_plans:
            _commit_payload_files(b_dirs, b_pending)
            installed_bridges.append(str(dst_b))
        state = {
            "schema": "NEORU_DEFILADE_LOADER_V1",
            "mode": "defilade_se_bridge",
            "created_sentry_orig": False,
            "orig_sentry_sha256": "",
            "loader_sha256": "",
            "bridge_dirs": installed_bridges,
            "installed_loc_files": installed_loc_files,
        }
    elif live_is_ours:
        adopt_bytes = target_plan["adopt_orig_bytes"]
        assert isinstance(adopt_bytes, bytes)
        created_orig = True
        orig_sha = sha256_hex(adopt_bytes)
        if not p["orig_dylib"].is_file() or sha256_hex(p["orig_dylib"].read_bytes()) != orig_sha:
            atomic_write(p["orig_dylib"], adopt_bytes)
        priv_bak = p["backup_dir"] / sentry_name
        if not priv_bak.is_file() or sha256_hex(priv_bak.read_bytes()) != orig_sha:
            atomic_write(priv_bak, adopt_bytes)
        cleanup_stale_bridges(p["macos_dir"], prev_state)
        atomic_write(p["live_dylib"], loader_bytes)
        os.chmod(p["live_dylib"], 0o755)
        adhoc_sign_dylib(p["live_dylib"])
        loader_sha = sha256_hex(p["live_dylib"].read_bytes())
        merge_override(p["override_path"])
        state = {
            "schema": "NEORU_DEFILADE_LOADER_V1",
            "mode": "loader_shared",
            "created_sentry_orig": created_orig,
            "orig_sentry_sha256": orig_sha,
            "loader_sha256": loader_sha,
            "bridge_dirs": [],
            "installed_loc_files": installed_loc_files,
        }
    else:
        cleanup_stale_bridges(p["macos_dir"], prev_state)
        if has_explicit_se:
            print("Найдена папка mods/DefiladeSE при штатной библиотеке игры: включён загрузчик neoru_loader, папка mods/DefiladeSE сохранена.")
        if p["live_dylib"].is_file():
            orig_sha = sha256_hex(live_bytes)
            atomic_write(p["orig_dylib"], live_bytes)
            created_orig = True
            atomic_write(p["backup_dir"] / sentry_name, live_bytes)
        atomic_write(p["live_dylib"], loader_bytes)
        os.chmod(p["live_dylib"], 0o755)
        adhoc_sign_dylib(p["live_dylib"])
        loader_sha = sha256_hex(p["live_dylib"].read_bytes())
        merge_override(p["override_path"])
        state = {
            "schema": "NEORU_DEFILADE_LOADER_V1",
            "mode": "loader_fresh",
            "created_sentry_orig": created_orig,
            "orig_sentry_sha256": orig_sha,
            "loader_sha256": loader_sha,
            "bridge_dirs": [],
            "installed_loc_files": installed_loc_files,
        }

    state["loc_hashes"] = {rel: sha256_hex((p["loc_dir"] / rel).read_bytes()) for rel in installed_loc_files}
    atomic_write(p["state_path"], (json.dumps(state, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    clear_quarantine(app_bundle)
    print(f"Готово: русификатор Defilade установлен в {app_bundle}")


def do_uninstall(app_bundle: Path) -> None:
    p = bundle_paths(app_bundle)
    state = read_state(p["state_path"])
    if not state:
        raise SystemExit("Нет сведений об установке. Файлы сохранены.")
    check_targets(p, state, True)
    allowed = PAYLOAD_DIR / "files/neoru_loc"
    known_loc = []
    for src in allowed.rglob("*"):
        rel = src.relative_to(allowed).as_posix()
        dst = p["loc_dir"] / rel
        if src.is_file() and dst.is_file() and not dst.is_symlink() and sha256_hex(dst.read_bytes()) == state.get("loc_hashes", {}).get(rel):
            known_loc.append(rel)
    _remove_known_files_safe(p["loc_dir"], known_loc)
    cleanup_stale_bridges(p["macos_dir"], state)
    has_other_autoloads = remove_from_override(p["override_path"])

    restored_sha = ""
    live_is_ours = p["live_dylib"].is_file() and (LOADER_MARKER in p["live_dylib"].read_bytes())
    if state.get("created_sentry_orig") and state.get("mode") != "defilade_se_bridge" and not has_other_autoloads:
        bak_copy = p["backup_dir"] / sentry_name
        src_restore = p["orig_dylib"] if p["orig_dylib"].is_file() else bak_copy
        if (live_is_ours or not p["live_dylib"].is_file()) and src_restore.is_file():
            orig_bytes = src_restore.read_bytes()
            if LOADER_MARKER not in orig_bytes:
                atomic_write(p["live_dylib"], orig_bytes)
                os.chmod(p["live_dylib"], 0o755)
                restored_sha = sha256_hex(orig_bytes)
                if p["orig_dylib"].is_file():
                    p["orig_dylib"].unlink()

    _remove_known_files_safe(p["backup_dir"], (state_name, sentry_name, "backup_manifest.json", "install_last.log"))
    clear_quarantine(app_bundle)
    expected_sha = str(state.get("orig_sentry_sha256", ""))
    if restored_sha:
        if expected_sha and restored_sha != expected_sha:
            raise SystemExit(f"Ошибка проверки отката SHA-256: ожидался {expected_sha}, получен {restored_sha}")
        print(f"Готово: русификатор удалён, оригинал восстановлен (SHA-256: {restored_sha}).")
    else:
        print("Готово: файлы русификатора удалены.")


def get_status(app_bundle: Path) -> tuple[bool, bool]:
    p = bundle_paths(app_bundle)
    state = read_state(p["state_path"])
    has_loc = (p["loc_dir"] / "ru_patch.gd").is_file() and (
        (p["loc_dir"] / "ru_RU.json").is_file() or (p["loc_dir"] / "ru_dict.json").is_file()
    )
    has_loader = p["live_dylib"].is_file() and (LOADER_MARKER in p["live_dylib"].read_bytes())
    has_auto = has_autoload_entry(p["override_path"])
    has_bridge = any((Path(b) / "mod.json").is_file() for b in state.get("bridge_dirs", []) if b) or any(
        (b / "mod.json").is_file() for b in _bridge_targets(p["macos_dir"])
    )
    installed = has_loc and ((has_loader and has_auto) or has_bridge)
    has_backup = p["state_path"].is_file() or p["orig_dylib"].is_file()
    return installed, has_backup


def _clean_user_path(raw: str) -> Path:
    s = raw.strip()
    if (s.startswith("'") and s.endswith("'")) or (s.startswith('"') and s.endswith('"')):
        s = s[1:-1]
    s = s.replace("\\ ", " ")
    return Path(s)


def _choose_bundle_interactive() -> Path | None:
    if sys.platform == "darwin" and shutil.which("osascript"):
        proc = subprocess.run(
            [
                "osascript",
                "-e",
                'POSIX path of (choose folder with prompt "Выберите папку Defilade или Defilade.app:")',
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            found = resolve_app_bundle(Path(proc.stdout.strip()))
            if found:
                return found
    raw = _safe_input("Перетащите Defilade.app сюда или введите путь к папке с игрой: ").strip()
    if not raw:
        return None
    return resolve_app_bundle(_clean_user_path(raw))


def _safe_input(prompt: str) -> str:
    try:
        return input(prompt)
    except EOFError:
        return ""


def run_interactive(initial_bundle: Path | None) -> int:
    print("========================================")
    print("  Defilade - Русификатор для macOS v1.5.4")
    print("========================================")
    app_bundle = initial_bundle
    if app_bundle is None:
        print("Автопоиск Steam не нашёл Defilade.app.")
        app_bundle = _choose_bundle_interactive()
        if app_bundle is None:
            print("Ошибка: Defilade.app не найден. Убедитесь, что игра установлена в Steam.")
            return 1

    while True:
        installed, _ = get_status(app_bundle)
        status_label = "установлен" if installed else "не установлен"
        print("")
        print(f"Игра:   {app_bundle}")
        print(f"Статус: {status_label}")
        print("")
        can_voice = (PAYLOAD_DIR / "voice").is_dir()
        if can_voice:
            tick = "x" if os.environ.get("NEORU_VOICE") == "yes" else " "
            print(f"  4) [{tick}] Озвучка обучения")
        print("  1) Установить русификатор")
        print("  2) Вернуть оригинал")
        print("  3) Выбрать другой путь к Defilade.app")
        print("  0) Выход")
        choice = _safe_input("\nВыберите действие: ").strip()
        if can_voice and choice == "4":
            os.environ["NEORU_VOICE"] = "no" if os.environ.get("NEORU_VOICE") == "yes" else "yes"
            continue
        if choice == "1":
            do_install(app_bundle)
            print("Запустите Defilade через Steam. Русский язык включится автоматически.")
            _safe_input("\nНажмите Enter для выхода...")
            return 0
        elif choice == "2":
            do_uninstall(app_bundle)
            _safe_input("\nНажмите Enter для выхода...")
            return 0
        elif choice == "3":
            picked = _choose_bundle_interactive()
            if picked is not None:
                app_bundle = picked
            else:
                print("В указанном пути не найден Defilade.app.")
        elif choice == "0" or choice == "":
            return 0
        else:
            print("Неизвестный пункт меню, выберите 1, 2, 3 или 0.")


if mode == "interactive":
    raise SystemExit(run_interactive(detect_app_bundle(explicit_dir_s)))

resolved = detect_app_bundle(explicit_dir_s)
if resolved is None:
    print(
        'Ошибка: приложение Defilade.app не найдено. Укажите путь: sh install-macos.sh --install --game-dir "/путь/к/Defilade.app"',
        file=sys.stderr,
    )
    raise SystemExit(1)

if mode == "install":
    do_install(resolved)
elif mode == "uninstall":
    do_uninstall(resolved)
elif mode == "status":
    inst, bak = get_status(resolved)
    print(f"GAME_DIR={resolved}")
    print(f"INSTALLED={inst}")
    print(f"HAS_BACKUP={bak}")
PY
)
exec "$PYTHON_BIN" -c "$PY_CODE" "$MODE" "$GAME_DIR" "$SCRIPT_DIR" "$PAYLOAD_DIR" "$APP_ID" "$APP_NAME" "$GAME_BIN" "$PCK_FILE" "$SENTRY_DYLIB" "$SENTRY_ORIG" "$BACKUP_DIR" "$STATE_FILE"
