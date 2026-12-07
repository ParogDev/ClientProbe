-- The question queue. An assistant replaces this file; see LLM.md. It holds this one assignment and nothing else.
local _, ns = ...
ns.queue = {
	format = 1,
	id = "empty",
	probes = {},
}
