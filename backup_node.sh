#!/usr/bin/env bash
# One-shot backup of every file docs/rebuild.md §1 calls out, pulled from
# the node over SSH into a single timestamped tarball under ./backups/.
#
# Usage:
#   ./backup_node.sh [user@host]        # default: 100.69.92.43
#
# The archive contains real credentials (bpq32.cfg passwords, bpq.env,
# VARA license) — backups/ is gitignored and the tarball is chmod 600.
# Copy the result somewhere off this machine too; a backup that lives
# next to the repo on the same disk as nothing is still one disk away
# from useless in the disaster this exists for.
#
# The netplan file is root-only on the node. The script tries
# passwordless sudo first, then falls back to prompting for the sudo
# password when run interactively; if neither works you get a warning,
# not a failure (its contents are also recorded in docs/rebuild.md §5).
#
# Mail/ and DIRMES.SYS change whenever the BBS saves a message. tar's
# "file changed as we read it" is tolerated rather than fatal, but for a
# perfectly consistent snapshot run this when the BBS is quiet.

set -Eeuo pipefail

HOST="${1:-${BPQ_BACKUP_HOST:-100.69.92.43}}"
STAMP="$(date +%Y%m%d-%H%M%S)"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_DIR="${SCRIPT_DIR}/backups"
STAGING="${BACKUP_DIR}/.staging-${STAMP}"
ARCHIVE="${BACKUP_DIR}/bpq-node-backup-${STAMP}.tar.gz"

# Home-relative paths to collect (globs expand on the node; missing
# entries are skipped with a warning at the end, not an error).
HOME_PATHS='
linbpq/bpq32.cfg
linbpq/bpq32.cfg-ALL
linbpq/bpq32.cfg.ICOM
linbpq/bpq32.cfg.ftdx10
linbpq/bpq32.cfg.tentec
linbpq/linmail.cfg
linbpq/WP.cfg
linbpq/DIRMES.SYS
linbpq/WFBID.SYS
linbpq/BPQNODES.dat
linbpq/Mail
linbpq/linbpq64
linbpq/start_bpq.sh
linbpq/direwolf-ft2980.conf
linbpq/direwolf-ft2980-start.sh
linbpq/direwolf.conf
linbpq/direwolf-bpq-start.sh
ic7100-packet-start.sh
scripts/bpq_logs.sh
bpq-tasks/bpq.env
.ssh/authorized_keys
.wine/drive_c/VARA
.wine/drive_c/VARA FM
.wine/user.reg
.wine/system.reg
vara-installers
'

# Required entries: their absence means the backup is NOT a full
# disaster-recovery set, so say so loudly.
REQUIRED='
linbpq/bpq32.cfg
linbpq/linmail.cfg
linbpq/DIRMES.SYS
linbpq/WFBID.SYS
linbpq/Mail
linbpq/linbpq64
linbpq/direwolf-ft2980.conf
linbpq/direwolf-ft2980-start.sh
bpq-tasks/bpq.env
.wine/drive_c/VARA
.wine/drive_c/VARA/VARA.ini
'

# /etc files readable without root. All three are required.
ETC_PATHS='
etc/udev/rules.d/99-usb-serial.rules
etc/udev/rules.d/99-direwolf-cmedia.rules
etc/ax25/axports
'

warn() { printf 'WARNING: %s\n' "$*" >&2; }
info() { printf '%s\n' "$*"; }

cleanup() { rm -rf "${STAGING}"; }
trap cleanup EXIT

info "Backing up BPQ node ${HOST} -> ${ARCHIVE}"

if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "${HOST}" true 2>/dev/null; then
    echo "ERROR: cannot reach ${HOST} over SSH (key auth)" >&2
    exit 1
fi

mkdir -p "${BACKUP_DIR}"
mkdir -p "${STAGING}/home" "${STAGING}/etc" "${STAGING}/meta"

