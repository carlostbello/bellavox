# Meeting tag queries

Meeting tags are labels saved on the meeting header. Both `lvtool meetings` and MCP read them from the same meeting corpus, including readable live and interrupted meetings. Old headers without tags produce an empty `tags` array in meeting list results.

| Lookup | lvtool | MCP tool and arguments |
| --- | --- | --- |
| List all tags | `lvtool meetings tags list --json` | `list_meeting_tags` with `{}` |
| List tags starting with “pro” | `lvtool meetings tags list --prefix pro --json` | `list_meeting_tags` with `{"prefix":"pro"}` |
| List meetings tagged “Project Blue” | `lvtool meetings list --tag "Project Blue" --json` | `list_meetings` with `{"tag":"Project Blue"}` |
| Find “budget” in meetings tagged “Project Blue” | `lvtool meetings search budget --tag "Project Blue" --json` | `search_transcripts` with `{"query":"budget","tag":"Project Blue"}` |

The tag catalog returns `{"tags":[{"name":"Project Blue","meetings":2}]}`. It groups labels case-insensitively, counts each meeting once per label, uses the newest meeting's spelling, and sorts by case-folded name. The optional prefix is case-insensitive. With no matching labels the catalog returns `{"tags":[]}`.

Meeting list and search filters match the full label, ignoring case and collapsing runs of whitespace. An empty tag filter is an argument error. An unknown label returns zero results. The tag filter combines with the existing date, text, and meeting filters. It narrows the candidate meetings before transcript ranking and limits are applied. Search terms still match meeting content such as titles and transcript segments. Dictation history is excluded when a tag filter is active, even when history is requested.

For isolated CLI usage, append `--root /path/to/fixture` to the command or pass the same root to `lvtool mcp`. These queries are read-only.
