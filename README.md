# Backup to OneDrive

## backup.yaml

`backup.yaml` is the single config file shared by both `onedrive_backup.sh` and `onedrive_restore.sh`. Edit only this file to add, remove, or change backup targets.

### `pairs` section

Defines directories to rsync from your Mac into OneDrive.

```yaml
pairs:
  - src: "$HOME/projects"
    dst: "$HOME/OneDriveNissan/Backups/Projects"
    exclude:
      - "*.framework/"
      - "*/node_modules/"
```

| Field | Required | Description |
|---|---|---|
| `src` | yes | Source directory on your Mac. `$HOME` is expanded at runtime. |
| `dst` | yes | Destination inside OneDrive. `$HOME` is expanded at runtime. |
| `exclude` | no | List of rsync `--exclude` patterns for this pair (see pattern rules below). |

**Exclude pattern rules:**
- Trailing `/` matches directories only (e.g. `*.framework/`)
- Leading `/` anchors to the source root (e.g. `/one_drive_backup/` only matches at the top level)
- `*` matches within one path level; `**` matches across levels
- Patterns without a leading `/` match at any depth (e.g. `*/node_modules/` matches everywhere)

Nested git repositories (any directory containing `.git/`) are **automatically excluded** at runtime — no need to list them manually.

### `env_exports` section

Python venvs and micromamba environments are **not** rsynced directly. Their directories contain `.framework` bundles and compiled binaries that cause macOS FileProvider deadlocks when written to OneDrive. Instead, the backup script exports plain-text environment specs:

```yaml
env_exports:
  venvs_dir: "$HOME/venvs"
  venvs_dst: "$HOME/OneDriveNissan/Backups/venvs-specs"
  micromamba_dir: "$HOME/micromamba/envs"
  micromamba_dst: "$HOME/OneDriveNissan/Backups/micromamba-specs"
```

| Field | Description |
|---|---|
| `venvs_dir` | Directory containing your Python virtual environments. |
| `venvs_dst` | OneDrive destination for exported `<env>.requirements.txt` files. |
| `micromamba_dir` | Directory containing micromamba environments (typically `~/micromamba/envs`). |
| `micromamba_dst` | OneDrive destination for exported `<env>.environment.yml` files. |

Each backup run produces one spec file per environment. These are small plain-text files that sync to OneDrive instantly with no deadlocks.

---

## backup script
`onedrive_backup.sh` will backup directories specified in `backup.yaml`.

A few important details about that command:
<ol>
  <li>-a is rsync’s archive mode.</li>
  <li>--delete makes the destination mirror the source, so destination-only files can be removed.</li>
  <li>--partial-dir=.rsync-partial keeps interrupted partial transfers in a safer per-directory temp location for resume behavior.</li>
  <li>The trailing slash matters: "$SRC"/ "$DST"/ copies the contents of SRC into DST, not the parent folder itself.</li>
</ol>

If you want a safer first test, run a trial sync manually with --dry-run first, because rsync’s own docs warn that --delete can be dangerous if used incorrectly.

Example manual test:
```bash
rsync -a --delete --dry-run "$HOME/Projects"/ "$HOME/OneDrive/Backups/Projects"/
```

## Give full disk access to 'zsh' on Mac
Find full path to zsh:
```bash
which zsh
```

System Settings App to setup full disk access:
<ol>
  <li>Open System Settings > Privacy & Security > Full Disk Access.</li>
  <li>Click the + button (you may need to authenticate).</li>
  <li>Press Cmd+Shift+G to open the "Go to the folder" prompt and type the directory where zsh is stored (e.g /bin).</li>
  <li>Select 'zsh' and click Open.</li>
  <li>Toggle the switch to the ON (blue) position for 'zsh' in the Full Disk Access list.</li>
</ol>


## Create the LaunchAgent plist
(rename 'kasuya' part to whatever you want to use)
```bash
mkdir -p "$HOME/Library/LaunchAgents"
nano "$HOME/Library/LaunchAgents/com.kasuya.onedrive-backup.plist"
```

Paste com.kasuya.onedrive-backup.plist there.
(replace 'akasuya' to your actual macOS short username)

These plist keys are standard launchd keys: ProgramArguments defines the command, RunAtLoad runs it once when loaded, StartInterval runs it every N seconds, and StandardOutPath / StandardErrorPath capture logs. Apple’s launchd.plist documentation also notes that StartInterval jobs skipped during sleep are coalesced and run when the Mac wakes.

## Load it

```bash
launchctl load ~/Library/LaunchAgents/com.kasuya.onedrive-backup.plist
```

To unload it:
```bash
launchctl unload ~/Library/LaunchAgents/com.kasuya.onedrive-backup.plist
```

To Kill the running rsync:
```bash
pkill -x rsync 2>/dev/null && echo "killed rsync" || echo "no rsync running"
rm -rf "$TMPDIR/onedrive-backup.lock" && echo "lock removed"
```

## Check logs
```bash
tail -f "$HOME/Library/Logs/onedrive-backup/run.log"
tail -f "$HOME/Library/Logs/onedrive-backup/error.log"
tail -f "$HOME/Library/Logs/onedrive-backup.launchd.err.log"
```
## Restore
`onedrive_restore.sh` will restore from OneDrive data.

```bash
./onedrive_restore.sh            # safe preview
./onedrive_restore.sh --execute  # real restore
```

## Python venv and micromanba restore

```bash
# Python venv
python -m venv ~/venvs/my_env
~/venvs/my_env/bin/pip install -r my_env.requirements.txt

# micromamba
micromamba create --name my_env --file my_env.environment.yml
```

## A couple of useful tweaks
If you want a one-way backup copy instead of a strict mirror, remove --delete. With --delete, rsync removes files from the destination that no longer exist in the source.
If you want it to react to changes sooner than every 10 minutes, launchd also supports WatchPaths, which starts the job when listed paths are modified.

That would look like this inside the plist:
```xml
<key>WatchPaths</key>
<array>
    <string>/Users/YOUR_USERNAME/Projects</string>
</array>
```
