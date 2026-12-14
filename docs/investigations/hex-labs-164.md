# Hex Labs crosswalk · 14 December 2026

[Audit, revisions and production evidence](hex-parity-164.md). Exhaustive for the two desktop `define_features!` registries, not a count of shipped features. `H:D` = stable:dev line in `src/labs/feature.rs`; — means dev addition. See the matching variant in `src/labs/description.rs` and `gates.rs` for intent and runtime gates. Platform is the registry mask, not proof of build availability. `internal` = Dev audience, not the dev branch.

Similar = similar user action, **not** identical implementation. Partial = a related path only. Gap = no comparable option established. Other OS = unavailable on macOS; not a Mac backlog item. These are source judgments, not tests of every switch.

## Annotate

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `gnome-annotate` | 198:199 | linux | Other OS | No corresponding platform target |
| `annotate-pointer-screen` | 199:200 | linux | Other OS | No corresponding platform target |
| `screenshots` | 200:201 | macos | Gap | No screen capture and annotation product |
| `annotate-replay` | 215:216 | macos | Gap | No screen capture and annotation product |
| `copy-capture-zip` | 225:227 | every | Gap | No screen capture and annotation product |
| `annotate-agent-tools` | 237:239 | every | Gap | No screen capture and annotation product |
| `annotate-agent-install` | 238:240 | every | Gap | No screen capture and annotation product |
| `annotate-shortcut-pastes` | 239:241 | macos | Gap | No screen capture and annotation product |
| `annotate-last-session` | 240:242 | every | Gap | No screen capture and annotation product |
| `annotate-repeat-send` | 241:243 | every | Gap | No screen capture and annotation product |
| `annotate-arrow-suggestions` | 242:244 | macos | Gap | No screen capture and annotation product |
| `screenshot-auto-close` | 254:256 | macos | Gap | No screen capture and annotation product |
| `unified-capture` | 261:263 | macos | Gap | No screen capture and annotation product |

## Dictation

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `voice-filter` | 147:147 | macos/linux internal | Gap | No virtual device or live command engine |
| `live-text` | 148:148 | every | Gap | No live dictation text or matching latency mode |
| `faster-live-text` | 149:149 | every | Gap | No live dictation text or matching latency mode |
| `live-typing` | 150:150 | linux | Other OS | No corresponding platform target |
| `pause-browser` | 155:155 | macos | Partial | Media action, not distinct browser routing |
| `keep-microphone-open` | 158:158 | every | Partial | Idle release choice, not timed keep-alive |
| `skip-pauses` | 183:184 | windows/linux | Other OS | No corresponding platform target |
| `appearance` | 191:192 | every | Gap | No corresponding visual option established |
| `hide-menu-bar-icon` | 192:193 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `start-in-menu-bar` | 193:194 | macos | Partial | Start as menu utility, no matching independent launch setting found |
| `notch-indicator` | 196:197 | macos | Gap | No corresponding visual option established |
| `speakers-only` | 220:221 | every | Gap | No equivalent recording or routing option found |
| `stop-phrase` | 229:231 | every | Partial | Post-ASR suffix handling, not a live stop |
| `vocabulary-files` | 235:237 | every | Similar | CSV import, merge and export |
| `vocabulary-menu` | 236:238 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `hud-height` | 245:247 | macos | Partial | Position and level HUD, not equivalent styling or placement controls |
| `indicator-follows-mouse` | 246:248 | macos | Gap | No corresponding visual option established |
| `voice-isolation` | 247:249 | macos | Gap | No equivalent recording or routing option found |
| `liquid-glass-hud` | 257:259 | macos | Gap | No corresponding visual option established |
| `voice-remote` | 258:260 | macos internal | Gap | No virtual device or live command engine |
| `classic-indicator` | 262:264 | every | Partial | Position and level HUD, not equivalent styling or placement controls |
| `rise-and-fall-sounds` | 263:265 | every | Partial | Sound themes, not the same set |
| `keep-bluetooth-mic-warm` | 265:267 | macos | Gap | No equivalent recording or routing option found |
| `dictation-mic` | 266:268 | macos | Gap | No running-app API, stream or CLI capture control |
| `backup-microphone` | 267:269 | macos | Gap | No equivalent recording or routing option found |
| `airpods-direct-capture` | 268:270 | linux | Other OS | No corresponding platform target |
| `airpods-stereo` | 269:271 | macos | Gap | No equivalent recording or routing option found |
| `vocabulary-spellings` | 273:275 | every | Partial | Different rules, scope or phrase set; see Output comparison |
| `sound-alike-vocabulary` | 274:276 | every | Gap | No equivalent specialized cleanup, symbols or Try correction flow found |
| `settings-rows` | —:284 | every | Partial | Settings lookup and grouped rows, different layout |
| `sidebar-search` | —:285 | every | Partial | Settings lookup and grouped rows, different layout |
| `toggle-stop-immediately` | —:286 | macos | Gap | No equivalent recording or routing option found |

