# crash_watch

**v2.0.0** — client-side crash trace addon for [Windower 4](https://www.windower.net/) (Final Fantasy XI).

Records a flush-on-write activity log while you play. If the game hard-crashes, the most recent events are usually still on disk — useful for reproducing crashes, correlating with Windows event logs, or sharing traces with addon authors.

## Requirements

- Windower 4 with the **Config** plugin (bundled with Windower; loads automatically)
- Standard Windower libraries: `chat`, `files`, `config`, `packets`, `resources`

## Install

1. Copy the `crash_watch` folder into your Windower addons directory:

   ```
   Windower/addons/crash_watch/
     crash_watch.lua
     data/settings.xml
   ```

2. Load the addon in-game:

   ```
   //lua load crash_watch
   ```

   To autoload on startup, add `lua load crash_watch` to `Windower/scripts/init.txt`, or add `<addon>crash_watch</addon>` under autoload in `Windower/settings.xml`.

3. Confirm it is running:

   ```
   //cw status
   ```

## Log files

Logs are written under `Windower/logs/`:

| File | Purpose |
|------|---------|
| `crash_watch_latest.log` | Rolling “current session” log (rotates at 5 MB by default) |
| `crash_watch_session_<timestamp>.log` | One file per Windower load |
| `crash_watch_latest.old.log` | Previous latest log after rotation |

Each line is timestamped and flushed immediately so data survives abrupt client exits.

## Commands

Alias: `//crashwatch` or `//cw`

| Command | Description |
|---------|-------------|
| `//cw status` | Show version, verbosity level, and session id |
| `//cw level minimal\|normal\|debug` | Change logging verbosity |
| `//cw snapshot` | Write environment + entity scan + ring buffer dump |
| `//cw scan` | Scan for suspicious entity slots (phantoms, far targets) |
| `//cw dump` | Dump the in-memory ring buffer to the log |
| `//cw flush` | Write a manual flush marker |

## Verbosity

| Level | What gets logged |
|-------|------------------|
| **minimal** | Boot snapshot, login/logout/zone, heartbeats, warnings and alerts |
| **normal** | Above + combat actions, engage/disengage, casts, entity scans on zone change, chat keyword hits |
| **debug** | Above + packet chunk tracing, HP/TP changes, detailed entity updates |

Default is **normal**. Use `debug` only while actively diagnosing a crash — it generates much larger logs.

## Settings

Edit `data/settings.xml` or change values in-game with `//cw level`. Defaults:

- `Level` — `normal`
- `HeartbeatSeconds` — 15
- `EntityScanSeconds` — 30
- `MaxLatestLogBytes` — 5242880 (5 MB)
- `MaxSessionFiles` — 20 (oldest session logs pruned on boot)
- `HeartbeatEntityScan` — `false` (set `true` for periodic phantom scans)
- `ChatKeywords` — defined in `crash_watch.lua`; lines containing these substrings are logged

## What it tracks

- Player state snapshots (zone, job, TP, status)
- Zone changes, target changes, login/logout
- Combat actions, aggro, engage/disengage, spell casts
- Suspicious entity slots (high index, phantom treasure chests, far invalid targets)
- `CHARREQ2` NPC interaction repeats (common crash correlate)
- Chat lines matching configurable keywords
- Ring buffer of the last ~80 notable events (dumped on alerts and unload)

## Tips

- After a crash, grab `crash_watch_latest.log` and the newest `crash_watch_session_*.log`.
- Run `//cw snapshot` before reproducing if you want a clean baseline in the log.
- Pair with Windows **Event Viewer → Windows Logs → Application** (`Application Error` / `Windows Error Reporting`) for the faulting module and exception code.

## License

MIT — see [LICENSE](LICENSE).

FINAL FANTASY XI is a registered trademark of Square Enix Co., Ltd. This is an unofficial fan-made tool and is not affiliated with or endorsed by Square Enix.
