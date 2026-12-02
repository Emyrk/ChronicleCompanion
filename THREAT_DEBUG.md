# Threat diagnostics

`/chronicle threatdebug` starts an opt-in capture for up to 30 seconds.
`/chronicle threatdebug stop` stops and writes it early. Repeating start while
active does not create a second capture. Normal logging need not be enabled.
The command requires Nampower's `WriteCustomFile` API. It does not change saved
settings or the normal threat request limit (10).

**Privacy warning:** the capture records **ALL received addon messages**, not
just threat data. This includes sender names and unrelated or private addon
payloads. It also records outgoing `TWT_UDTS*` requests from any addon, target
names/GUIDs, the zone, group channel, and start time. Inspect and redact the
file before sharing it. No capture runs until explicitly requested.

The file is `CustomData\Chronicle_ThreatDebug_<CharacterName>.txt`. Captures
append to the same local file. There is no automatic deletion, disk rotation,
or upload by this command. Delete it manually when finished. Raw messages are
buffered in memory until stop/timeout; reaching 1 MiB of buffered event lines
stops the capture early and writes the collected data (plus header/summary).
The message that crosses that limit is not retained. Reloading or exiting
before stop can lose a buffered capture. File-write failures are reported in
chat and the buffer is released, not retried.

To send test requests, stay in a raid/party and target an attackable non-player
mob. With `SendAddonMessage` available, the diagnostic sends at most one
request per second, cycling requested limits `40, 5, 20, 11, 40, 10`.
Without a group, suitable target, or send API it still captures incoming data.
Other addons and normal Chronicle polling continue unchanged.

`/chronicle threatdebug probe` additionally alternates experimental paging
parameter guesses with limit requests. These guesses are not a supported server
API and may be ignored. Use only when deliberately investigating the protocol.

Each event has elapsed milliseconds and either `RECV`, `SEND`, or `TARGET`.
Received lines include prefix, channel, sender, original message length, a
count of non-empty threat entries when recognized, and message contents.
Backslashes, tabs, carriage returns, and newlines in fields are escaped to keep
one event per line. A message from the same prefix/sender less than 0.5 seconds
after a threat answer is labeled `FOLLOWUP?` if it lacks `TWTv4=`. This is only
a heuristic, not proof of a split response. The summary counts answers, maximum
entries/answer length, and possible followups.

The capture frame unregisters its event and clears callbacks on stop. Its
`SendAddonMessage` wrapper is removed if still the active function. If another
addon wrapped it meanwhile, that hook is left intact and Chronicle's wrapper
becomes inert outside captures, avoiding hook-chain corruption or stacking on
subsequent starts.

## Tests

Run `tests/threat_debug_test.lua` with Lua 5.0.3 from the repository root.
It is standalone and does not depend on the upstream output harness or the
short-response filter tests. All time, events, sends, and file writes are faked.
