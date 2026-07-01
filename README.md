# PS5 libScePlayGo Stub

`libScePlayGo` is a lightweight replacement module for the PlayGo runtime library on PlayStation 5 targets.

The module provides the common PlayGo entry points expected by titles that query installation state, chunk availability, language masks, optional chunks, and progress. It is designed for environments where the real PlayGo service is not available or not useful, while still letting software continue through its normal PlayGo checks.

## What It Does

- Exports a `libScePlayGo` PRX-compatible interface.
- Reports PlayGo chunks as available and installed.
- Tracks simple open, close, initialization, install speed, language mask, and todo-list state.
- Provides deterministic responses for chunk IDs, progress, ETA, optional chunks, and required disc checks.
- Supports an optional runtime config file to adjust the visible chunk layout.
- Can optionally write call logs for debugging PlayGo-related behavior.

By default, the stub behaves optimistically: PlayGo is treated as initialized, all languages are available, all scenarios are supported, and installation is complete.

## Optional Config

At runtime, the module looks for:

```text
/app0/playgo_stub.dat
```

The file is optional. If it is missing or invalid, the module falls back to a default package layout with 1000 chunks.

Supported format (positional lines):

```text
1000
5
en-us,fr,de,it
```

- **Line 1** — chunk count, or a comma-separated list of valid chunk IDs.
- **Line 2** — scenario count (optional).
- **Line 3** — installed voice languages (optional), comma-separated locale names.

Examples:

```text
250
```

```text
0,1,2,10,20,30
3
```

## Voice languages (line 3)

By default the stub reports **every** language as installed. That is fine for
most titles, but some games ship spoken voice for only a subset of languages and
rely on `scePlayGoGetLanguageMask` to tell them which are present, so their own
"fall back to the default voice language" logic can run. If the stub claims a
language is installed when the game ships no voice archive for it, the game skips
the fallback, tries to open a voice file that does not exist, and dialogue goes
**silent**.

List the languages the title actually ships **voice** for on line 3 and the stub
reports exactly those:

```text
1000
0
en-us,fr,de,it
```

Notes:

- Use the title's **Voice** languages — its store "Voice" list, or better, the
  languages it ships voice archives for. Do **not** use "Screen"/subtitle
  languages; those are unrelated to this mask.
- Map "English" to the English the game actually ships (usually `en-us`). Leave
  the other English variant out so, e.g., an `en-gb` console correctly falls back
  to `en-us` instead of trying to load a non-existent `en-gb` voice archive.
- Line 3 is positional, so a line 2 must be present — use `0` if you only need
  languages. Unknown names are ignored (and logged in logging builds).

Accepted names (PlayStation system languages):

| name | | name | | name |
|---|---|---|---|---|
| `ja` (`jp`) | | `sv` (`se`) | | `en-gb` |
| `en-us` | | `da` (`dk`) | | `tr` |
| `fr` (`fr-fr`) | | `no` | | `es-419` (`es-la`) |
| `es` (`es-es`) | | `pl` | | `ar` |
| `de` | | `pt-br` | | `fr-ca` |
| `it` | | `pt-pt` (`pt`) | | `cs` (`cz`) |
| `nl` | | `ru` | | `hu` |
| `ko` (`kr`) | | `fi` | | `el` |
| `zh-hant` (`zh-tw`) | | `zh-hans` (`zh-cn`) | | `ro`, `th`, `vi`, `id` |

## Logging

Logging is disabled by default. When built with logging enabled, the module writes a simple call log to:

```text
/app0/playlgo.log
```

The log is intended to help identify which PlayGo calls a title makes and what the stub returned.

## Scope

This project is a compatibility stub, not a full PlayGo implementation. It does not download, install, verify, or stream real package data. Its purpose is to satisfy PlayGo API usage with predictable responses so titles can continue running in test, research, or compatibility environments.

Based on https://github.com/shadps4-emu/shadPS4/blob/main/src/core/libraries/playgo/playgo.cpp