## History

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `history-stats` | 180:181 | every | Partial | Stats strip; not equivalent metric set or drill-down |
| `history-stats-strip` | 181:182 | every | Partial | Stats strip; not equivalent metric set or drill-down |
| `recent-dictations` | 182:183 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `keep-recordings` | 190:191 | every | Similar | Optional CAF and replay |
| `copy-dictation-audio` | 228:230 | every | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `keep-cancelled-words` | 234:236 | macos | Gap | No cancelled-word recovery option found |
| `history-actions` | 278:280 | every | Partial | Compare raw and final; no equivalent mode rerun |

## Meetings

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `gnome-meeting-capsules` | 197:198 | linux | Other OS | No corresponding platform target |
| `calendar-menu` | 221:222 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `hide-unanswered-invites` | —:223 | macos | Gap | No matching meeting filter, control or tag store found |
| `stop-any-call-recording` | 248:250 | every | Partial | Warning only, deliberately no mic-based stop |
| `meeting-microphone-mute` | 250:252 | macos | Similar | Capsule mute and optional menu; preserve system time |
| `meeting-audio-source` | 251:253 | every | Gap | No matching meeting filter, control or tag store found |
| `meeting-api-status` | 252:254 | every | Gap | No running-app API, stream or CLI capture control |
| `hide-meeting-menu-bar-timer` | 255:257 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `meeting-radar` | 259:261 | macos internal | Gap | No call playback mute with keyword alerts |
| `meeting-shortcut` | 260:262 | every | Gap | No matching trigger or binding option found |
| `meet-app-speaker-names` | 264:266 | windows | Other OS | No corresponding platform target |
| `meeting-lifecycle-events` | 270:272 | every | Gap | No running-app API, stream or CLI capture control |
| `meeting-tags` | 271:273 | every | Gap | No matching meeting filter, control or tag store found |
| `meeting-retranscribe` | 276:278 | every | Partial | Reprocess, no language and previous-version pair |
| `speaker-diarization` | 279:281 | every | Partial | Sortformer and manual editing, not the same attribution pipeline |
| `meeting-exclude-dictation` | —:287 | macos | Gap | No matching meeting filter, control or tag store found |

## Models

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `keyboard-model-switching` | 152:152 | every | Gap | No separate model picker, format, switching or runtime policy |
| `model-switch-shortcut` | 153:153 | every | Gap | No separate model picker, format, switching or runtime policy |
| `unload-idle` | 157:157 | every | Gap | No separate model picker, format, switching or runtime policy |
| `picker-sort-filter` | 173:174 | every | Gap | No separate model picker, format, switching or runtime policy |
| `benchmark-details` | 177:178 | every | Gap | No separate model picker, format, switching or runtime policy |
| `parakeet-ultra` | 178:179 | every | Gap | No separate model picker, format, switching or runtime policy |
| `model-in-place` | 185:186 | every | Gap | No separate model picker, format, switching or runtime policy |
| `k-quant-models` | 186:187 | every | Gap | No separate model picker, format, switching or runtime policy |
| `picker-downloaded` | 187:188 | every | Gap | No separate model picker, format, switching or runtime policy |
| `drop-transcribe` | 233:235 | every | Partial | Meeting import, not picker-based model testing |
| `only-my-languages` | —:283 | every | Gap | No separate model picker, format, switching or runtime policy |

