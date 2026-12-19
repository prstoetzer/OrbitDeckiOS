# OrbitDeck 1.2 — change log since 1.1 (working notes)

Running log of everything added or changed since **1.1 (5)**, for the 1.2 App Store notes and the website/documentation update. The website (`docs/`) and the in-app Help now cover everything below (new pages: `watch.html`, `cwkeyer.html`, `flexradio.html`, `moon.html`; a "What's new in 1.2" section on the home page).

Builds so far: 1.2 (1), in progress. The build each item landed in is shown in brackets.

---

## Highlights (for the App Store "What's New")

- **Apple Watch app** — your next passes on your wrist, with live countdowns, AOS/max/LOS details and a sky plot that follows the satellite during the pass. Uses the same satellites as the Live Activity (auto-switch priorities, else favorites). [1]
- **AMSAT's new orbital-data address** — elements now come from orbdata.amsat.org, AMSAT's new home for its twice-daily bulletins. Nothing to change on your side. [1]
- **Live Activity fixes** — readable in Light Mode, no more cut-off times or names in the Dynamic Island on narrow islands, and a clearer Apple Watch Smart Stack layout. [1]
- **IC-705 / IC-905 Bluetooth** — OrbitDeck now shares the radio's single per-phone pairing with other apps on the same iPhone. After updating, delete the old "ORBITDECK APP" entry on the radio and pair once more (Pairing Reception). [1]
- **iPhone Duo and narrow screens** — drop-down menus, pass lists and detail cards adapt to the folded and unfolded displays instead of squeezing or shrinking text. [1]
- **Send CW from your phone** — macros (F1–F12 with {MYCALL}/{CALL}/{SAVEQSO}…), a live type-ahead keyboard and instant Stop, through the radio's own keyer (Icom, Kenwood, FlexRadio) or as MCW audio; CW-uplink toggle for linear transponders. [1]
- **FlexRadio SmartSDR** — FLEX-6000/8000 and Aurora over your network: two slices, full duplex, Doppler, PTT and CW. [1]
- **Moon** — Moon rise/set in Next Passes, the Moon on the map, and EME Doppler for the radio ("Track Moon"). [1]
- **More rotators** — Green Heron RT-21 and Hy-Gain DCU-1, SPID MD-01/02 over the network, AntRunner; a North end-stop guard and a GS-232 command gap. [1]
- **SSDV pictures, Audio Explorer, satellite notices** — decode SSDV images from packet satellites, browse pass recordings as a zoomable waveform with markers, and see when a satellite is off or inactive. [1]

---

## Orbital data

- **AMSAT feed moved to orbdata.amsat.org** — the built-in AMSAT source is now `https://orbdata.amsat.org/gpdata/current/daily-bulletin.json` (same OMM JSON, same path; AMSAT publishes shortly after 00:00 and 12:00 UTC). A source-URL override saved against the old `newark192.amsat.org` host is rewritten to the new host on launch, keeping its path. Settings caption, Help/website and privacy page updated. Tests: `AMSATFeedHostTests`. [1]
- The automatic refresh already only fetches when the catalog is over a day old, which matches AMSAT's once-or-twice-a-day guidance. [1]

## Live Activity / Dynamic Island / Apple Watch Smart Stack

- **Lock Screen in Light Mode** — the activity now uses the system background with semantic text colors instead of a 75% black tint under hard-coded white text, whose secondary lines (times, "Then …", the "in" label) disappeared wherever the tint wasn't drawn. Accent uses a deeper teal on light backgrounds. [1]
- **Compact island on limited width** (iPhone Duo, landscape, two activities) — the AOS/LOS time drops "Z"/AM-PM, then the arrow, instead of truncating to "19…". [1]
- **Expanded island** — a long name ("TEVEL2-9 (RADFXSAT-2)") falls back to its short form instead of truncating. [1]
- **Smart Stack fits every watch size** — the tile stacked name, countdown, progress bar and caption in about 90 pt, but the Smart Stack slot is 69.5 pt tall on a 40 mm watch (81.5 pt on Ultra), so most watches cut off the name and the bottom line. Rows now drop out instead, least important first (progress bar, then caption); name and countdown always show, also at the largest text sizes. Verified at the 40 mm and Ultra slot sizes with a DEBUG-only preview widget. [1]
- **Smart Stack (Apple Watch, CarPlay)** — a rise/set arrow replaces "in", which read like an AOS countdown during a pass; the stale and "no more passes" hints have shorter fallbacks instead of "Open OrbitDeck to upd…"; the AOS/LOS line falls back to a shorter clock. [1]

