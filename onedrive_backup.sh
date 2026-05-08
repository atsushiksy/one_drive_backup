#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
CONFIG="$SCRIPT_DIR/backup.yaml"
LOGDIR="$HOME/Library/Logs/onedrive-backup"
LOCKDIR="$TMPDIR/onedrive-backup.lock"
mkdir -p "$LOGDIR"

if [[ ! -f "$CONFIG" ]]; then
  echo "$(date '+%F %T') ERROR: config not found: $CONFIG" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# YAML parsers (python3, no third-party deps)
# ---------------------------------------------------------------------------

# Parse pairs: section -> outputs "SRC|DST|excl1:excl2:..."
_parse_pairs() {
  python3 - "$CONFIG" "$HOME" <<'EOF'
import sys, re

config_path, home = sys.argv[1], sys.argv[2]
with open(config_path) as f:
    content = f.read()

pairs = []
src = dst = None
excludes = []
in_exclude = in_pairs = False

for line in content.splitlines():
    line = re.sub(r'\s*#.*$', '', line).rstrip()
    if re.match(r'^pairs:\s*$', line):
        in_pairs = True
        continue
    if re.match(r'^\S', line) and not re.match(r'^pairs:', line):
        in_pairs = False  # top-level key other than pairs

    if not in_pairs:
        continue

    m_src      = re.match(r'^\s+-\s+src:\s+"?([^"]+)"?\s*$', line)
    m_dst      = re.match(r'^\s+dst:\s+"?([^"]+)"?\s*$', line)
    m_excl_key = re.match(r'^\s+exclude:\s*$', line)
    m_excl_item= re.match(r'^\s+-\s+"?([^"]+)"?\s*$', line)

    if m_src:
        if src and dst:
            pairs.append((src, dst, excludes))
        src = m_src.group(1).replace('$HOME', home).rstrip()
        dst = None; excludes = []; in_exclude = False
    elif m_dst and src is not None:
        dst = m_dst.group(1).replace('$HOME', home).rstrip()
        in_exclude = False
    elif m_excl_key and src is not None:
        in_exclude = True
    elif m_excl_item and in_exclude:
        excludes.append(m_excl_item.group(1).rstrip())
    elif re.match(r'^\s+\w', line) and in_exclude:
        in_exclude = False

if src and dst:
    pairs.append((src, dst, excludes))

for src, dst, excludes in pairs:
    print(f"{src}|{dst}|{':'.join(excludes)}")
EOF
}

