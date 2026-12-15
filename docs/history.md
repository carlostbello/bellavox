# Dictation history

Open **History** to search saved dictations and inspect their transcripts. The
chart button opens analytics across all saved dictations, including activity over
the last 14 local calendar days, active days, longest streak, estimated time
saved, and the five most-used target apps.

## Read-only CLI

```sh
lvtool history
lvtool history list --since 7d --app com.apple.Notes --text "follow up" --limit 20
lvtool history list --since 2026-12-01 --until 2026-12-07 --raw --order oldest --json
lvtool history stats --since 30d --daily --top-apps 10 --typing-wpm 55 --json
```

- Both commands accept inclusive `--since` and `--until` bounds. For
  `YYYY-MM-DD`, `today`, and `yesterday`, the date bounds use the local
  calendar day. ISO-8601 timestamps, `now`, and relative offsets such as
  `30m`, `36h`, `7d`, and `2w` are also supported.
- `--app` matches the bundle identifier case-insensitively. Use `unknown` for
  entries without a recorded app. `--text` matches a substring, ignoring case
  and accents. `--raw` displays and filters the raw recognition text.
- Listing defaults to newest first and includes every match unless you set
  `--limit`. JSON listing returns an array whose `text` field contains the
  selected transcript. JSON timestamps are in UTC.
- Stats use final text from matched entries. `--daily` adds counts, words, and
  (in JSON) speaking seconds for active local days in chronological order.
  `--top-apps` defaults to five, ranked by dictation count and then bundle ID.
- The time-saved estimate compares final words from timed entries against a
  typing baseline of 40 words per minute and subtracts recorded speaking time.
  The estimate has a floor of zero. Override the baseline for CLI stats with
  `--typing-wpm`. The estimate excludes entries without a recorded duration.

Use `--root <dir>` or set `LV_DATA_DIR` to select a data root. The default is
`~/Library/Application Support/LocalVoice`. These commands only read saved
history. A missing history file returns an empty result. Exit code 64 indicates
invalid arguments and exit code 6 indicates a read or output error.
