#!/bin/sh
set -eu

# Defilade - Русификатор v1.2 (macOS Apple Silicon / Intel)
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
GAME_DIR=""

usage() {
    cat <<EOF
Defilade - Русификатор для macOS

Использование:
  sh install-macos.sh --install [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --uninstall [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --status [--game-dir "/путь/к/Defilade.app"]
  sh install-macos.sh --interactive [--game-dir "/путь/к/Defilade.app"]
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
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

PYTHON_BIN=""
for p in python3 /usr/bin/python3 /opt/homebrew/bin/python3 python; do
    if command -v "$p" >/dev/null 2>&1; then
        PYTHON_BIN="$p"
        break
    fi
done
if [ -z "$PYTHON_BIN" ]; then
    echo "Ошибка: требуется python3 (установите Xcode Command Line Tools: xcode-select --install)." >&2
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
    tmp = dst.with_name(dst.name + ".neoru_tmp")
    tmp.write_bytes(data)
    tmp.replace(dst)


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


def _bridge_targets(macos_dir: Path) -> list[Path]:
    env_dir = os.environ.get("NEORU_DEFILADESE_MODS_DIR", "").strip()
    if env_dir:
        return [Path(env_dir) / "neoru_loc_bridge"]
    targets = [
        Path.home() / "Library" / "Application Support" / "Godot" / "app_userdata" / "Defilade" / "mods" / "neoru_loc_bridge"
    ]
    local_mods = macos_dir / "mods"
    if local_mods.is_dir():
        targets.append(local_mods / "neoru_loc_bridge")
    return targets


def _has_explicit_se(macos_dir: Path) -> bool:
    if any(
        (
            (macos_dir / "DefiladeSE.dylib").is_file(),
            (macos_dir / "DefiladeSE.dll").is_file(),
            (macos_dir / "mods" / "DefiladeSE").is_dir(),
            (macos_dir / "mods" / "defilade_se").is_dir(),
        )
    ):
        return True
    env_dir = os.environ.get("NEORU_DEFILADESE_MODS_DIR", "").strip()
    mods_dir = (
        Path(env_dir)
        if env_dir
        else Path.home() / "Library" / "Application Support" / "Godot" / "app_userdata" / "Defilade" / "mods"
    )
    return (mods_dir / "DefiladeSE").is_dir() or (mods_dir / "defilade_se").is_dir()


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


def _copy_payload_files_safe(src_root: Path, dst_root: Path) -> list[str]:
    _reject_symlink_path(dst_root)
    dst_root.mkdir(parents=True, exist_ok=True)
    installed: list[str] = []
    for src_file in sorted(p for p in src_root.rglob("*") if p.is_file()):
        rel = src_file.relative_to(src_root)
        cur = dst_root
        for part in rel.parts[:-1]:
            cur = cur / part
            _reject_symlink_path(cur)
            cur.mkdir(exist_ok=True)
        dst_file = dst_root / rel
        _reject_symlink_path(dst_file)
        atomic_write(dst_file, src_file.read_bytes())
        installed.append(rel.as_posix())
    return installed


def _remove_known_files_safe(root: Path, rel_paths: list[str] | tuple[str, ...]) -> None:
    if root.is_symlink() or not root.is_dir():
        return
    parent_dirs: list[Path] = []
    for rel in rel_paths:
        target = root / rel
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
    candidates = [Path(p) for p in prev_state.get("bridge_dirs", []) if p] + _bridge_targets(macos_dir)
    for sp in candidates:
        _remove_known_files_safe(sp, KNOWN_BRIDGE_FILES)


def do_install(app_bundle: Path) -> None:
    p = bundle_paths(app_bundle)
    src_files = PAYLOAD_DIR / "files" / "neoru_loc"
    if not src_files.is_dir():
        raise SystemExit(f"Не найдены файлы локализации: {src_files}")
    loader_src = PAYLOAD_DIR / "loader" / sentry_name
    if not loader_src.is_file():
        raise SystemExit(f"Не найден загрузчик macOS: {loader_src}")

    _reject_symlink_path(p["backup_dir"])
    installed_loc_files = _copy_payload_files_safe(src_files, p["loc_dir"])

    loader_bytes = loader_src.read_bytes()
    loader_sha = sha256_hex(loader_bytes)
    prev_state = read_state(p["state_path"])
    created_orig = bool(prev_state.get("created_sentry_orig", False))
    orig_sha = str(prev_state.get("orig_sentry_sha256", ""))

    live_bytes = p["live_dylib"].read_bytes() if p["live_dylib"].is_file() else b""
    live_is_ours = bool(live_bytes) and (LOADER_MARKER in live_bytes)
    live_low = live_bytes.lower()
    live_is_third_party = bool(live_bytes) and not live_is_ours and any(sig in live_low for sig in THIRD_PARTY_SIGS)
    se_detected = _has_explicit_se(p["macos_dir"]) or live_is_third_party

    if se_detected and not live_is_ours:
        bridge_src = PAYLOAD_DIR / "loader" / "defilade_se_bridge"
        if not bridge_src.is_dir():
            raise SystemExit(f"Не найдены файлы моста DefiladeSE: {bridge_src}")
        installed_bridges: list[str] = []
        for dst_b in _bridge_targets(p["macos_dir"]):
            _copy_payload_files_safe(bridge_src, dst_b)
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
        cleanup_stale_bridges(p["macos_dir"], prev_state)
        atomic_write(p["live_dylib"], loader_bytes)
        os.chmod(p["live_dylib"], 0o755)
        adhoc_sign_dylib(p["live_dylib"])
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
        if p["live_dylib"].is_file():
            orig_sha = sha256_hex(live_bytes)
            atomic_write(p["orig_dylib"], live_bytes)
            created_orig = True
            atomic_write(p["backup_dir"] / sentry_name, live_bytes)
        atomic_write(p["live_dylib"], loader_bytes)
        os.chmod(p["live_dylib"], 0o755)
        adhoc_sign_dylib(p["live_dylib"])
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

    atomic_write(p["state_path"], (json.dumps(state, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    clear_quarantine(app_bundle)
    print(f"Готово: русификатор Defilade установлен в {app_bundle}")


def do_uninstall(app_bundle: Path) -> None:
    p = bundle_paths(app_bundle)
    state = read_state(p["state_path"])
    known_loc = list(state.get("installed_loc_files") or KNOWN_LOC_FALLBACK_FILES)
    _remove_known_files_safe(p["loc_dir"], known_loc)
    for bdir in state.get("bridge_dirs", []):
        _remove_known_files_safe(Path(bdir), KNOWN_BRIDGE_FILES)
    has_other_autoloads = remove_from_override(p["override_path"])

    restored_sha = ""
    if state.get("created_sentry_orig") and state.get("mode") != "defilade_se_bridge" and not has_other_autoloads:
        bak_copy = p["backup_dir"] / sentry_name
        src_restore = p["orig_dylib"] if p["orig_dylib"].is_file() else bak_copy
        if src_restore.is_file():
            orig_bytes = src_restore.read_bytes()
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
    print("  Defilade - Русификатор для macOS v1.2")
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
        print("  1) Установить русификатор")
        print("  2) Вернуть оригинал")
        print("  3) Выбрать другой путь к Defilade.app")
        print("  0) Выход")
        choice = _safe_input("\nВыберите действие [1/2/3/0]: ").strip()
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
