#!/usr/bin/env bash
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PORTABLE_APP="${ROOT_DIR}/build/CACSign.app"
DEST_APP="${CAC_SIGN_INSTALL_DEST:-/Applications/CACSign.app}"
BUNDLE_ID="com.aaronmontgomery.cacsign"
SERVICES_DIR="${HOME}/Library/Services"
REGISTER_DOCK=1
REBUILD=0

for arg in "$@"; do
  case "$arg" in
    --no-dock) REGISTER_DOCK=0 ;;
    --rebuild) REBUILD=1 ;;
    *) echo "Usage: $0 [--rebuild] [--no-dock]" >&2; exit 1 ;;
  esac
done

if [[ "${REBUILD}" -eq 1 || ! -d "${PORTABLE_APP}" ]]; then
  echo "[install-cacsign] Building ${PORTABLE_APP}..."
  python3 "${ROOT_DIR}/scripts/build_macos_app.py" "${PORTABLE_APP}" --replace --no-timestamp
fi

codesign --verify --strict --deep "${PORTABLE_APP}"

if [[ -d "${DEST_APP}" ]]; then
  EXISTING_ID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${DEST_APP}/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "${EXISTING_ID}" && "${EXISTING_ID}" != "${BUNDLE_ID}" ]]; then
    echo "Refusing to replace ${DEST_APP}: CFBundleIdentifier='${EXISTING_ID}' != '${BUNDLE_ID}'" >&2
    exit 1
  fi
fi

UUID_HEX="$(uuidgen | tr '[:upper:]' '[:lower:]' | tr -d '-')"
BACKUP_DIR="${HOME}/Library/Application Support/CACSign/Previous/${UUID_HEX}"

python3 - "${PORTABLE_APP}" "${DEST_APP}" "${BUNDLE_ID}" "${BACKUP_DIR}" <<'PY'
import ctypes, os, pathlib, plistlib, subprocess, sys

src = pathlib.Path(sys.argv[1]).resolve()
dst = pathlib.Path(sys.argv[2])
expected = sys.argv[3]
work = pathlib.Path(sys.argv[4])
work.mkdir(parents=True, exist_ok=True)
staged = work / "swap.app"

def bundle_id(p):
    return plistlib.loads((p / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]

def swap(a, b):
    fn = ctypes.CDLL(None, use_errno=True).renamex_np
    fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    fn.restype = ctypes.c_int
    if fn(os.fsencode(a), os.fsencode(b), 2) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

assert bundle_id(src) == expected
subprocess.check_call(["/usr/bin/ditto", str(src), str(staged)])
subprocess.check_call(["/bin/chmod", "755", str(staged)])
subprocess.check_call(["/bin/chmod", "-R", "a+rX", str(staged)])
subprocess.check_call(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(staged)])

if dst.exists():
    assert not dst.is_symlink(), "Destination is a symlink"
    assert bundle_id(dst) == expected, f"Refusing: {dst} belongs to {bundle_id(dst)}"
    subprocess.check_call(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(dst)])
    # Not ".app": Spotlight and Open With offer every bundle with our ID, and an old copy still has the
    # old rules. One was opened by mistake on 2026-12-28 and refused forms the installed app signs.
    backup = work / "CACSign.app.previous"
    assert dst.parent.stat().st_dev == staged.stat().st_dev, "Cross-volume swap"
    swap(staged, dst)
    try:
        assert bundle_id(dst) == expected
        subprocess.check_call(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(dst)])
        staged.rename(backup)
    except BaseException:
        if backup.exists() and not staged.exists():
            backup.rename(staged)
        swap(dst, staged)
        raise
    print(f"[install-cacsign] Backed up prior CACSign.app -> {backup}")
    print("[install-cacsign] To go back: quit CACSign, move the new app aside, and copy that folder to "
          f"{dst}")
else:
    staged.rename(dst)
    subprocess.check_call(["/usr/bin/codesign", "--verify", "--strict", "--deep", str(dst)])
PY

# Cleanly archive legacy Automator Quick Actions owned by cac-sign so NSServices don't duplicate them.
is_our_workflow() {
  grep -aqs -e 'cac_sign_finder\.py' -e 'cac_sign_editor\.py' "$1/Contents/document.wflow"
}
for wf_name in "CAC Sign.workflow" "CAC Sign….workflow"; do
  wf_path="${SERVICES_DIR}/${wf_name}"
  if [[ -d "${wf_path}" ]] && is_our_workflow "${wf_path}"; then
    mkdir -p "${BACKUP_DIR}/services"
    mv "${wf_path}" "${BACKUP_DIR}/services/${wf_name}"
    echo "[install-cacsign] Archived legacy Automator workflow ${wf_name} -> ${BACKUP_DIR}/services/"
  fi
done

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "${LSREGISTER}" ]]; then
  "${LSREGISTER}" -f "${DEST_APP}" || true
fi
if [[ -x /System/Library/CoreServices/pbs ]]; then
  /System/Library/CoreServices/pbs -update >/dev/null 2>&1 || true
fi

if [[ "${REGISTER_DOCK}" -eq 1 && "${DEST_APP}" == "/Applications/CACSign.app" ]]; then
  while ! mkdir /tmp/cacsign-dock-register.lock 2>/dev/null; do sleep 0.2; done
  trap 'rmdir /tmp/cacsign-dock-register.lock 2>/dev/null || true' EXIT
  if ! defaults read com.apple.dock persistent-apps 2>/dev/null | grep -Fq "/Applications/CACSign.app"; then
    defaults write com.apple.dock persistent-apps -array-add '<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>file:///Applications/CACSign.app/</string><key>_CFURLStringType</key><integer>15</integer></dict></dict></dict>'
    killall Dock || true
  fi
fi

echo "[install-cacsign] Installed and verified ${DEST_APP} (${BUNDLE_ID})"
if pgrep -f "^${DEST_APP}/Contents/MacOS/CACSign" >/dev/null 2>&1; then
  echo "[install-cacsign] CACSign is open and is still the old version. Quit it and open it again."
fi
