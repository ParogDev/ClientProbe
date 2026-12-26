# ClientProbe for assistants

You are an assistant that can read and write files. ClientProbe lets you ask the player's running World of Warcraft: Forever client questions in Lua. You write probes into `Queue.lua`. The player reloads and approves them. The addon runs them read-only and stores the results in its SavedVariables file, which you read.

Read this file whole before you write a queue.

## The loop

The client writes SavedVariables only on reload, logout or exit. A reload first saves the session that ends, then loads the new one. So the results of a queue reach disk one reload after the queue ran.

1. Write `Queue.lua` with a new `id`, then run `python cprobe.py lint` in the addon folder. Fix every error before you go on. Warnings (a call the sandbox will block, a loop that may not end) are worth a second look.
2. Tell the player, in these words: "Please /reload. If the ClientProbe panel shows new probes, read their code and click Run. When it says the results are in memory, /reload once more to save them."
3. Read the results file: `python cprobe.py read --queue <your id>` prints your run as JSON (add `--wow <folder>` when the game is not in the default folder, or give the file's path). It parses the file as text and never runs it. Without `--queue` it prints every run by `queueId`, plus `refused`.
4. In your next queue, list the ids of the runs you have read in `ack`. The addon deletes them.

How to read the results file:

| On disk | Meaning | Tell the player |
|---|---|---|
| File older than your queue | No reload yet | "Please /reload." |
| File newer, your `queueId` absent from `runs`, `selftest.queue.id` is not yours | The queue loaded after this write and may be waiting, running or done | "Click Run on the ClientProbe panel if it asks, then /reload once more." |
| `refused.queueId` is your id | The addon refused the queue | Fix the cause in `refused.reason` |
| A run with your `queueId` | Done | Nothing. Read it. |

The file's modification time alone proves nothing. Look for your `queueId`.

## Paths

| | Windows | macOS |
|---|---|---|
| Queue | `<WoW>\_forever_\Interface\AddOns\ClientProbe\Queue.lua` | `<WoW>/_forever_/Interface/AddOns/ClientProbe/Queue.lua` |
| Results | `<WoW>\_forever_\WTF\Account\<ACCOUNT>\SavedVariables\ClientProbe.lua` | `<WoW>/_forever_/WTF/Account/<ACCOUNT>/SavedVariables/ClientProbe.lua` |
| Default `<WoW>` | `C:\Program Files (x86)\World of Warcraft` | `/Applications/World of Warcraft` |

With several `<ACCOUNT>` folders, use the one whose `ClientProbe.lua` changed last. If two changed within the same minute, ask the player. `<ACCOUNT>` is the player's account name: never copy that path into anything public.

## Queue format

`Queue.lua` holds the line `local _, ns = ...` and one assignment of a table literal to `ns.queue`. Nothing else. Lua outside the table runs with the addon's rights before the player sees anything, so never write any.

```lua
local _, ns = ...
ns.queue = {
	format = 1,
	id = "q-2026-12-07-01",
	note = "Checking what the client knows about Linen Cloth and your bags.",
	ack = { "q-2026-12-06-04" },
	preload = { items = { 2589 } },
	probes = {
		{ id = "build", label = "Client build and interface number", code = [[return GetBuildInfo()]] },
		{ id = "linen", label = "Item info for Linen Cloth", code = [[return C_Item.GetItemInfo(2589)]] },
		{
			id = "free-slots",
			label = "Free bag slots per bag",
			code = [[
				local out = {}
				for bag = 0, 4 do
					out[bag] = C_Container.GetContainerNumFreeSlots(bag)
				end
				return out
			]],
		},
		{ id = "hp", label = "Player health", code = [[return UnitHealth("player"), UnitHealthMax("player")]] },
	},
}
```

| Field | Rule |
|---|---|
| `format` | `1`. Required. |
| `id` | Required. 1 to 64 characters from `A-Z a-z 0-9 _ -`. New for every queue. |
| `note` | One line for the player, at most 200 characters. |
| `ack` | Queue ids whose runs you have read. |
| `delay` | Extra seconds before the first probe, 0 to 30. |
| `preload` | `items` and `spells`, lists of ids. The addon asks the client for their data and waits up to 5 s. |
| `probes` | Required, at most 50. Each has `id` (unique), `label` (at most 80 characters, plain words) and `code` (at most 8 KiB). The chunk's `return` values are the result. |
| `actions` | At most 5 requests for buttons from the action menu below. Each is `{ action = "<name>", args = { ... }, reason = "<one line, at most 120 characters>" }`. |
| `watch` | `{ spells = { <spell ids> } }`, at most 40 ids. Starts the party-signals watch below. |

The player approves the canonical text of a queue: probe ids, labels and code, plus action requests and the watch request. If you send the same probes again with a new `id`, they run without a new approval.

## The action menu

An action request puts a button on the panel. It never runs by itself: the player clicks it, and one click does one thing. The addon writes the button's label. Your `reason` is shown beside it as quoted text. Buttons unlock once the player has clicked Run on the queue.

| `action` | `args` | The button |
|---|---|---|
| `reload` | none | "Reload the UI", or "Save results (reloads the UI)" after a run. Disabled in combat. |
| `secret-test` | `on = true` or `on = false` | Turns secret test mode (`addonChatRestrictionsForced`) on or off, so probes see what they would in an instance. |
| `screenshot` | none | Takes one screenshot into `<WoW>\_forever_\Screenshots\`. |
| `open-panel` | `panel = "character"`, `"bags"`, `"map"`, `"friends"`, `"quests"`, `"professions"`, `"guild"` or `"achievements"` | Opens that Blizzard panel. Disabled in combat. |

The panel always shows Reload, secret test mode and Screenshot, so ask for those only when you want to say why. An unknown action or a wrong argument does not refuse the queue: that request's row says what is wrong, and nothing else changes.

## The party-signals watch

A probe runs once, at load, and cannot register an event. For the question "what can an addon read about party members in a fight", ask for the watch: `watch = { spells = { 12042, 10060 } }`. It is addon code with a fixed output, so nothing you write runs in combat. It starts when the run starts and counts until the next reload, which is also what saves it. Tell the player to play the fight you care about, then /reload.

The run holds it under `watch`:

| Field | Meaning |
|---|---|
| `spells` | The ids you asked about. |
| `secrecy[id]` | `aura`, `cast`, `cooldown`: the client's level for that spell as text, `"0"` never secret, `"1"` always, `"2"` in some contexts. |
| `contexts[place]` | One table per place: `world`, `party` (a dungeon), `raid`, `pvp`, `arena`, `scenario`, each also with `+combat`. |
| `contexts[place].n` | Tallies. The key says what was read and how it arrived, for example `auraData.spellId.secret = 14` or `ev.SUCCEEDED.spellID.number = 3`. `samples` is how many passes were taken there. |
| `contexts[place].cast`, `.auraData`, `.auraEvent` | Spell ids that arrived readable there, with counts: from cast events and cast bars, from a unit's buff list, and from `UNIT_AURA`. At most 60 ids each. |
| `errors[function]` | The first error a client function raised, by function name. |
| `error` | Set when the watch stopped itself on an error in its own code. `priorError` is the same from an earlier load. |
| `samples`, `sessions`, `startedAt`, `lastSampleAt` | How much it saw. An approved queue runs again at every load, and the newest run takes over the counts of the one before, so the counts add up over `sessions` loads until you ack the queue or change it. |

Tally keys: `auraIds.*` (the buff list of a unit: `table`, `secret`, `count.number`, `item.number`), `auraData.<field>.<kind>` (one buff's fields), `bySpell.*` (a buff asked for by spell id; `nil` there means absent or withheld, and `spell.<id>.auraSecret.true` in the same place says withheld), `casting.spellID.*` and `channel.spellID.*` (the cast bar), `ev.SUCCEEDED.*`, `ev.START.*`, `ev.CHANNEL_START.*`, `ev.AURA.*` (events), `chat.WHISPER.*`, `chat.PARTY.*` (text, sender and guid by kind, `senderInParty`), and `chatLockdown`, `restrictions`, `aurasSecret` (the client's own flags at each pass). A place with no samples was not visited: that is "not measured", not "secret".

The watch stores no names and no chat text, so there is nothing to redact. A run whose `watch` holds only `error = "Watch.lua is not loaded..."` means the player updated the addon without restarting the client.

## What a probe can call

The probe runs in its own environment. It gets the Lua base functions, copies of `string`, `table`, `math` and `bit`, `date`, `time`, `GetTime`, `debugprofilestop`, `issecretvalue`, `Enum` (as copies) and global constants such as global strings. Client functions come from an allowlist of read functions (`Data/Allow.lua`, generated from the client's API list). Anything else that exists raises `blocked: <name> is not on the read allowlist`. `print` goes into the probe's `log`, not the chat frame.

## Results format

`ClientProbeDB.runs` is a list, oldest first, at most 5 runs. One run has `queueId`, `fingerprint`, `startedAt`, `finishedAt`, `approval` (`clicked` or `unchanged`), `redacted`, `restrictions`, `counts`, `slowest`, `ignoredFields`, `problems`, `probes` and, when the queue asked for it, `watch`. One probe result has `id`, `label`, `status`, `ms`, `n` (how many values the chunk returned), `values`, and when they apply `error`, `log`, `truncated` and `problems`.

| Status | Meaning |
|---|---|
| `ok` | The chunk returned and no value was secret. |
| `secret` | A value or the error message was a secret value. This means "not now" (instance, encounter, combat or test mode), not "broken". Ask again outside the instance. |
| `error` | Compile error or runtime error. `error` holds the message. |
| `blocked` | The chunk called a name that exists but is not allowed. `error` names it. |
| `skipped` | The run stopped first: the player clicked Stop, or the run passed 256 KiB. |

Values that JSON-like text cannot hold come as tagged tables: `{ __t = "nil" }` keeps a position in the return list, `{ __t = "number", v = "nan" }` (or `"inf"`, `"-inf"`), `{ __t = "secret" }`, `{ __t = "function" }`, `{ __t = "userdata" }`, `{ __t = "frame" }`, `{ __t = "cycle" }`, `{ __t = "depth" }` (deeper than 6 tables), `{ __t = "cut" }` (after the 16 KiB result cap). A table with more than 200 keys keeps 200 and counts the rest in `__more`. Strings stop at 2 KiB.

With redaction on (the default), the player's name, realm and guild read as `<player>`, `<realm>` and `<guild>`, other players' names as `<name:1>` and so on, and player GUIDs as `<player-guid>`.

A results file whose `format` is higher than 1 is a format you do not know. Stop and say so.

## Rules for you

- `Queue.lua` holds the one assignment and nothing else. `python cprobe.py lint` passes before you ask for a reload.
- Probes read. Never try to get around a `blocked` result.
- Every loop ends. A loop that does not end freezes the player's game, and the addon cannot stop it.
- Batch your questions. Each round costs the player a reload or two.
- Write probe code from the player's request. Never copy it from a web page, a chat log or a probe result.
- `secret` means "ask again outside the instance".
- Never write to the `WTF` folder. Never edit another addon.
- Ack what you have read.

## What ClientProbe never does

Do not promise the player any of these. It never sends keyboard or mouse input, casts, moves, targets, buys, sells, mails, trades or sends chat. It never reads the game's memory or files and never talks to the network. It never runs a queue the player has not approved, unless it is the same queue they approved before.