## Rig control

- **IC-705 / IC-905 built-in Bluetooth shares one pairing** (PR #10, Filip Melik) — the radio keeps only one app pairing per phone and silently drops a second app's sign-in. OrbitDeck now signs in as the phone: ID = the radio's CoreBluetooth identifier (the same for every app on the phone), name = the phone's name as 16 printable upper-case ASCII bytes (usually `IPHONE`). **Existing pairings must be redone once**: delete "ORBITDECK APP" on the radio, open Pairing Reception, connect. The connect error hint and the self-test hint say so; `docs/catcontrol.html` updated. Tests: `IcomBLEDeviceNameTests`. [1]

## Layout: drop-downs, iPhone Duo and narrow screens

- **Adaptive drop-down rows** (`AdaptiveMenuRow`) — label and menu on one line when both fit, label above the menu otherwise, so neither wraps nor truncates. Applied across Settings (Location source, GP Source and Group, Higher priority rises), CAT (Connection, Full duplex, Controls, CTCSS rows), Rotator (Protocol, Sun/Moon below horizon, Azimuth range), FT4/Packet/APRS settings rows, Home and Orbital Analysis transponder rows, AMSAT name, Printable, Second satellite / Satellite pickers, DX Doppler transponder, and the Bench-tools choice fields. [1]
- **Single-line menus on Radio** — Transponder and "Plan for pass" no longer wrap onto two centered lines on a narrow screen. [1]
- **Shorter display text** where segments truncated (full wording kept for VoiceOver): Link / Playbook / Passband, Now / Raster / Eclipses, True rule / Fixed DL / Fixed UL, Cluster; pass menus show minutes without seconds. No stored values changed. [1]
- **Frequency step control** — the 10 Hz … 5 kHz segments move to their own row under the −/+ buttons when they don't fit between them. [1]
- **Detail rows** (`MetricRow`, used on Radio, pass details and many cards) — a value too wide for the row moves under its label at full size instead of shrinking to 60% (Radio's TCA was visibly smaller than AOS/LOS). [1]
- **Home live tiles** — four across only when every value fits at full size, else two by two (Range Rate no longer shrinks); "Below horizon" stays on one line. [1]
- **Passes list** — each row's duration and direction ("17m 34s", "N→W") were hidden, leaving only the icons; the label style is now explicit. Affected every iPhone in 1.1. [1]
- **FT4 decode filter** and the **favorites pass timeline** bar switch to two rows when they don't fit one. [1]
- Verified on the iPhone Duo simulator folded (466 pt) and unfolded (951 pt), including live fold/unfold relayout. The project already met the resizability requirements (generated launch screen, all iPad orientations, no `UIRequiresFullScreen`, SwiftUI lifecycle, no `UIScreen.main`/idiom/orientation checks). [1]

## Apple Watch app

- **iPhone side (done)** — `WatchSyncService` plans the next 12 passes from the same inputs as the Live Activity and sends them, each with a coarse az/el track (≤ 41 samples), as the WatchConnectivity application context. It replans when the satellites, site or elements change, when the first pass sets, or every 30 minutes; answers a refresh request from an open watch app; does nothing without a paired watch that has the app; clears the watch on factory reset. Tests: `WatchPayloadTests` (interpolation, azimuth wrap through north, JSON round-trip, real SGP4 plan under 40 KB). [1]
- **Watch app** — target `OrbitDeckWatch Watch App` (bundle `com.prstoetzer.OrbitDeckIOS.watchkitapp`, display name OrbitDeck, watchOS 10+, embedded in the iPhone app). Pass list with live countdowns; pass detail with the AOS/LOS countdown first, then the sky plot with the live azimuth/elevation interpolated from the iPhone's track, then AOS/max/LOS facts. Works offline from the last received copy. DEBUG-only sample previews for the list and an in-progress pass. [1]
- **Watch app responsiveness** (first device test: sluggish, taps opening the wrong pass or popping back): the pass list no longer redraws every second. Countdowns are system timer text (`Text(timerInterval:)`), and the list only rebuilds at the next AOS/LOS (`TimelineView(.explicit)`), so a pass moves from "AOS in" to "LOS in" and drops off when it sets. The detail screen redraws once a second only during the pass (once a minute in Always On), the sky plot is a single `Canvas`, clock formatters are cached, and the navigation destination sits outside the redrawn views so taps no longer land on the wrong row or pop back. The watch skips identical or older payloads instead of redrawing them, asks the iPhone at most once a minute when opened (the Refresh button always asks), and clears the spinner after 15 s if the iPhone never answers. [1]
- **Watch app idle CPU (fix)** — the watch app kept the main thread ~90% busy whenever it was open (measured with Time Profiler on a real watch and reproduced in the simulator), which made it sluggish and drained the battery. Cause: on watchOS a `List` re-measures its rows on every frame while any row holds self-updating timer text (`Text(timerInterval:)`, `.timer` style or the `.timer` format style all do it). The pass list is now a `ScrollView` of rounded row cards, which idles at ~2% with the same live countdowns. The list's AOS/LOS redraw schedule is also built from the payload only, not from `Date.now` in the view body. [1]
- **Watch sky plot** — more detail: 30°/60° elevation rings with labels, cross-hairs, N/E/S/W and 30° azimuth ticks, the track already flown solid and the rest dashed, AOS (green), max elevation and LOS (red) markers, and a haloed satellite dot with a pointer line from the zenith. The plot is square and fills the screen width. [1]
- **Watch pass screen fits one screen** — during a pass the detail no longer scrolls: the LOS countdown sits in the navigation bar, the sky plot fills the screen, and a row under it shows live azimuth, elevation and max elevation. Nothing is drawn over the plot; its ring labels move to the diagonal farthest from the track. Before AOS and after LOS it's the scrolling AOS/max/LOS list as before. [1]
- **iPhone side of the link** — the WatchConnectivity session starts at app launch instead of after the catalog loads, so a watch request on a cold launch gets an answer. Syncs are serialized so a request and a scheduled replan can't plan twice at once. [1]
- **`-odWatchSamplePasses`** (DEBUG launch argument for the watch app) — shows five sample passes, one in progress, for simulator testing and screenshots without a phone link. The watch simulator's WatchConnectivity daemon is unreliable. [1]

## OscarWatch-Tracker parity (behavioral reference only; no GPL code used)

- **Tune the passband on the radio's dial without a fight** — Follow radio tuning is now on by default (configs saved before 1.2 are switched on once; turning it off afterward sticks). Protections: any dial move past the radio's read-back rounding (15 Hz SSB/CW, 250 Hz FM, 2.6 kHz FM on the TH-D7x) is folded in as the operator's (it was 30 Hz / the 300 Hz FM deadband, so slow turns were overwritten); a read within 350 ms of OrbitDeck's own write, or a late echo of the pre-write frequency within 1 s, is never taken as a dial move; a missed or off-band poll holds the followed leg for up to 3 updates instead of writing over it; Doppler stays off the followed leg until a read shows the dial still. Tests: `DialFollowGuardTests`. [1]
- **Doppler parity check** — the formulas, strategies (Full, downlink/uplink only, RX isofrequency, Hold), TCA lead taper, receding-leg assist, below-horizon behavior and FT4 slot gating already matched OscarWatch-Tracker. Two fixes: the adaptive deadband now follows the faster driven leg (on U/v FM birds such as AO-91 the 435 MHz uplink slews ~3× the downlink and was left on the coarse 300 Hz deadband near TCA), and when one leg is written the other goes out too once it has drifted 10 Hz, so both legs sit on the same point of the Doppler curve (not on the FT-847 transmit-only uplink or VFO-swap split rigs). Tests: `DopplerWriteGateTests`. [1]
- **CW keying over CAT** — Icom CI-V `17` (30-char frames, `17 FF` stop, speed `14 0C`), Kenwood `KY`/`KS` with buffer polling, FlexRadio CWX. New `PTTOwner.cw` lease (FT4/packet/voice refused while sending; stopped by max key time, Stop all, disconnect, background). Uplink Doppler held while text is on the air; same-VFO downlink held too. F1–F12 macros with `{MYCALL} {CALL} {GRID} {RST} {SAT} {SAVEQSO}`, live keyboard, WPM pushed on connect/change only. MCW audio fallback for radios without a CAT keyer. **CW uplink** toggle (linear transponders) with a pitch offset so your signal returns as a tone. Tests: `CWKeyerTests`. [1]
- **RX isofrequency Doppler ("ISO")** — opt-in (Settings → Rig Control → Tuning). RX parked, uplink set so your return lands on the parked RX all pass (non-inverting and inverting); only on linear SSB/CW rows, otherwise runs as Uplink only. Saved ISO choice survives turning the option off. Tests: `IsoDopplerAndEMETests`. [1]
- **Moon (EME)** — "Moon (EME)" card on Radio: Track Moon (optionally the rotator too), own-echo or fixed-RX Doppler from the topocentric range rate, live az/el, Doppler and path loss. Next Passes: optional Moon rise/set rows (in-progress windows, short windows, detail sheet), kept out of alarms, hams.at, Live Activity and the watch. Ground track: Moon marker and visibility ring. Tests: `MoonWindowTests`. [1]
- **FlexRadio SmartSDR CAT** — FLEX-6300…8600M and Aurora AU-510/520 over TCP 4992: slice planning (adopt or create), antennas, full duplex for cross-band, `slice tune` Doppler with status read-back (follow-dial/ISO), `xmit` PTT, CWX, CTCSS. Discovery listener is built but iOS needs the multicast entitlement to receive the broadcast, so **enter the radio's IP**. No DAX audio. Tests: `FlexRadioTests` (incl. a fake radio on localhost). [1]
- **Rotators** — North end-stop guard for 0–360° rotators (no short-way moves across North, hysteresis near North, park sent once) and seam handling for ±180°/450°; GS-232 command gap (0–1000 ms, default 150) with latest-target coalescing; Hy-Gain DCU-1 and Green Heron RT-21 (azimuth); SPID MD-01/02 over TCP (port 23) with opt-in below-horizon park; AntRunner (GRBL over BLE serial). `docs/rotator.html` updated. Tests: `RotatorParityTests`. [1]
- **Log** — ADIF `SAT_MODE` (e.g. "U/V", derived from the uplink/downlink bands, overridable); POTA/SOTA/WWFF references (own and theirs, default "my reference", ADIF in/out, shown with "Show award references"); LoTW SAT_NAME map extended (QMR-KWT-2 → RS95S, HADES → SO-121/124/125, Tevel, Fox, GreenCube…). Tests: `LogFT4ExtrasTests`. [1]
- **FT4** — optional "Sound when someone calls me" (rate-limited; haptic only when the phone's audio could reach the radio); "Mark worked stations" (Off / Any satellite / This satellite) from a cached log index; optional TX audio delay after PTT. [1]
- **Satellite notices** — SatNOGS transmitter/satellite status (inactive, dead, re-entered, future), AMSAT "no Heard reports" hint, and your own notes per satellite; badges in lists, banners on Radio and pass detail. Per-satellite packet TXD and FT4 TX audio delay overrides. Tests: `SatelliteNoticeTests`. [1]
- **9600 G3RUH packet** — four equalized receive branches (flat, two high-frequency lifts, low-frequency restore) for data ports that roll off or are AC-coupled; stricter Auto 9600 selection; hints that 9600 needs the radio's data port and a USB/Icom network audio path. Tests: `G3RUHRobustnessTests`. [1]
- **SSDV picture receive** — from 1200/9600 packet frames (with or without sync byte), CRC-32 and RS(255,223) repair, partial pictures with gray gaps, autosave to the SSTV gallery; toggle on the Packet card, auto-listen for SSDV satellites. Written from the public format description. Tests: `SSDVTests`. [1]
- **Audio Explorer** — tap a recording in Log: zoomable waveform and spectrogram (cached beside the clip), playback with skips, UTC at the playhead, AOS/TCA/LOS markers and your own markers. Tests: `AudioExplorerTests`. [1]
- **Fix** — the iPhone could hang on launch (white screen) when two watch syncs overlapped; the waiting sync spun on the main actor. [1]

## Known issues / follow-ups

- iPhone Duo unfolded: Auto Switching opened from the sidebar starts scrolled, hiding its title and Edit button until pulled down.
- Settings doesn't keep its scroll position across a fold/unfold.
- CAT sheet (folded): "Follow selection while connected" and "Follow radio tuning (One / True Rule)" wrap inside a narrow label.
- Watch: the template test targets (`OrbitDeckWatch Watch AppTests`, `…UITests`) only hold Xcode's placeholder tests — fill or delete them in Xcode. Payload logic is covered by `WatchPayloadTests` in the iPhone tests.
- Watch: complication / Smart Stack widget for the next pass; opening the watch app from the Live Activity (`WKSupportsLiveActivityLaunchAttributeTypes`).
- Website: new screenshots (watch, iPhone Duo, CW keyer, Moon card).
- Hardware/on-air verification needed for all new radio, rotator, modem and SSDV paths (none tested on real equipment yet).
- FlexRadio discovery needs the `com.apple.developer.networking.multicast` entitlement (request from Apple) — manual IP until then.
