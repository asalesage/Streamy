<p align="center">
  <img src=".github/assets/banner.png" alt="Streamy: load the client, check the room, go live. A calm control surface for OBS Studio on macOS" width="100%">
</p>

<p align="center">
  <img alt="Version 1.3.0" src="https://img.shields.io/badge/version-1.3.0-ff643e?style=flat-square">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-101626?style=flat-square&logo=apple&logoColor=white">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-101626?style=flat-square&logo=swift&logoColor=white">
  <img alt="OBS WebSocket v5" src="https://img.shields.io/badge/OBS_WebSocket-v5-101626?style=flat-square&logo=obsstudio&logoColor=white">
  <a href="LICENSE"><img alt="License" src="https://img.shields.io/github/license/asalesage/Streamy?style=flat-square&color=101626"></a>
</p>

<p align="center">
  <a href="#build--install"><b>Install</b></a> ·
  <a href="#using-the-app"><b>Using the app</b></a> ·
  <a href="#mcp-streamable-http-json-responses"><b>MCP</b></a> ·
  <a href="#bitfocus-companion--stream-deck"><b>Stream Deck</b></a> ·
  <a href="#on-air-safety"><b>On-air safety</b></a>
</p>

---

Streamy is a calm macOS control surface (SwiftUI) and MCP server that sits in front of **stock OBS Studio**. OBS isn't forked or modified. Everything goes through OBS WebSocket v5.

<table>
  <tr>
    <td width="33%" valign="top"><b>Ready at a glance</b><br>OBS, ATEM, client, destination and sound, each green or amber before you press Go Live.</td>
    <td width="33%" valign="top"><b>Safe on air</b><br>Confirmed starts, an on-air lock that survives a lost link, and a stop that always wins.</td>
    <td width="33%" valign="top"><b>One controller</b><br>The app, a Stream Deck and AI agents all drive the same service and see the same state.</td>
  </tr>
</table>

### How it fits together

```
 Stream Deck (Bitfocus Companion) ─┐
 AI agents (MCP over Tailscale) ───┼─► streamy-service :3848 ─► OBS WebSocket v5 :4455 ──► OBS ──► RTMP
 Streamy app ──────────────────────┘     (one controller, one state)

 With two or more 16:9 destinations:   OBS ──► streamy-relay :3849 (this Mac only) ──┬─► YouTube
                                                                                     ├─► Facebook
                                                                                     └─► …
```

- **streamy-service** is the only process that controls OBS. It runs as a LaunchAgent (`io.github.asalesage.streamy.service`), starts at login and restarts if it crashes.
- **streamy-relay** sends one OBS stream to several places at once. It is a LaunchAgent of its own (`io.github.asalesage.streamy.relay`), so restarting the service never interrupts a show.
- **The app** is a client of streamy-service. The app, the Stream Deck and any AI agent therefore always see the same client, stream state and telemetry.
- All three are written in Swift and share one core (`Sources/StreamyCore`). It needs no Xcode or Node: everything builds with SwiftPM using the Command Line Tools.

## Data

| What | Where |
|---|---|
| Client profiles (one JSON file per client) | `~/Library/Application Support/Streamy/profiles/<id>.json` |
| Stream keys | `…/secrets/stream-keys.json` (file 0600, folder 0700). Never logged and never returned by any API. |
| API key | `…/.env` → `STUDIO_MCP_API_KEY=…` (0600, generated on first run) |
| Loaded client | `…/state.json` |
| What the relay sends where | `…/secrets/relay-plan.json` (0600). Holds no stream keys. |
| Logs | `…/logs/streamy-service.log`, `…/logs/streamy-relay.log`. No keys or addresses. |

Stream Deck and AI agent setups use that API key. To change the ports, set `STUDIO_MCP_PORT` (service) or `STREAMY_RELAY_PORT` (relay) in the same file.

Streamy uses a 0600 secrets file rather than the Keychain on purpose. The app and the background service are separate unsigned binaries, so with Keychain items macOS would interrupt with an access prompt on every login.

