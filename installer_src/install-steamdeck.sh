#!/bin/sh
set -eu

# Defilade - Русификатор v1.2 (Steam Deck / Linux Proton)
# Устанавливает neoru_loc/, безопасный загрузчик libsentry и запись NeoLocRu в override.cfg.

APP_ID="5246700"
GAME_EXE="Defilade.exe"
PCK_FILE="Defilade.pck"
SENTRY_DLL="libsentry.windows.release.x86_64.dll"
SENTRY_ORIG="libsentry_orig.dll"
BACKUP_DIR="ru_backup_orig"
STATE_FILE="defilade_loader_state.json"

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PAYLOAD_DIR="$SCRIPT_DIR/payload"

MODE="install"
GAME_DIR=""

usage() {
    cat <<EOF
Defilade - Русификатор (Steam Deck / Linux Proton)

Использование:
  sh install-steamdeck.sh [путь_к_папке_игры]
  sh install-steamdeck.sh --uninstall [путь_к_папке_игры]
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --uninstall|-u)
            MODE="uninstall"
            shift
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

is_valid_game_dir() {
    [ -n "$1" ] && [ -f "$1/$GAME_EXE" ] && [ -f "$1/$PCK_FILE" ]
}

detect_game_dir() {
    if is_valid_game_dir "$GAME_DIR"; then
        printf "%s\n" "$GAME_DIR"
        return 0
    fi
    for folder in "Defilade"; do
        for base in \
            "$HOME/.local/share/Steam/steamapps/common" \
            "$HOME/.steam/steam/steamapps/common" \
            "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/common" \
            "/run/media/mmcblk0p1/steamapps/common"
        do
            cand="$base/$folder"
            if is_valid_game_dir "$cand"; then
                printf "%s\n" "$cand"
                return 0
            fi
        done
    done
    for vdf in \
        "$HOME/.local/share/Steam/steamapps/libraryfolders.vdf" \
        "$HOME/.steam/steam/steamapps/libraryfolders.vdf" \
        "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/libraryfolders.vdf"
    do
        if [ -f "$vdf" ]; then
            paths="$(grep '"path"' "$vdf" 2>/dev/null | sed -E 's/.*"path"[[:space:]]+"([^"]+)".*/\1/' || true)"
            for lib in $paths; do
                for folder in "Defilade"; do
                    cand="$lib/steamapps/common/$folder"
                    if is_valid_game_dir "$cand"; then
                        printf "%s\n" "$cand"
                        return 0
                    fi
                done
            done
        fi
    done
    if is_valid_game_dir "$SCRIPT_DIR"; then
        printf "%s\n" "$SCRIPT_DIR"
        return 0
    fi
    return 1
}

RESOLVED_DIR="$(detect_game_dir || true)"
if ! is_valid_game_dir "$RESOLVED_DIR"; then
    echo "Ошибка: папка игры Defilade не найдена. Укажите путь аргументом: sh install-steamdeck.sh \"/путь/к/Defilade\"" >&2
    exit 1
fi

PYTHON_BIN=""
for p in python3 python; do
    if command -v "$p" >/dev/null 2>&1; then
        PYTHON_BIN="$p"
        break
    fi
done
if [ -z "$PYTHON_BIN" ]; then
    echo "Ошибка: требуется python3 (предустановлен на SteamOS и большинстве Linux)." >&2
    exit 1
fi

"$PYTHON_BIN" - "$MODE" "$RESOLVED_DIR" "$PAYLOAD_DIR" "$SENTRY_DLL" "$SENTRY_ORIG" "$BACKUP_DIR" "$STATE_FILE" <<'PY'
import hashlib
import json
import os
import sys
from pathlib import Path

_, mode, game_dir_s, payload_dir_s, sentry_name, sentry_orig_name, backup_name, state_name = sys.argv
game_dir = Path(game_dir_s)
payload_dir = Path(payload_dir_s)
backup_dir = game_dir / backup_name
state_path = backup_dir / state_name
override_path = game_dir / "override.cfg"
live_dll = game_dir / sentry_name
orig_dll = game_dir / sentry_orig_name
autoload_key = "NeoLocRu"
autoload_line = 'NeoLocRu="*res://neoru_loc/ru_patch.gd"'
marker = b"[neoru_loader]"


def atomic_write(dst: Path, data: bytes) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".neoru_tmp")
    tmp.write_bytes(data)
    tmp.replace(dst)


def merge_override(path: Path) -> None:
    lines = path.read_text(encoding="utf-8-sig").splitlines() if path.is_file() else []
    out = []
    in_auto = False
    saw_auto = False
    wrote = False
    for line in lines:
        t = line.strip()
        if t.startswith("[") and t.endswith("]"):
            if in_auto and not wrote:
                out.append(autoload_line)
                wrote = True
            in_auto = t == "[autoload]"
            if in_auto:
                saw_auto = True
            out.append(line)
            continue
        if in_auto and t.startswith(autoload_key) and "=" in t and t.split("=", 1)[0].strip() == autoload_key:
            if not wrote:
                out.append(autoload_line)
                wrote = True
            continue
        out.append(line)
    if in_auto and not wrote:
        out.append(autoload_line)
    if not saw_auto:
        if out and out[-1].strip():
            out.append("")
        out.extend(["[autoload]", "", autoload_line])
    atomic_write(path, ("\n".join(out).rstrip("\n") + "\n").encode("utf-8"))


def remove_from_override(path: Path) -> bool:
    if not path.is_file():
        return False
    lines = path.read_text(encoding="utf-8-sig").splitlines()
    out = []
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
        if in_auto and "=" in t and t.split("=", 1)[0].strip() == autoload_key:
            continue
        if in_auto and t and not t.startswith((";", "#")):
            remaining_auto += 1
        elif not in_auto and t:
            other_lines += 1
        out.append(line)
    if remaining_auto == 0 and other_lines == 0:
        path.unlink()
        return False
    atomic_write(path, ("\n".join(out).strip() + "\n").encode("utf-8"))
    return remaining_auto > 0


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _try_rmdir(folder: Path) -> None:
    try:
        if not folder.is_symlink():
            folder.rmdir()
    except OSError:
        pass


def _safe_child(root: Path, rel: str) -> Path | None:
    norm = rel.replace("\\", "/")
    if not norm or norm.startswith("/") or "\0" in norm or ":" in norm:
        return None
    parts = norm.split("/")
    if any(not p or p in (".", "..") for p in parts):
        return None
    if root.is_symlink() or not root.is_dir():
        return None
    cur = root
    for part in parts:
        cur = cur / part
        if cur.is_symlink():
            return None
    try:
        cur.resolve(strict=False).relative_to(root.resolve(strict=False))
    except ValueError:
        return None
    return cur


def _remove_owned_files(root: Path, owned_files: list[Path]) -> None:
    dirs: set[Path] = set()
    for fpath in owned_files:
        if fpath.is_file() and not fpath.is_symlink():
            fpath.unlink(missing_ok=True)
        cur = fpath.parent
        while cur != root and cur != cur.parent:
            dirs.add(cur)
            cur = cur.parent
    for folder in sorted(dirs, key=lambda p: len(p.parts), reverse=True):
        _try_rmdir(folder)
    _try_rmdir(root)


def _sync_owned_tree(src_root: Path, dst_root: Path, prev_files: dict[str, str]) -> dict[str, str]:
    if dst_root.is_symlink():
        raise SystemExit(f"Символическая ссылка в целевом каталоге: {dst_root}")
    new_files: dict[str, str] = {}
    dst_root.mkdir(parents=True, exist_ok=True)
    for src in sorted(src_root.rglob("*")):
        if src.is_symlink() or not src.is_file():
            continue
        rel = src.relative_to(src_root).as_posix()
        dst = _safe_child(dst_root, rel)
        if dst is None:
            continue
        data = src.read_bytes()
        atomic_write(dst, data)
        new_files[rel] = _sha256_bytes(data)
    stale: list[Path] = []
    for rel, expected_sha in prev_files.items():
        if rel in new_files:
            continue
        old_file = _safe_child(dst_root, rel)
        if old_file is not None and old_file.is_file() and _sha256_bytes(old_file.read_bytes()) == expected_sha:
            stale.append(old_file)
    if stale:
        _remove_owned_files(dst_root, stale)
    return new_files


def _remove_bridge_dir(mods_root: Path, raw_dir: str, files_map: dict[str, str]) -> None:
    if game_dir.is_symlink() or mods_root.is_symlink() or not mods_root.is_dir():
        return
    sp = Path(raw_dir)
    if sp.is_absolute():
        try:
            rel_mods = sp.relative_to(mods_root).as_posix()
        except ValueError:
            return
    else:
        rel_game = _safe_child(game_dir, raw_dir)
        if rel_game is None:
            return
        try:
            rel_mods = rel_game.relative_to(mods_root).as_posix()
        except ValueError:
            return
    safe_sp = _safe_child(mods_root, rel_mods)
    if safe_sp is None or not safe_sp.is_dir() or safe_sp == mods_root:
        return
    owned: list[Path] = []
    for rel, expected_sha in files_map.items():
        fp = _safe_child(safe_sp, str(rel))
        if fp is not None and fp.is_file() and expected_sha and _sha256_bytes(fp.read_bytes()) == str(expected_sha):
            owned.append(fp)
    _remove_owned_files(safe_sp, owned)


if mode == "install":
    src_files = payload_dir / "files" / "neoru_loc"
    dst_loc = game_dir / "neoru_loc"
    if not src_files.is_dir():
        raise SystemExit(f"Не найдены файлы локализации: {src_files}")
    prev_state = json.loads(state_path.read_text("utf-8")) if state_path.is_file() else {}
    raw_prev_loc = prev_state.get("loc_files")
    prev_loc_files = {str(k): str(v) for k, v in raw_prev_loc.items()} if isinstance(raw_prev_loc, dict) else {}
    loc_files = _sync_owned_tree(src_files, dst_loc, prev_loc_files)

    loader_src = payload_dir / "loader" / sentry_name
    loader_bytes = loader_src.read_bytes()
    created_orig = bool(prev_state.get("created_sentry_orig", False))
    backup_sentry_sha = str(prev_state.get("backup_sentry_sha256", ""))
    live_bytes = live_dll.read_bytes() if live_dll.is_file() else b""
    live_is_ours = bool(live_bytes) and (marker in live_bytes)
    live_low = live_bytes.lower()
    live_is_third_party = bool(live_bytes) and not live_is_ours and any(
        sig in live_low for sig in (b"defiladese", b"defilade_se", b"libsentry_orig")
    )
    has_explicit_se = (
        (game_dir / "DefiladeSE.dll").is_file()
        or (game_dir / "mods" / "DefiladeSE").is_dir()
        or (game_dir / "mods" / "defilade_se").is_dir()
    )
    se_detected = has_explicit_se or live_is_third_party
    bak_copy = backup_dir / sentry_name
    mods_root = game_dir / "mods"
    local_bridge_dst = mods_root / "neoru_loc_bridge"
    raw_prev_bridge_files = prev_state.get("bridge_files")
    prev_bridge_files = raw_prev_bridge_files if isinstance(raw_prev_bridge_files, dict) else {}

    def cleanup_stale_bridges() -> None:
        seen: list[str] = []
        for stale_dir in list(prev_state.get("bridge_dirs", [])) + [str(local_bridge_dst)]:
            if stale_dir not in seen:
                seen.append(stale_dir)
        for stale_dir in seen:
            raw_map = prev_bridge_files.get(stale_dir)
            fmap = {str(k): str(v) for k, v in raw_map.items()} if isinstance(raw_map, dict) else {}
            _remove_bridge_dir(mods_root, stale_dir, fmap)

    if se_detected and not live_is_ours:
        bridge_src = payload_dir / "loader" / "defilade_se_bridge"
        bridge_dst = local_bridge_dst
        bridge_dst.parent.mkdir(parents=True, exist_ok=True)
        old_raw = prev_bridge_files.get(str(bridge_dst))
        old_map = {str(k): str(v) for k, v in old_raw.items()} if isinstance(old_raw, dict) else {}
        new_bridge_map = _sync_owned_tree(bridge_src, bridge_dst, old_map)
        state = {
            "mode": "defilade_se_bridge",
            "created_sentry_orig": False,
            "bridge_dirs": [str(bridge_dst)],
            "bridge_files": {str(bridge_dst): new_bridge_map},
            "loc_files": loc_files,
        }
    elif live_is_ours:
        cleanup_stale_bridges()
        atomic_write(live_dll, loader_bytes)
        merge_override(override_path)
        state = {
            "mode": "loader_shared",
            "created_sentry_orig": created_orig,
            "backup_sentry_sha256": backup_sentry_sha,
            "loader_sha256": _sha256_bytes(loader_bytes),
            "bridge_dirs": [],
            "bridge_files": {},
            "loc_files": loc_files,
        }
    else:
        cleanup_stale_bridges()
        if live_dll.is_file():
            atomic_write(orig_dll, live_bytes)
            created_orig = True
            atomic_write(bak_copy, live_bytes)
            backup_sentry_sha = _sha256_bytes(live_bytes)
        atomic_write(live_dll, loader_bytes)
        merge_override(override_path)
        state = {
            "mode": "loader_fresh",
            "created_sentry_orig": created_orig,
            "backup_sentry_sha256": backup_sentry_sha,
            "loader_sha256": _sha256_bytes(loader_bytes),
            "bridge_dirs": [],
            "bridge_files": {},
            "loc_files": loc_files,
        }

    atomic_write(state_path, (json.dumps(state, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    print("Готово: русификатор Defilade установлен.")
elif mode == "uninstall":
    state = json.loads(state_path.read_text("utf-8")) if state_path.is_file() else {}
    dst_loc = game_dir / "neoru_loc"
    if dst_loc.is_dir() and not dst_loc.is_symlink():
        raw_loc = state.get("loc_files")
        owned_loc: list[Path] = []
        if isinstance(raw_loc, dict):
            for rel, expected_sha in raw_loc.items():
                fp = _safe_child(dst_loc, str(rel))
                if fp is not None and fp.is_file() and expected_sha and _sha256_bytes(fp.read_bytes()) == str(expected_sha):
                    owned_loc.append(fp)
        _remove_owned_files(dst_loc, owned_loc)
    mods_root = game_dir / "mods"
    raw_bridge_files = state.get("bridge_files")
    bridge_files = raw_bridge_files if isinstance(raw_bridge_files, dict) else {}
    for bdir in state.get("bridge_dirs", []):
        raw_map = bridge_files.get(bdir)
        fmap = {str(k): str(v) for k, v in raw_map.items()} if isinstance(raw_map, dict) else {}
        _remove_bridge_dir(mods_root, str(bdir), fmap)
    has_other_autoloads = remove_from_override(override_path)
    expected_bak_sha = str(state.get("backup_sentry_sha256") or "")
    expected_loader_sha = str(state.get("loader_sha256") or "")
    if state.get("created_sentry_orig") and state.get("mode") != "defilade_se_bridge" and not has_other_autoloads:
        live_ok = (not live_dll.exists()) or (
            live_dll.is_file() and not live_dll.is_symlink()
            and expected_loader_sha and _sha256_bytes(live_dll.read_bytes()) == expected_loader_sha
        )
        src_restore = orig_dll if orig_dll.is_file() else (backup_dir / sentry_name)
        if live_ok and src_restore.is_file() and not src_restore.is_symlink():
            src_bytes = src_restore.read_bytes()
            if not expected_bak_sha or _sha256_bytes(src_bytes) == expected_bak_sha:
                atomic_write(live_dll, src_bytes)
                if orig_dll.is_file() and not orig_dll.is_symlink():
                    orig_dll.unlink()
    if backup_dir.is_dir() and not backup_dir.is_symlink():
        owned_baks: list[Path] = []
        bak_copy = backup_dir / sentry_name
        if bak_copy.is_file() and not bak_copy.is_symlink():
            if expected_bak_sha and _sha256_bytes(bak_copy.read_bytes()) == expected_bak_sha:
                owned_baks.append(bak_copy)
        if state_path.is_file() and not state_path.is_symlink():
            owned_baks.append(state_path)
        _remove_owned_files(backup_dir, owned_baks)
    print("Готово: русификатор Defilade удалён, оригинальные файлы восстановлены.")
PY
