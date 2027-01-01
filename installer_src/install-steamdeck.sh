#!/bin/sh
set -eu

# Defilade - Русификатор v1.5.4 (Steam Deck / Linux Proton)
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
export NEORU_VOICE="${NEORU_VOICE:-auto}"
GAME_DIR=""

usage() {
    cat <<EOF
Defilade - Русификатор (Steam Deck / Linux Proton)

Для установки с голосом добавьте --voice. Для установки без него добавьте --no-voice.
Использование:
  sh install-steamdeck.sh [--install] [--game-dir "/путь/к/Defilade"]
  sh install-steamdeck.sh --uninstall [--game-dir "/путь/к/Defilade"]
  sh install-steamdeck.sh --status [--game-dir "/путь/к/Defilade"]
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
        --uninstall|--restore|-u)
            MODE="uninstall"
            shift
            ;;
        --status|-s)
            MODE="status"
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
        -*)
            echo "Ошибка: неизвестный параметр: $1" >&2
            usage >&2
            exit 1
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
            old_ifs="$IFS"
            IFS='
'
            for lib in $paths; do
                IFS="$old_ifs"
                [ -n "$lib" ] || continue
                for folder in "Defilade"; do
                    cand="$lib/steamapps/common/$folder"
                    if is_valid_game_dir "$cand"; then
                        printf "%s\n" "$cand"
                        return 0
                    fi
                done
            done
            IFS="$old_ifs"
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

if [ "$MODE" = install ] && [ -d "$PAYLOAD_DIR/voice" ] && [ "$NEORU_VOICE" = auto ] && [ -t 0 ]; then
    printf "Озвучка обучения [д/Н]? "
    read -r answer || answer=""
    case "$answer" in д|Д|да|Да|y|Y|yes) export NEORU_VOICE=yes ;; esac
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


def _safe_child(root: Path, rel: str, *, allow_missing_root: bool = False) -> Path | None:
    norm = rel.replace("\\", "/")
    if not norm or norm.startswith("/") or "\0" in norm or ":" in norm:
        return None
    parts = norm.split("/")
    if any(not p or p in (".", "..") for p in parts):
        return None
    if root.is_symlink():
        return None
    if root.exists():
        if not root.is_dir():
            return None
    elif not allow_missing_root:
        return None
    cur = root
    for idx, part in enumerate(parts):
        cur = cur / part
        if cur.is_symlink():
            return None
        if idx < len(parts) - 1 and cur.exists() and not cur.is_dir():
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


def _plan_owned_tree(
    src_root: Path, dst_root: Path, prev_files: dict[str, str]
) -> tuple[dict[str, str], list[tuple[Path, bytes]], list[Path]]:
    if dst_root.is_symlink() or (dst_root.exists() and not dst_root.is_dir()):
        raise SystemExit(f"Символическая ссылка или недопустимый путь в целевом каталоге: {dst_root}")
    lesson = lesson_data(payload_dir) if src_root == payload_dir / "files/neoru_loc" else None
    new_files: dict[str, str] = {}
    pending: list[tuple[Path, bytes]] = []
    for src in sorted(src_root.rglob("*")):
        if src.is_symlink():
            raise SystemExit(f"Ссылка в пакете {src}")
        if not src.is_file():
            continue
        rel = src.relative_to(src_root).as_posix()
        dst = _safe_child(dst_root, rel, allow_missing_root=True)
        if dst is None or dst.is_symlink() or (dst.exists() and not dst.is_file()):
            raise SystemExit(f"Небезопасный путь {rel}")
        data = lesson if rel == "first_battle.ru" and lesson is not None else src.read_bytes()
        new_files[rel] = _sha256_bytes(data)
        if dst.exists() and _sha256_bytes(dst.read_bytes()) not in (prev_files.get(rel), new_files[rel]):
            raise SystemExit(f"Файл изменён или принадлежит другой установке {dst}")
        pending.append((dst, data))
    stale: list[Path] = []
    if dst_root.is_dir():
        for rel, expected_sha in prev_files.items():
            if rel in new_files:
                continue
            old_file = _safe_child(dst_root, rel)
            if old_file is not None and old_file.is_file() and _sha256_bytes(old_file.read_bytes()) == expected_sha:
                stale.append(old_file)
    return new_files, pending, stale