Example profile (`profiles/acme.json`). The stream key is set in the app's Profiles sheet, not in this file. Keys are filed by destination `id`, so give every destination in every profile its own; two that share one are refused:
```json
{"id":"acme","clientName":"Acme Church","showTitle":"Sunday Service",
 "destinations":[{"id":"acme-youtube","platform":"YouTube","aspect":"16:9","rtmpURL":"rtmps://a.rtmps.youtube.com:443/live2"}]}
```
Optional: `"recordShows": true`, and `"rehearsal": {…}`, a destination of its own with its own `id`.

## Build / install

```bash
./scripts/build-app.sh      # release build → dist/
./scripts/install.sh        # builds, then app → ~/Applications, service and relay → LaunchAgents (refuses while on air)
./scripts/uninstall.sh      # removes app, service and relay, keeps profiles/keys/.env
./scripts/tailscale-serve.sh  # tailnet-only HTTPS on :8448 (never Funnel), won't overwrite existing entries
```

Visual QC snapshots are rendered offscreen with mock data: `dist/Streamy.app/Contents/MacOS/Streamy --snapshots ./snapshots`.
Run the app against a mock state with `--mock standby|onAir|degraded|error|noService|linkLost|streamFailed|crowded|firstRun|noClient|rehearsal|rehearsing|wrongPlace`.
The app icon is built from `Resources/AppIcon-source.png` by `swift scripts/make-icon.swift`.

## Using the app

- **Shortcuts:** ⇧⌘L Go Live, ⇧⌘E End Stream, ⌘1–⌘9 switch client, ⌘, Profiles. Go Live and End Stream always open the same confirmation as the buttons.
- **OBS and ATEM lights:** click one to see what's wrong and how to fix it.
- **First run:** with no clients, the right side says so and offers Add Client. With clients but none loaded, it lists them to pick from.
- **Off air, the bottom panel is a readiness check:** OBS, ATEM, client, destination and sound, each green or amber, so everything Go Live needs is visible before you press it. Sound is a hint, not a gate: a quiet room before the show is normal, so "Silent" never blocks Go Live.
- **Sound.** Streamy reads OBS's audio meters. On air, a Sound reading sits beside bitrate and dropped frames, and after 10 seconds of silence it warns "No sound for N s". It never stops a stream. It is one level for the whole program, not a mixer.
- **Warnings.** On air, whatever is wrong is listed under the client's name, worst first, with what to do: live to the wrong place, OBS not answering, a destination that dropped or refused the stream, reconnecting, silence, ATEM out of the picture, dropped frames, a falling bitrate, an overloaded Mac, a failed recording, a nearly full disk. The menu bar and the Stream Deck name the worst one.
- **Safety recording.** With "Record every show" on, OBS records to this Mac while the stream runs. Streamy only stops a recording it started. If the stream ends by itself the recording keeps going, and "Stop Recording" appears above Go Live. A recording that can't start is a warning; it never holds up a show.
- **Rehearsal.** Give a client a separate private or unlisted stream in Profiles and a Rehearsal switch appears. A rehearsal is amber, never red, refuses to use a key that belongs to a show, and goes back to the real show when you end it. Streamy can't see whether a platform has that stream set to private.
- **Go Live sheet.** It shows the picture, the sound level, the destinations and your notes, so the last look is at the real thing.
- **Open OBS** appears above Go Live when OBS isn't connected.
- **Last show.** When a stream ends, the off-air panel shows its length, average bitrate, dropped frames and any silence, and the same line goes into the log. It is kept until the service restarts.
- **Preview.** About 9 pictures a second off air and 5 on air, so setup feels responsive without loading OBS during a show.
- **Notes** you save on a client show under its destinations.
- **If the service stops answering,** a Restart button appears above Go Live.
- **If something goes wrong while Streamy is behind another app** (OBS link lost, stream ended, service down), its Dock icon bounces. It makes no sound, because this Mac's audio may be in the program mix.
- **While on air** a red "On Air" item with the elapsed time sits in the menu bar, with Show Streamy and End Stream. The Dock icon shows LIVE, closing the window keeps the app in the Dock, and quitting warns first. Quitting never ends a stream.
- **Logos:** in Profiles, choose or drop an image. It's copied to `…/logos/`, cropped or padded to a square, and shown in the client list, the switcher and the Go Live confirmation.
- **Duplicate client** (in Profiles) copies everything except stream keys and the logo, so two clients can't share a key or look the same.