## Output

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `terminal-paste` | 151:151 | windows | Other OS | No corresponding platform target |
| `keep-on-clipboard` | 159:159 | every | Similar | Disable clipboard restoration in Output |
| `paste-dictation-audio` | —:160 | macos | Gap | No matching delivery action; avoid focus theft or implicit send |
| `copy-only` | 160:161 | macos/windows | Similar | Default clipboard path, not an experimental mode |
| `return-to-app` | 161:162 | macos | Gap | No matching delivery action; avoid focus theft or implicit send |
| `spoken-formatting` | 162:163 | every | Partial | Different rules, scope or phrase set; see Output comparison |
| `filler-words` | 163:164 | every | Partial | Different rules, scope or phrase set; see Output comparison |
| `tech-words` | 164:165 | every | Gap | No equivalent specialized cleanup, symbols or Try correction flow found |
| `italian-cleanup` | 165:166 | every | Gap | No equivalent specialized cleanup, symbols or Try correction flow found |
| `clean-up-apple-intelligence` | 166:167 | macos | Partial | Different rules, scope or phrase set; see Output comparison |
| `neutral-voice` | 167:168 | macos | Gap | No matching rewrite pipeline |
| `prompt-rewrite` | 168:169 | macos | Gap | No matching rewrite pipeline |
| `smart-spacing` | 171:172 | macos | Partial | Continuation spacing, not general caret-aware insertion |
| `spoken-symbols` | 172:173 | every | Partial | Included in SpokenFormatting.swift:81, not a separate switch |
| `output-fixes` | 184:185 | every | Gap | No equivalent specialized cleanup, symbols or Try correction flow found |
| `gnome-clipboard-restore` | 194:195 | linux | Other OS | No corresponding platform target |
| `typed-text` | 195:196 | linux | Other OS | No corresponding platform target |
| `opencode-in-wsl` | 217:218 | windows | Other OS | No corresponding platform target |
| `api-processing` | 218:219 | every | Gap | No running-app API, stream or CLI capture control |
| `api-timestamps` | 219:220 | every | Gap | No running-app API, stream or CLI capture control |
| `voice-prompt` | 224:226 | every | Gap | No matching rewrite pipeline |
| `yolo-mode` | 226:228 | every | Gap | No matching delivery action; avoid focus theft or implicit send |
| `cursor-context` | 227:229 | macos | Gap | No matching rewrite pipeline |
| `modes-editor` | 231:233 | every | Partial | App-specific output rules only |
| `skip-short-rewrites` | 232:234 | every | Gap | No matching rewrite pipeline |
| `signature` | 243:245 | every | Partial | Different rules, scope or phrase set; see Output comparison |
| `dictation-style` | 244:246 | every | Similar | Four built-in styles; different transforms |
| `clipboard-phrase` | 249:251 | every | Partial | Different rules, scope or phrase set; see Output comparison |
| `horizon-typing` | 272:274 | macos | Gap | No matching delivery action; avoid focus theft or implicit send |

## Shortcuts

| Switch | H:D | Platform | BellaVox | Difference |
|---|---|---|---|---|
| `mouse-shortcuts` | 154:154 | macos | Gap | No matching trigger or binding option found |
| `share-shortcut` | 156:156 | windows | Other OS | No corresponding platform target |
| `second-dictation-shortcut` | 169:170 | every | Partial | Simultaneous copy and enhanced paths are not extra mode slots |
| `terminal-paste-shortcut` | 170:171 | windows/linux | Other OS | No corresponding platform target |
| `sided-modifier-chords` | 174:175 | macos | Partial | Side selection, not arbitrary sided combinations |
| `tap-or-hold` | 175:176 | macos/linux | Similar | Enhanced hold or tap state machine |
| `double-tap-modifiers` | 176:177 | macos | Gap | No matching trigger or binding option found |
| `special-keys` | 179:180 | windows/linux | Other OS | No corresponding platform target |
| `section-key` | 188:189 | macos/linux | Gap | No matching trigger or binding option found |
| `microphone-key` | 189:190 | macos | Gap | No matching trigger or binding option found |
| `caps-lock-dictation` | 216:217 | macos | Gap | No matching trigger or binding option found |
| `more-dictation-shortcuts` | 222:224 | macos | Gap | No matching trigger or binding option found |
| `pause-menu` | 223:225 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `hold-through-keys` | 230:232 | macos/windows | Gap | No matching trigger or binding option found |
| `middle-mouse-dictation` | 253:255 | macos | Gap | No matching trigger or binding option found |
| `dictation-menu` | 256:258 | macos | Similar | Menu action or visibility toggle; see DesktopLabsView and StatusItemController |
| `cancel-any-mode` | 275:277 | every | Partial | Esc and menu cancellation, different modes and confirmation |
| `shortcut-picks-mode` | 277:279 | macos | Gap | No matching trigger or binding option found |
| `compositor-shortcuts` | 280:282 | linux | Other OS | No corresponding platform target |
