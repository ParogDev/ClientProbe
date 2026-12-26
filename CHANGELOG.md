# Changelog

## 0.4.0

Allowlist: unchanged. Action menu: unchanged. New: the party-signals watch. This version adds a file, so restart the game client after updating; a `/reload` does not load it.

- A queue can ask for the party-signals watch with `watch = { spells = { ... } }` (at most 40 spell ids). The panel lists the request with the probes, and it needs the same Run click as they do.
- The watch is addon code with a fixed output. Until the next reload it counts whether party members' buffs, cast bars and cast events can be read or arrive secret, in and out of combat and by place, and whether whispers and party chat arrive with secret text and sender.
- It stores counts and spell ids in the run, under `watch`. It never stores a name, a GUID or chat text, and it sends nothing.
- An approved queue runs again at every load. Its newest run takes over the watch's counts from the run before, so a reload between the fight and the read loses nothing.
- A queue that holds only a watch request still waits for the click.
- `cprobe.py lint` checks the `watch` field. `/cprobe status` adds a line with the watch's samples by place.

## 0.3.0

Allowlist: unchanged. Action menu: new. `reload`, `secret-test`, `screenshot` and `open-panel` are the only actions, each one click on the panel.

- The panel always has three buttons: "Reload the UI" ("Save results (reloads the UI)" after a run), secret test mode on or off, and "Take a screenshot". Reload is disabled in combat.
- A queue's action requests become buttons once you click Run. The addon writes each label; the queue adds only its reason as quoted text. An unknown action or a wrong argument shows a red line on that row and runs nothing.
- `open-panel` opens one panel from a fixed list (Character, bags, World Map, Friends, Quest Log, Professions, Guild, Achievements), out of combat only.
- Secret test mode writes `addonChatRestrictionsForced` and nothing else. If the client refuses the write, the panel shows the `/console` line to type instead.
- Fix: "Copy diagnostics" no longer calls `CopyToClipboard`. Forever forbids it for addons, which left a BugGrabber error and a taint log entry. The text is selected in the box for Ctrl+C.
- Checked in the client with `taintLog 1`: every action and every panel in the list leaves no taint log entry, in and out of combat.

## 0.2.0

Allowlist: unchanged. Action menu: none yet; action requests are listed on the panel but never run.

- The panel. `/cprobe` opens it, and it opens by itself at login when new probes wait (a setting turns that off). It shows the version, queue id and fingerprint, the last run's counts and slowest probe, one row per probe, a status line and red problem lines.
- Review mode lists every waiting probe with its full code. "Run these N probes" runs them and "Discard" runs nothing. A changed queue still never runs without that click.
- Click a result row to see its values, error and printed lines. Probes over 50 ms are marked slow.
- Problem lines name the broken link: BugGrabber not installed, Queue.lua did not load or was refused, an item or spell not cached, secret values, the 256 KiB cap, and the addon's own internal errors.
- Settings on the panel: redaction, always ask, open at login. "Clear results" and "Copy diagnostics" (redacted; no probe code, no values).
- `/cprobe` alone now toggles the panel. `/cprobe status` prints the status in chat.
- `cprobe.py` ships in the addon folder. `cprobe.py lint` fails when `Queue.lua` holds anything but `local _, ns = ...` and one `ns.queue = { ... }` table literal, and checks the queue's limits. `cprobe.py read` prints the results file as JSON by queue id. Neither runs Lua. `LLM.md` tells assistants to use both.
- CI checks the allowlist against the client's current API lists on every pull request and weekly.

## 0.1.1

Allowlist: 4151 down to 3130 names. Functions the client's API docs don't describe are dropped unless they are on a short reviewed list. That closes an escape through `GetGlobalEnvironment`, which returned the real global table. The denylist now also covers frame lookups and frame metatables, `C_AddOns.GetAddOnLocalTable`, `GetCurrentEnvironment`, functions that return other people's names or private text, and `C_Commentator.GetOrCreateSeries`.

- The addon no longer has a `ClientProbe` global.
- A secret that `__tostring` returns from an error object or a table key is stored as a marker, never as text.
- Labels, reasons and notes refuse control characters. Code refuses every control character except tab and newline.
- The list of ignored fields is capped at 50 names, and action arguments count toward the 128 KiB queue size.
- Compile errors are cut at 2 KiB, like runtime errors.

## 0.1.0

Allowlist: first version, 4151 names generated from the Forever API dump (see `tools/gen_allow.py`). Action menu: none yet; action requests in a queue are shown but never run.

- Queue file format 1, with refusal of unknown formats and of queues that break a rule.
- Read-only sandbox with a generated allowlist and a denylist.
- Results in `ClientProbeDB.runs` with caps, `ack`, secret-value markers and name redaction.
- Approval by `/cprobe run`; an unchanged approved queue runs without asking.
- `LLM.md` for assistants.