## MCP (Streamable HTTP, JSON responses)

`POST /mcp` with `Authorization: Bearer $STUDIO_MCP_API_KEY`. Protocol versions 2025-06-18, 2025-03-26 and 2024-11-05.

| Tool | Notes |
|---|---|
| `list_clients` | Names, show titles, destinations (platform and aspect). No URLs or keys. |
| `get_status` | OBS/ATEM health, loaded client, stream state, bitrate/FPS/dropped frames, per-destination status |
| `preflight` | pass/warn/fail checklist. Changes nothing. |
| `switch_client` | `{client_id, rehearsal?}`. Refused while on air. Loads the show unless `rehearsal` is `true`. |
| `start_stream` | `{confirm: true, client_id, rehearsal?}`. Client and rehearsal must both match what's loaded, and preflight must have no failures. A `rehearsal` that isn't true or false is refused. |
| `stop_stream` | `{confirm: true}` |

`GET /health` (no auth): `ok, version, obsConnected, atemSignal, activeClient, activeClientId, streamState`.

## Bitfocus Companion / Stream Deck

Use Companion's **Generic HTTP** module. Base URL `http://127.0.0.1:3848`. Add the header `Authorization: Bearer <STUDIO_MCP_API_KEY>` and `Content-Type: application/json`.

| Button | Method + path | Body |
|---|---|---|
| Load client | `POST /api/switch-client` | `{"client_id":"acme"}` |
| Go live | `POST /api/start-stream` | `{"client_id":"acme","confirm":true}` |
| Stop | `POST /api/stop-stream` | `{"confirm":true}` |
| Stop a recording left running | `POST /api/stop-recording` | `{"confirm":true}` |
| Status (feedback/polling) | `GET /api/status` | — |
| Client list | `GET /api/clients` | — |
| Preflight | `POST /api/preflight` | — |

Query parameters also work for simple buttons, e.g. `POST /api/stop-stream?confirm=true`. Errors return `{ok:false, error}`: 401 for a bad token, 409 while on air or not ready, and 422 when a request is refused (no confirm, or the wrong client).

## How destinations reach OBS

Destinations are loaded on `switch_client` (standby only) and again right before Go Live.

- **One 16:9 destination:** it is written into OBS's own stream settings, and OBS streams straight to it.
- **Two or more:** OBS streams once, to `streamy-relay` on this Mac, and the relay passes the same video to every one of them. Nothing is encoded again, so the extra load on the Mac is small and no OBS plugin is needed.
- **9:16 destinations** need a vertical picture, which means Aitum Vertical in OBS. Streamy doesn't drive it yet. They show as "Needs plugin" or "Set up in OBS", and the Go Live sheet lists them under "Not included".

**Upload speed is the limit.** Each destination is a full upload of its own: 6 Mbps to three places needs 18 Mbps, plus room to spare.

On air, each destination stands alone:

- One that drops is retried until it's back while the others carry on. It shows "Reconnecting" and a warning names it.
- One that refuses the stream, usually a wrong or expired key, says so. The show goes out to the rest.
- One that is too slow loses frames by itself, with its own warning.
- OBS is told it's live only once at least one destination has accepted the stream.

**If the relay isn't running,** the first destination still loads straight into OBS and the others show "Relay off". If it stops after they were loaded, Go Live refuses once and names who would be left out.

In `/api/status`, a destination's `status` can also be `connecting`, `reason` can be `relayOff` or `notInShow`, and `multistream.relay` says whether the relay is answering.

## ATEM health

