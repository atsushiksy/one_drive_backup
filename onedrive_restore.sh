#!/bin/zsh
# onedrive_restore.sh
# Restores backed-up directories from OneDrive back to their original locations.
# Run this manually after a data loss event.
#
# Usage:
#   ./onedrive_restore.sh            # dry-run (shows what would be restored)
#   ./onedrive_restore.sh --execute  # actually perform the restore

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
CONFIG="$SCRIPT_DIR/backup.yaml"

DRY_RUN=true
if [[ "${1:-}" == "--execute" ]]; then
  DRY_RUN=false
fi

LOGDIR="$HOME/Library/Logs/onedrive-backup"
mkdir -p "$LOGDIR"
LOGFILE="$LOGDIR/restore.log"

log() {
  echo "$(date '+%F %T') $*" | tee -a "$LOGFILE"
}

if [[ ! -f "$CONFIG" ]]; then
  log "ERROR: config not found: $CONFIG"
  exit 1
fi

# Parse backup.yaml with python3 (available on macOS by default).
# Outputs lines of the form: DST|SRC (swapped — restore goes OneDrive -> local)
_parse_pairs() {
  python3 - "$CONFIG" "$HOME" <<'EOF'
import sys, re

config_path, home = sys.argv[1], sys.argv[2]

with open(config_path) as f:
    content = f.read()

pairs = []
src = dst = None
in_exclude = False

for line in content.splitlines():
    line = re.sub(r'\s*#.*$', '', line).rstrip()  # strip inline comments
    m_src = re.match(r'^\s+-\s+src:\s+"?([^"]+)"?\s*$', line)
    m_dst = re.match(r'^\s+dst:\s+"?([^"]+)"?\s*$', line)
    m_excl_key = re.match(r'^\s+exclude:\s*$', line)

    if m_src:
        if src and dst:
            pairs.append((src, dst))
        src = m_src.group(1).replace('$HOME', home).rstrip()
        dst = None
        in_exclude = False
    elif m_dst and src is not None:
        dst = m_dst.group(1).replace('$HOME', home).rstrip()
        in_exclude = False
    elif m_excl_key:
        in_exclude = True
    elif re.match(r'^\s+\w', line):
        in_exclude = False

if src and dst:
    pairs.append((src, dst))

for src, dst in pairs:
    # Restore direction: OneDrive (dst) -> local (src)
    print(f"{dst}|{src}")
EOF
}

# Load pairs into array
RESTORE_PAIRS=()
while IFS= read -r line; do
  RESTORE_PAIRS+=("$line")
done < <(_parse_pairs)

if [[ ${#RESTORE_PAIRS[@]} -eq 0 ]]; then
  log "ERROR: no restore pairs loaded from $CONFIG"
  exit 1
fi

RSYNC_BIN="$(command -v rsync)"

if $DRY_RUN; then
  log "INFO: *** DRY RUN — no files will be written. Pass --execute to restore. ***"
fi

log "INFO: starting restore"

for pair in "${RESTORE_PAIRS[@]}"; do
  SRC="${pair%%|*}"
  DST="${pair#*|}"

  if [[ ! -d "$SRC" ]]; then
    log "WARN: backup source not found, skipping: $SRC"
    continue
  fi

  log "INFO: restoring $SRC -> $DST"

  if $DRY_RUN; then
    "$RSYNC_BIN" \
      -a \
      --dry-run \
      --itemize-changes \
      --exclude '.DS_Store' \
      --exclude '.rsync-partial/' \
      "$SRC"/ "$DST"/ 2>&1 | tee -a "$LOGFILE"
  else
    mkdir -p "$DST"
    "$RSYNC_BIN" \
      -a \
      --itemize-changes \
      --exclude '.DS_Store' \
      --exclude '.rsync-partial/' \
      "$SRC"/ "$DST"/ 2>&1 | tee -a "$LOGFILE"
  fi
done

log "INFO: restore finished"

if $DRY_RUN; then
  echo ""
  echo "Dry run complete. Review the output above, then run:"
  echo "  $0 --execute"
fi