def _commit_owned_tree(
    dst_root: Path,
    new_files: dict[str, str],
    pending: list[tuple[Path, bytes]],
    stale: list[Path],
) -> dict[str, str]:
    dst_root.mkdir(parents=True, exist_ok=True)
    for dst, data in pending:
        atomic_write(dst, data)
    if stale:
        _remove_owned_files(dst_root, stale)
    return new_files


def has_autoload_entry(path: Path) -> bool:
    if not path.is_file():
        return False
    in_auto = False
    for line in path.read_text(encoding="utf-8-sig").splitlines():
        t = line.strip()
        if t.startswith("[") and t.endswith("]"):
            in_auto = t == "[autoload]"
            continue
        if in_auto and "=" in t and t.split("=", 1)[0].strip() == autoload_key:
            return True
    return False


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


for path in (backup_dir, state_path, live_dll, orig_dll, override_path, backup_dir / sentry_name, game_dir / "mods", game_dir / "neoru_loc"):
    if path.is_symlink():
        raise SystemExit(f"Обнаружена ссылка {path}")


def _dir_has_entries(path: Path) -> bool:
    try:
        return path.is_dir() and not path.is_symlink() and any(path.iterdir())
    except OSError:
        return False


def _is_genuine_dll_bytes(data: bytes) -> bool:
    low = data.lower()
    return bool(data) and (marker not in data) and not any(
        sig in low for sig in (b"defiladese", b"defilade_se", b"libsentry_orig")
    )


def _preserve_prev_dll(src: Path, backup_dir: Path) -> None:
    if not src.is_file() or src.is_symlink():
        return
    data = src.read_bytes()
    dst = backup_dir / f"libsentry_orig.prev.{_sha256_bytes(data)[:8]}.dll"
    if not dst.exists():
        atomic_write(dst, data)


def plan_verify_original(state) -> tuple[bytes | None, bytes | None]:
    if not state.get("created_sentry_orig"):
        return None, None
    if live_dll.is_file() and marker not in live_dll.read_bytes():
        return None, None
    original = state.get("backup_sentry_sha256")
    private = backup_dir / sentry_name
    restore_orig = None
    if not orig_dll.is_file() and private.is_file() and _is_genuine_dll_bytes(private.read_bytes()):
        restore_orig = private.read_bytes()
    effective_orig = restore_orig if restore_orig is not None else (orig_dll.read_bytes() if orig_dll.is_file() else b"")
    if not effective_orig or not _is_genuine_dll_bytes(effective_orig):
        raise SystemExit("Повреждён или отсутствует общий оригинал. Выполните проверку файлов игры в Steam.")
    archive_orig = None
    if original and _sha256_bytes(effective_orig) != original:
        prev_dst = backup_dir / f"libsentry_orig.prev.{_sha256_bytes(effective_orig)[:8]}.dll"
        if prev_dst.is_symlink():
            raise SystemExit(f"Обнаружена ссылка {prev_dst}")
        archive_orig = effective_orig
    return restore_orig, archive_orig


if mode == "status":
    state = json.loads(state_path.read_text("utf-8")) if state_path.is_file() else {}
    dst_loc = game_dir / "neoru_loc"
    has_loc = (dst_loc / "ru_patch.gd").is_file() and (
        (dst_loc / "ru_RU.json").is_file() or (dst_loc / "ru_dict.json").is_file()
    )
    has_loader = live_dll.is_file() and (marker in live_dll.read_bytes())
    has_auto = has_autoload_entry(override_path)
    has_bridge = (game_dir / "mods" / "neoru_loc_bridge" / "mod.json").is_file() or any(
        (Path(b) / "mod.json").is_file() for b in state.get("bridge_dirs", []) if b
    )
    installed = has_loc and ((has_loader and has_auto) or has_bridge)
    has_backup = state_path.is_file() or orig_dll.is_file()
    print(f"GAME_DIR={game_dir}")
    print(f"INSTALLED={installed}")
    print(f"HAS_BACKUP={has_backup}")
