# Changelog

## Unreleased

Allowlist: unchanged. Action menu: unchanged.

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
