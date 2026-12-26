# ClientProbe

Client inspector for developers and curious players, built for LLM assistants. World of Warcraft: Forever only.

An assistant such as Claude Code or Cursor writes Lua questions into `Queue.lua`. You reload, read the questions and approve them. ClientProbe runs them read-only and saves the answers in its SavedVariables file, where the assistant reads them after your next reload.

The protocol for assistants is in [LLM.md](LLM.md). Point your assistant at it.

## Using it

1. Ask your assistant something about the game client. It writes `Queue.lua`.
2. `/reload`. The ClientProbe panel opens and lists each new probe with its label and its full code. Labels can lie, so read the code.
3. Click "Run these N probes" to run them, one per frame. "Discard" runs nothing.
4. When the panel says the results are in memory, `/reload` once more. That writes the results to disk.

A queue you approved before runs again at each reload without asking, as long as its probes are unchanged. "Always ask before running" on the panel makes it ask every time.

The panel shows the last run's counts, one row per probe (click a row to see its result, error and printed lines), and red lines for each problem it found: BugGrabber missing, a queue it refused, an item that was not cached, secret values, the size cap. "Copy diagnostics" gives you a block of text for a bug report, with no probe code or result values in it.

| Command | What it does |
|---|---|
| `/cprobe` | Opens or closes the panel |
| `/cprobe status` | Where things stand and the last run's counts, in chat |
| `/cprobe show` | The waiting probes with their code |
| `/cprobe run` | Approve and run the waiting probes |
| `/cprobe discard` | Drop the waiting probes |
| `/cprobe stop` | Stop a run; the rest is marked skipped |
| `/cprobe clear` | Delete saved results |
| `/cprobe redact on\|off` | Hide your names in results (on by default) |
| `/cprobe ask on\|off` | Ask before every run, even of an approved queue |
| `/cprobe login on\|off` | Say at login that probes are waiting |

`/clientprobe` works too. The commands do the same as the panel's buttons.

## What it never does

- It never sends keyboard or mouse input and never presses a button for you.
- It never casts, moves, targets, buys, sells, mails, trades or sends chat.
- It never reads the game's memory or files. It uses the addon API every addon uses.
- It never talks to the network. No telemetry, no update check, no usage counts.
- It never runs a queue you have not seen, unless it is the same queue you approved before.
- It never does more than one action per click.

## How the sandbox works

Each probe is compiled with `loadstring` and runs with its own environment (`setfenv`). It cannot see `_G`, this addon or its saved data. Client functions come from `Data/Allow.lua`: functions whose names start with a read verb (`Get`, `Is`, `Has`, `Can`, `Unit` and a few more), minus a denylist (`Data/Deny.lua`) of chat, mail, trade, auction, macro, CVar writes, timers, frames and the like. `tools/gen_allow.py` builds the list from the client's API dump. A name that exists but is not allowed fails with `blocked: <name> is not on the read allowlist`.

Limits you should know about:

- A probe with an endless loop freezes the client. Lua in the client has no way to interrupt it. You would have to close the game, and the queue then asks for approval again. If an approved queue freezes, empty `Queue.lua` or disable the addon at character select.
- `Queue.lua` is an addon file. Anything written outside its one table runs with the addon's rights before you see it. `cprobe.py lint`, which ships in the addon folder, fails on anything but that one table, and `LLM.md` tells the assistant to run it before every reload. The approval step protects you from a tricked assistant. Neither protects you from a program that writes arbitrary files into your AddOns folder.
- Redaction hides names it can find when the run starts: yours, your realm and guild, your target, focus, mouseover, party and raid. A name a probe reads from somewhere else, such as an item's crafter, is not hidden.
- Redaction catches accidents, not a hostile probe. Code that returns `name:upper()` or the name's bytes gets past it. That is one more reason to read the code before you approve it.
- Functions that return other people's names or private text (guild roster, mail, macros, tickets, Discord identity) are blocked outright, because redaction alone would not hold.

## Results

Results live in `WTF\Account\<ACCOUNT>\SavedVariables\ClientProbe.lua`. `python cprobe.py read` prints them as JSON by queue id without running the file. The file keeps at most 5 runs and drops the oldest. Secret values (Forever hides many values in instances and combat) are stored as markers, never as the value. Test that path in town with `/console addonChatRestrictionsForced 1`, and `0` to turn it off.

## The party-signals watch

Forever hides most of what an addon can read about other players while you fight. Which reads stay open is not written down anywhere, so it has to be measured. A queue can ask for the watch with `watch = { spells = { ... } }`. The panel shows the request beside the probes, and it starts with the same Run click.

The watch is part of the addon, not code from the queue. Until the next reload it counts, for `party1` to `party4`, whether their buffs, cast bars and cast events can be read or arrive secret, in and out of combat and by place (world, dungeon, raid). For the spell ids the queue names it also records the client's own verdict (`C_Secrets`). It looks at whispers and party chat only to count whether the text and the sender arrived secret.

It stores counts, true or false, and spell ids. It never stores a name, a GUID or a word of chat, and it sends nothing. The counts are in the run, under `watch`.

## Development

`busted` tests cover the sandbox (one test per denylist row), the serialiser's caps and cycles, redaction, queue checks and the fingerprint. Python `unittest` tests in `tools/tests` cover `cprobe.py` (the Queue.lua shape, including code before or after the table, a second assignment and calls inside the literal) and `gen_allow.py --check`. CI runs luacheck, busted, stylua and those tests on every push. On every pull request and every Monday, the `allowlist` workflow fetches the client's current API lists and runs `gen_allow.py --check`: it fails when a name the allowlist, the addon's code or the `LLM.md` example uses is gone, and lists new read functions in the job summary for a person to review. Regenerate the allowlist with:

```
python tools/gen_allow.py --global-api <BlizzardInterfaceResources>/Resources/GlobalAPI.lua --docs <wow-ui-source>/Interface/AddOns/Blizzard_APIDocumentationGenerated
```

Review the diff of `Data/Allow.lua` before you commit it. A read verb is a hint, not proof.

## Licence

MIT. See [LICENSE](LICENSE).