elif mode == "install":
    src_files = payload_dir / "files" / "neoru_loc"
    dst_loc = game_dir / "neoru_loc"
    if not src_files.is_dir():
        raise SystemExit(f"Не найдены файлы локализации: {src_files}")
    loader_src = payload_dir / "loader" / sentry_name
    if loader_src.is_symlink() or not loader_src.is_file():
        raise SystemExit(f"Не найден загрузчик локализации: {loader_src}")
    loader_bytes = loader_src.read_bytes()
    if marker not in loader_bytes:
        raise SystemExit("Повреждён загрузчик локализации в пакете.")

    prev_state = json.loads(state_path.read_text("utf-8")) if state_path.is_file() else {}
    restore_orig_bytes, archive_orig_bytes = plan_verify_original(prev_state)
    peer_path = game_dir / ".neoru_mod_loader.json"
    if peer_path.is_symlink():
        raise SystemExit("Ссылка на состояние мода.")
    peer_state = json.loads(peer_path.read_bytes()) if peer_path.is_file() else {}

    live_bytes = live_dll.read_bytes() if live_dll.is_file() else b""
    live_is_ours = bool(live_bytes) and (marker in live_bytes)
    live_low = live_bytes.lower()
    live_is_third_party = bool(live_bytes) and not live_is_ours and any(
        sig in live_low for sig in (b"defiladese", b"defilade_se", b"libsentry_orig")
    )
    has_explicit_se = (
        (game_dir / "DefiladeSE.dll").is_file()
        or _dir_has_entries(game_dir / "mods" / "DefiladeSE")
        or _dir_has_entries(game_dir / "mods" / "defilade_se")
    )
    se_active = live_is_third_party or (game_dir / "DefiladeSE.dll").is_file()

    archive_stale_orig = False
    if orig_dll.exists() and not live_is_ours and not se_active:
        orig_bytes_pre = orig_dll.read_bytes() if orig_dll.is_file() else b""
        if not (_is_genuine_dll_bytes(orig_bytes_pre) and orig_bytes_pre == live_bytes):
            if orig_bytes_pre:
                prev_dst = backup_dir / f"libsentry_orig.prev.{_sha256_bytes(orig_bytes_pre)[:8]}.dll"
                if prev_dst.is_symlink():
                    raise SystemExit(f"Обнаружена ссылка {prev_dst}")
            archive_stale_orig = True

    adopt = not prev_state and not peer_state and live_is_ours
    adopt_bytes: bytes | None = None
    if adopt:
        bak_cand = orig_dll if (orig_dll.is_file() and _is_genuine_dll_bytes(orig_dll.read_bytes())) else (
            backup_dir / sentry_name if ((backup_dir / sentry_name).is_file() and _is_genuine_dll_bytes((backup_dir / sentry_name).read_bytes())) else None
        )
        if bak_cand is None:
            raise SystemExit("Загрузчик без подтверждённого оригинала. Выполните проверку файлов игры в Steam.")
        adopt_bytes = bak_cand.read_bytes()

    raw_prev_loc = prev_state.get("loc_files")
    prev_loc_files = {str(k): str(v) for k, v in raw_prev_loc.items()} if isinstance(raw_prev_loc, dict) else {}
    loc_plan = _plan_owned_tree(src_files, dst_loc, prev_loc_files)

    mods_root = game_dir / "mods"
    local_bridge_dst = mods_root / "neoru_loc_bridge"
    raw_prev_bridge_files = prev_state.get("bridge_files")
    prev_bridge_files = raw_prev_bridge_files if isinstance(raw_prev_bridge_files, dict) else {}
    bridge_plan = None
    if se_active and not live_is_ours:
        bridge_src = payload_dir / "loader" / "defilade_se_bridge"
        if not bridge_src.is_dir() or bridge_src.is_symlink():
            raise SystemExit(f"Не найдены файлы моста DefiladeSE: {bridge_src}")
        old_raw = prev_bridge_files.get(str(local_bridge_dst))
        old_map = {str(k): str(v) for k, v in old_raw.items()} if isinstance(old_raw, dict) else {}
        bridge_plan = _plan_owned_tree(bridge_src, local_bridge_dst, old_map)

    # All preflight checks passed; begin mutations.
    if restore_orig_bytes is not None:
        atomic_write(orig_dll, restore_orig_bytes)
    if archive_orig_bytes is not None:
        _preserve_prev_dll(orig_dll, backup_dir)
    if archive_stale_orig:
        _preserve_prev_dll(orig_dll, backup_dir)
        if orig_dll.is_file() and not orig_dll.is_symlink():
            orig_dll.unlink()
    if adopt and adopt_bytes is not None and not orig_dll.is_file():
        atomic_write(orig_dll, adopt_bytes)

    loc_files = _commit_owned_tree(dst_loc, *loc_plan)
    created_orig = bool(prev_state.get("created_sentry_orig", False))
    backup_sentry_sha = str(prev_state.get("backup_sentry_sha256", ""))
    bak_copy = backup_dir / sentry_name

    def cleanup_stale_bridges() -> None:
        seen: list[str] = []
        for stale_dir in list(prev_state.get("bridge_dirs", [])) + [str(local_bridge_dst)]:
            if stale_dir not in seen:
                seen.append(stale_dir)
        for stale_dir in seen:
            raw_map = prev_bridge_files.get(stale_dir)
            fmap = {str(k): str(v) for k, v in raw_map.items()} if isinstance(raw_map, dict) else {}
            _remove_bridge_dir(mods_root, stale_dir, fmap)

    if se_active and not live_is_ours:
        assert bridge_plan is not None
        local_bridge_dst.parent.mkdir(parents=True, exist_ok=True)
        new_bridge_map = _commit_owned_tree(local_bridge_dst, *bridge_plan)
        state = {
            "mode": "defilade_se_bridge",
            "created_sentry_orig": False,
            "bridge_dirs": [str(local_bridge_dst)],
            "bridge_files": {str(local_bridge_dst): new_bridge_map},
            "loc_files": loc_files,
        }
    elif live_is_ours:
        if adopt and adopt_bytes is not None:
            backup_sentry_sha = _sha256_bytes(adopt_bytes)
            created_orig = True
            atomic_write(bak_copy, adopt_bytes)
        # If ModMenu was installed first it may be removed first as well.
        # Only inherit the original for a recognised, active sibling with its own backup.
        sibling = game_dir / "neoru_mod" / "pult_shtaba.gd"
        if (not created_orig and orig_dll.is_file() and not orig_dll.is_symlink()
                and sibling.is_file() and not sibling.is_symlink()
                and override_path.is_file() and not override_path.is_symlink()
                and 'NeoModPult="*res://neoru_mod/pult_shtaba.gd"' in override_path.read_text(encoding="utf-8-sig").splitlines()
                and (live_bytes == loader_bytes or _sha256_bytes(live_bytes) ==
                     "88ba4f6781975058d457d1ae609a07227f7cc2ea8f0d7256042269919172df5e")):
            original = orig_dll.read_bytes()
            if original and marker not in original:
                created_orig = True
                backup_sentry_sha = _sha256_bytes(original)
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
        if has_explicit_se:
            print("Найдена папка mods/DefiladeSE при штатной DLL игры: включён загрузчик neoru_loader, папка mods/DefiladeSE сохранена.")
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

    if peer_state and state["mode"] == "loader_fresh" and created_orig:
        peer_state["orig"] = backup_sentry_sha
        peer_state["loader"] = state["loader_sha256"]
        atomic_write(peer_path, json.dumps(peer_state).encode())
    atomic_write(state_path, (json.dumps(state, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    print("Готово: русификатор Defilade установлен.")
elif mode == "uninstall":
    state = json.loads(state_path.read_text("utf-8")) if state_path.is_file() else {}
    restore_orig_bytes, archive_orig_bytes = plan_verify_original(state)
    if restore_orig_bytes is not None:
        atomic_write(orig_dll, restore_orig_bytes)
    if archive_orig_bytes is not None:
        _preserve_prev_dll(orig_dll, backup_dir)
    live_is_ours = live_dll.is_file() and marker in live_dll.read_bytes()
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
        src_restore = orig_dll if orig_dll.is_file() else (backup_dir / sentry_name)
        if live_is_ours and src_restore.is_file() and not src_restore.is_symlink():
            src_bytes = src_restore.read_bytes()
            if _is_genuine_dll_bytes(src_bytes):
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
