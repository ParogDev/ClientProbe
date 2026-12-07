# Changelog

## 0.1.0

Allowlist: first version, 4151 names generated from the Forever API dump (see `tools/gen_allow.py`). Action menu: none yet; action requests in a queue are shown but never run.

- Queue file format 1, with refusal of unknown formats and of queues that break a rule.
- Read-only sandbox with a generated allowlist and a denylist.
- Results in `ClientProbeDB.runs` with caps, `ack`, secret-value markers and name redaction.
- Approval by `/cprobe run`; an unchanged approved queue runs without asking.
- `LLM.md` for assistants.