# --- home files: existence-filter on the node, stream one tar back ----
info "[1/4] Home-directory files (configs, Mail/, VARA, installers)..."
# GNU tar exits 1 when a file changed while it was being read (the live
# BBS writing Mail/ or DIRMES.SYS); that still yields a usable archive,
# so only exit codes above 1 count as failure.
ssh "${HOST}" '
    cd "$HOME"
    while IFS= read -r p; do
        [ -n "$p" ] && [ -e "$p" ] && printf "%s\n" "$p"
    done | tar czf - --ignore-failed-read --warning=no-file-changed -T -
    rc=$?; [ "$rc" -le 1 ] || exit "$rc"
' <<<"${HOME_PATHS}" | tar xzf - -C "${STAGING}/home"

# --- /etc files readable without root ---------------------------------
info "[2/4] /etc files (udev rules, axports)..."
ssh "${HOST}" '
    cd /
    while IFS= read -r p; do
        [ -n "$p" ] && [ -e "$p" ] && printf "%s\n" "$p"
    done | tar czf - --ignore-failed-read -T -
' <<<"${ETC_PATHS}" | tar xzf - -C "${STAGING}"

# --- netplan (root-only) ----------------------------------------------
info "[3/4] Netplan (needs sudo on the node)..."
mkdir -p "${STAGING}/etc/netplan"
NETPLAN_OUT="${STAGING}/etc/netplan/01-ax25.yaml"
# Interactive fallback: sudo needs a tty for its password prompt, but
# under ssh -t the prompt and the file would share one stream. So the
# tty session only copies the file to a user-readable temp file (the
# prompt shows on screen), and a plain session reads it back.
NETPLAN_TMP=".netplan-backup-${STAMP}.yaml"
if ssh "${HOST}" 'sudo -n cat /etc/netplan/01-ax25.yaml' \
        >"${NETPLAN_OUT}" 2>/dev/null && [ -s "${NETPLAN_OUT}" ]; then
    :
elif [ -t 0 ] && \
        ssh -t "${HOST}" "sudo install -m 600 -o \"\$(id -un)\" /etc/netplan/01-ax25.yaml ~/${NETPLAN_TMP}" && \
        ssh "${HOST}" "cat ~/${NETPLAN_TMP}; rm -f ~/${NETPLAN_TMP}" >"${NETPLAN_OUT}" && \
        [ -s "${NETPLAN_OUT}" ]; then
    :
else
    ssh "${HOST}" "rm -f ~/${NETPLAN_TMP}" 2>/dev/null || true
    rm -f "${NETPLAN_OUT}"
    warn "could not read /etc/netplan/01-ax25.yaml (no sudo); its contents are in docs/rebuild.md §5"
fi

# --- command-output snapshots -----------------------------------------
info "[4/4] Crontab and package list..."
ssh "${HOST}" 'crontab -l' >"${STAGING}/meta/crontab.txt" 2>/dev/null \
    || warn "could not read crontab"
ssh "${HOST}" 'apt-mark showmanual' >"${STAGING}/meta/manual-packages.txt" 2>/dev/null \
    || warn "could not list manually installed packages"
{
    echo "host: ${HOST}"
    echo "taken: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "by: $(whoami)@$(hostname)"
    echo "restore guide: docs/rebuild.md in the bpq-tasks repo"
} >"${STAGING}/meta/backup-info.txt"

# --- verify the must-have files made it in ----------------------------
missing=0
while IFS= read -r p; do
    [ -z "$p" ] && continue
    if [ ! -e "${STAGING}/home/${p}" ]; then
        warn "REQUIRED file missing from backup: ~/${p}"
        missing=1
    fi
done <<<"${REQUIRED}"
while IFS= read -r p; do
    [ -z "$p" ] && continue
    if [ ! -e "${STAGING}/${p}" ]; then
        warn "REQUIRED file missing from backup: /${p}"
        missing=1
    fi
done <<<"${ETC_PATHS}"

# --- bundle ------------------------------------------------------------
tar czf "${ARCHIVE}" -C "${STAGING}" .
chmod 600 "${ARCHIVE}"

info ""
info "Done: ${ARCHIVE} ($(du -h "${ARCHIVE}" | cut -f1))"
info "Contains secrets — keep it chmod 600 and NEVER commit it."
info "Now copy it off this machine (cloud drive, another host, USB)."
if [ "${missing}" -ne 0 ]; then
    warn "backup is INCOMPLETE — see REQUIRED warnings above"
    exit 1
fi