# Parse env_exports: section -> outputs key=value lines
_parse_env_exports() {
  python3 - "$CONFIG" "$HOME" <<'EOF'
import sys, re

config_path, home = sys.argv[1], sys.argv[2]
with open(config_path) as f:
    content = f.read()

in_section = False
for line in content.splitlines():
    line = re.sub(r'\s*#.*$', '', line).rstrip()
    if re.match(r'^env_exports:\s*$', line):
        in_section = True; continue
    if re.match(r'^\S', line):
        in_section = False
    if not in_section:
        continue
    m = re.match(r'^\s+(\w+):\s+"?([^"]+)"?\s*$', line)
    if m:
        val = m.group(2).replace('$HOME', home).rstrip()
        print(f"{m.group(1)}={val}")
EOF
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Build a temp exclude file listing all nested git repos under SRC.
_build_git_excludes() {
  local src="$1"
  local tmpfile
  tmpfile="$(mktemp /tmp/rsync-excludes.XXXXXX)"
  find "$src" -mindepth 2 -maxdepth 3 -name '.git' -type d 2>/dev/null | while read -r gitdir; do
    repo="${gitdir%/.git}"
    rel="${repo#$src/}"
    echo "/${rel}/"
  done >> "$tmpfile"
  echo "$tmpfile"
}

# Resolve symlinks so we bypass the OneDrive FileProvider virtual mount.
_realpath() {
  python3 -c "import os,sys; print(os.path.realpath(sys.argv[1]))" "$1"
}

# ---------------------------------------------------------------------------
# Lock
# ---------------------------------------------------------------------------

if ! mkdir "$LOCKDIR" 2>/dev/null; then
  LOCK_PID="$(cat "$LOCKDIR/pid" 2>/dev/null)"
  if [[ -n "$LOCK_PID" ]] && kill -0 "$LOCK_PID" 2>/dev/null; then
    echo "$(date '+%F %T') INFO: previous sync still running (pid $LOCK_PID); skipping" >> "$LOGDIR/run.log"
    exit 0
  else
    echo "$(date '+%F %T') WARN: stale lock found (pid ${LOCK_PID:-unknown} is gone); removing and continuing" >> "$LOGDIR/run.log"
    rm -rf "$LOCKDIR"
    mkdir "$LOCKDIR"
  fi
fi
echo $$ > "$LOCKDIR/pid"
trap 'rm -rf "$LOCKDIR"' EXIT

# ---------------------------------------------------------------------------
# rsync (must be GNU rsync, not macOS openrsync)
# ---------------------------------------------------------------------------

RSYNC_BIN="/opt/homebrew/bin/rsync"
if [[ ! -x "$RSYNC_BIN" ]]; then
  echo "$(date '+%F %T') ERROR: GNU rsync not found at $RSYNC_BIN. Install with: brew install rsync" >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# 1. rsync pairs
# ---------------------------------------------------------------------------

BACKUP_PAIRS=()
while IFS= read -r line; do
  BACKUP_PAIRS+=("$line")
done < <(_parse_pairs)

for pair in "${BACKUP_PAIRS[@]}"; do
  SRC="${pair%%|*}";  rest="${pair#*|}"
  DST="${rest%%|*}";  EXCL_STR="${rest#*|}"
  DST_REAL="$(_realpath "$DST")"

  echo "$(date '+%F %T') INFO: syncing $SRC -> $DST_REAL" >> "$LOGDIR/run.log"

  if [[ ! -d "$SRC" ]]; then
    echo "$(date '+%F %T') ERROR: source not found: $SRC" >> "$LOGDIR/error.log"
    continue
  fi
  mkdir -p "$DST_REAL"

  EXCL_ARGS=()
  if [[ -n "$EXCL_STR" ]]; then
    IFS=':' read -rA excl_items <<< "$EXCL_STR"
    for item in "${excl_items[@]}"; do
      [[ -n "$item" ]] && EXCL_ARGS+=("--exclude" "$item")
    done
  fi

  GIT_EXCL_FILE="$(_build_git_excludes "$SRC")"
  NESTED_COUNT=$(wc -l < "$GIT_EXCL_FILE" | tr -d ' ')
  echo "$(date '+%F %T') INFO: excluding $NESTED_COUNT nested git repos under $SRC" >> "$LOGDIR/run.log"

  "$RSYNC_BIN" \
    -a --whole-file --delete --ignore-errors \
    --partial-dir=.rsync-partial \
    --exclude '.DS_Store' --exclude '.git/' --exclude '.Trash/' \
    "${EXCL_ARGS[@]}" \
    --exclude-from="$GIT_EXCL_FILE" \
    "$SRC"/ "$DST_REAL"/ >> "$LOGDIR/run.log" 2>> "$LOGDIR/error.log"

  rm -f "$GIT_EXCL_FILE"
done

# ---------------------------------------------------------------------------
# 2. Environment spec exports (venvs + micromamba)
#    Exports plain-text specs instead of rsyncing binary env directories,
#    avoiding .framework bundle deadlocks entirely.
# ---------------------------------------------------------------------------

# Read env_exports config
declare -A ENV_CFG
while IFS='=' read -r key val; do
  ENV_CFG[$key]="$val"
done < <(_parse_env_exports)

# -- Python venvs: pip freeze -> requirements.txt per env --
VENVS_DIR="${ENV_CFG[venvs_dir]:-}"
VENVS_DST="${ENV_CFG[venvs_dst]:-}"
if [[ -n "$VENVS_DIR" && -d "$VENVS_DIR" && -n "$VENVS_DST" ]]; then
  VENVS_DST_REAL="$(_realpath "$VENVS_DST")"
  mkdir -p "$VENVS_DST_REAL"
  echo "$(date '+%F %T') INFO: exporting venv specs from $VENVS_DIR -> $VENVS_DST_REAL" >> "$LOGDIR/run.log"

  for venv_dir in "$VENVS_DIR"/*/; do
    venv_name="${venv_dir%/}"
    venv_name="${venv_name##*/}"
    python_bin="$venv_dir/bin/python"
    out_file="$VENVS_DST_REAL/${venv_name}.requirements.txt"

    if [[ -x "$python_bin" ]]; then
      "$python_bin" -m pip freeze --quiet > "$out_file" 2>> "$LOGDIR/run.log" \
        && echo "$(date '+%F %T') INFO: exported $venv_name -> ${venv_name}.requirements.txt" >> "$LOGDIR/run.log" \
        || echo "$(date '+%F %T') WARN: pip freeze failed for $venv_name" >> "$LOGDIR/run.log"
    else
      echo "$(date '+%F %T') WARN: no python found in $venv_name, skipping" >> "$LOGDIR/run.log"
    fi
  done
fi

# -- micromamba envs: env export -> environment.yml per env --
MAMBA_DIR="${ENV_CFG[micromamba_dir]:-}"
MAMBA_DST="${ENV_CFG[micromamba_dst]:-}"
MAMBA_BIN="$(command -v micromamba 2>/dev/null || echo '')"
if [[ -n "$MAMBA_DIR" && -d "$MAMBA_DIR" && -n "$MAMBA_DST" && -n "$MAMBA_BIN" ]]; then
  MAMBA_DST_REAL="$(_realpath "$MAMBA_DST")"
  mkdir -p "$MAMBA_DST_REAL"
  echo "$(date '+%F %T') INFO: exporting micromamba env specs from $MAMBA_DIR -> $MAMBA_DST_REAL" >> "$LOGDIR/run.log"

  for env_dir in "$MAMBA_DIR"/*/; do
    env_name="${env_dir%/}"
    env_name="${env_name##*/}"
    out_file="$MAMBA_DST_REAL/${env_name}.environment.yml"

    "$MAMBA_BIN" env export --name "$env_name" > "$out_file" 2>> "$LOGDIR/error.log" \
      && echo "$(date '+%F %T') INFO: exported $env_name -> ${env_name}.environment.yml" >> "$LOGDIR/run.log" \
      || echo "$(date '+%F %T') WARN: micromamba env export failed for $env_name" >> "$LOGDIR/run.log"
  done
fi

echo "$(date '+%F %T') INFO: all backup jobs finished" >> "$LOGDIR/run.log"