The ATEM can come in either way, and the app works out which from the sources in OBS:

| Path | OBS source | Counts as arriving when |
|---|---|---|
| USB-C | Video Capture Device set to the ATEM (or an input named "ATEM…") | a USB device named "ATEM" is attached |
| UltraStudio | Blackmagic Device (`decklink-input`) | Blackmagic's driver reports video locked on that device's input |

ATEM signal is green only when the video is arriving **and** that source is in the program scene (`GetSourceActive.videoActive`). If the driver can't answer, that counts as no signal.

The UltraStudio check reads status only and never opens the device. It proves that video is arriving, not which video: if the ATEM's output is set to multiview, the light is still green, so look at the preview.

## On-air safety

- **One command at a time.** `switch_client` and `start_stream` can't overlap. Right before StartStream the service checks that OBS holds exactly the confirmed client's destination.
- **The on-air lock outlives a lost link.** It is saved in `state.json` before StartStream and cleared only when OBS confirms it's idle, or has quit. If the link drops or the service restarts mid-show, `onAirUnverified` is true, the app shows "MAY STILL BE LIVE", and switching and editing stay locked.
- **Go Live starts the client named on the sheet or nothing.** If another surface switches client while the sheet is open, it closes and says so.
- **A stream that ends without a stop from here becomes a visible error,** not a quiet return to Standby.
- **A stop always wins over a start.** If a stop arrives while a start is still running its checks, the start is cancelled and nothing reaches OBS.
- **A start that OBS never confirmed still counts.** After Streamy gives up waiting, OBS may yet go live. For five minutes Streamy won't start a different client or rehearsal, or change OBS's destination, and it says why. The block ends as soon as OBS says it has stopped trying, or has been closed.
- **A recording kept after a show died stays running** until someone stops it. A failed retry in OBS doesn't end it.
- **A client picked while OBS is closed loads when OBS connects,** but only once OBS says it's idle.
- **A damaged stream-key file blocks saving** instead of being replaced, so other clients' keys aren't lost.
- **9:16-only clients can't go live without Aitum Vertical.** The 16:9 program is never sent to a vertical destination.

## Tests

`swift build && python3 tests/safety_test.py` runs the real service against `mock-obs` in a temporary data folder (ports 3859–3861 and 4466–4468). It covers slow connections, stops, crashes, the web and MCP gates, and takes a few minutes. It never touches the installed service, your profiles or OBS.

- `python3 tests/trouble_test.py`: warnings, recording and rehearsal, on the same fake OBS. Safe to run beside the first.
- `python3 tests/relay_test.py`: the relay alone, against fake platforms on this Mac: drops, refusals, a slow platform, restarts, encryption, long shows.
- `python3 tests/multistream_test.py`: the service and the relay together, with a fake OBS and fake platforms.
- `python3 tests/failure_rehearsal.py`: breaks things on purpose with the **real** OBS app, in a second copy with its own temporary settings, streaming only to a receiver on this Mac. It cuts the connection, stalls it, kills the service, then freezes and kills that OBS. Your own OBS and its settings aren't used. Don't run it during a show: it uses the same processor.
- `python3 tests/real_multistream_test.py`: the same second copy of OBS, streaming through the relay to three receivers on this Mac. The same caution applies.

## Stream Deck (Bitfocus Buttons)

In Bitfocus Buttons, an HTTP connection and a small workflow can drive three buttons:

- **Status:** STANDBY with the loaded client, ON AIR in red with the timer, amber for NO OBS, ERROR, OFFLINE or NO KEY, and on air the warning itself, in amber with the timer still showing.
- **Go Live:** two presses within 4 seconds. The first shows "PRESS AGAIN" and the client's name; the second starts that client. If the loaded client changed in between, Streamy refuses. It only starts real shows: while a rehearsal is loaded it's refused.
- **End Stream:** two presses within 4 seconds.

The workflow polls `/api/status` once a second. Bitfocus stores Streamy's API key as plain text, so treat that machine as trusted.
