# FastRoute for Mac

Per-session audio routing for macOS, with a plain AppKit interface built for
VoiceOver and the keyboard.

This is the macOS build of [FastRoute](https://github.com/masonasons/FastRoute).
It has every feature of the Windows build, and the two read and write the same
documents: a session exported on one imports on the other, hotkeys included.

A **session** is a pipeline of **blocks**. You build it from the blocks library,
reorder it, and run it. Every window is made of standard AppKit controls, every
control is labelled, every slider says what it is set to ("250 Hz", "hard
left", "-6 dB") rather than where its thumb is, and every command is on the
menu bar and on a key.

## Licence

GPL version 3. See [LICENSE](LICENSE). The Windows build is GPLv3 because of the
ASIO SDK; this build does not use ASIO but keeps the licence, since most of its
code is shared with that one. Everything it links is GPL-compatible: see
`docs/Third-party notices.txt`.

## Requirements

macOS 14.2 or later. Application and System Audio capture use Core Audio
process taps, which arrived in 14.2. The build is universal (Apple silicon and
Intel).

## Building

Xcode (or the Command Line Tools), CMake 3.20 or later and Ninja.

    cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release
    ninja -C build
    ctest --test-dir build --output-on-failure

The application is `build/FastRoute.app`, signed ad hoc with the hardened
runtime. Pass `-DFASTROUTE_SIGN_IDENTITY="Developer ID Application: ..."` to sign
it for distribution (with a secure timestamp). `./dist.sh` builds and zips the
app with the documentation into `dist/`.

### Releases

Every push to `main` builds the universal app on GitHub, runs the tests, signs
it with the Developer ID, notarises it with Apple, staples the ticket, checks it
with Gatekeeper, and replaces the `latest` release with
`FastRoute-macOS.zip` - which is what the in-app updater downloads. The
workflow is `.github/workflows/build.yml`. It needs these repository secrets:

| Secret | What |
|--------|------|
| `MACOS_CERT_P12_B64` | the Developer ID Application certificate and its private key, exported as .p12, base64 |
| `MACOS_CERT_PASSWORD` | that .p12's password |
| `MACOS_SIGN_IDENTITY` | optional: the identity's full name; found in the .p12 if not set |
| `ASC_KEY_P8_B64` | an App Store Connect API key (.p8), base64, for notarytool |
| `ASC_KEY_ID`, `ASC_ISSUER_ID` | that key's id and its issuer id |

Without them a push still builds and tests, but nothing is published: an
unsigned build never reaches the updater.

Dependencies are fetched at configure time and pinned, exactly as in the
Windows build, plus LAME for MP3 recording (macOS decodes MP3 but has never
shipped an encoder).

## Permissions

macOS asks once for each of these, the first time a session needs it. The
answers can be changed in System Settings, Privacy & Security.

| What | Asked when | For |
|------|------------|-----|
| Microphone | a session first opens an input device or audio interface input | Input Device, Audio Interface Input |
| Screen & System Audio Recording (system audio only) | a session first captures an application or the system | Application, System Audio |
| Local Network | a Net Send or Net Receive block first runs | the network blocks, discovery |

## Blocks

The same blocks as the Windows build, with the same parameters. See the
Windows README for the full table and for how each effect behaves: the effects,
the recorder, the network blocks and the engine are the same code.

What differs is how the platform-specific ones are done:

* **Application** captures one or more programs by their executable's name -
  `Safari`, `Google Chrome`, `Discord` - the way the Windows build names
  `chrome.exe`. A program is captured with everything it started *and* the
  helper processes it is responsible for: Safari and every Chromium or Electron
  application play their sound from helper processes that launchd starts, not
  the application, so following the parent chain alone would capture silence.
  The "whatever is in front" modes follow NSWorkspace and ignore the Dock,
  Spotlight, Notification Centre, Control Centre and FastRoute itself.
* **System Audio** captures everything playing on an output device, leaving out
  the applications you name - and always FastRoute itself. Because a Core Audio
  tap is told which processes to leave out, it is one capture whether or not
  anything is excluded, an application joins or leaves the exclusions as it
  starts and stops, and a session can capture a device and play back to it
  without feeding back. (Windows has to refuse that.)
* **Audio Interface Input** and **Audio Interface Output** are the Windows
  build's ASIO blocks, under the same type ids so documents carry across. A
  Mac has no ASIO because Core Audio already is what ASIO provides: a block
  names a device, which two of its channels are left and right, and the
  device's buffer size and sample rate. An input and an output on one device
  share one I/O callback, so they are sample-locked. Audio MIDI Setup is a
  button away for the rest (clock source, aggregates).
* **External effects** are CLAP, VST3 *and Audio Units*. Audio Units need no
  scan: the system keeps a list of them, so every effect Audio Unit installed
  is in the blocks library from launch, and one installed or removed while
  FastRoute is open appears or goes by itself. CLAP and VST3 are looked for by
  **Scan** in Settings, in the folders listed there
  (`/Library/Audio/Plug-Ins/CLAP` and `VST3`, and the same under your home
  folder, by default), because finding them means loading each one.
* **Recorder** writes WAV and FLAC itself (libFLAC), MP3 with LAME, AAC in an
  M4A with AudioToolbox, and Ogg Vorbis and Opus with the Xiph libraries. All
  six are always available. The rate, depth and bitrate lists are what each
  encoder really accepts on this machine.
* **Stream URL** fetches with libcurl and decodes Ogg Vorbis and Opus with the
  Xiph libraries and everything else (MP3, AAC, FLAC, M4A) with AudioToolbox,
  choosing by the stream's first bytes.
* **Net Send / Net Receive** speak the same wire formats as Windows, byte for
  byte, so a Mac and a PC can send to each other, and both speak VBAN.

## Keyboard

The Windows keys, the Mac way: Ctrl becomes Command, Alt becomes Option, Enter
is Return.

### Sessions window

| Key | Action |
|-----|--------|
| Return | Open the selected session |
| Command-R | Run the selected session, or stop it |
| Command-N | New session |
| Command-E | Export the selected session |
| Command-I | Import a session |
| Command-H | Hide to the menu bar |
| Command-comma | Settings |
| Shift-Command-N | New scheduled event |
| Shift-Command-O | Open the session's recording folder |
| F2 | Rename |
| Delete | Delete |
| Command-Z | Undo deleting a session |
| Shift-Command-Z, Command-Y | Redo it |
| Shift-F10, VO-Shift-M | Context menu, including Run at Startup and Hotkey |
| Escape | Nothing - see **Quitting** |

### Session window

| Key | Action |
|-----|--------|
| Return (library) | Add the selected library block to the end of the session |
| Return (blocks) | Open the selected block's parameters window |
| Space | Switch the selected block on or off |
| Delete | Remove the selected block |
| Command-Up / Down | Move the selected block |
| Option-Up / Down | Raise or lower its volume by 5% |
| Command-X / C / V | Cut, copy, paste below |
| Shift-Command-V | Paste above |
| Command-Z, Shift-Command-Z | Undo and redo a removal |
| Command-R | Run or stop this session |
| Command-E | Export this session |
| Shift-Command-O | Open the recording folder |
| F2 | Name the block |
| Escape | Close the window |

### Parameters windows and sliders

Return on a block opens its parameters in a window of its own, beside the
session window. There is no OK, Apply or Cancel - this is a Mac application:
every change takes effect as you make it (heard at once in a running session)
and is saved; **Command-Z** undoes a change; **Escape** or **Command-W** closes
the window. The windows are not modal, so you can keep one open while you work
in the session window, and one block's window stays with that block however
the list is rearranged. Settings works the same way.

In the sliders, Up and Page Up raise, Down and Page Down lower, Home and End
go to the ends. VoiceOver's own increment and decrement do the same. Every
slider reads its value in the words beside it.

Questions that create or confirm something - a new session's name, a hotkey,
a scheduled event - are sheets with their buttons named for what they do.

## Hiding to the menu bar

**Command-H** puts FastRoute in the menu bar: every window goes, the Dock icon
goes, and sessions keep running. The menu bar item says how many are running
and offers Show, Settings and Quit. **Shift-Option-Command-R** brings it back
and hides it again, from anywhere. That is not the Windows default of Ctrl+Alt+R,
because Control-Option is VoiceOver's own modifier; change it in Settings.
Launching FastRoute again also brings back the copy already running - there is
only ever one.

## Hotkeys

Stored exactly as the Windows build stores them, so documents carry across;
Control, Option, Shift and Command are the modifiers. Global keys are
registered with the system and work from any application; window keys only
while a FastRoute window is in front. Media keys cannot be global hotkeys on
macOS, and saying so is what the error log does if you try.

## Starting sessions when FastRoute opens

Two per-session choices, on the Session menu and the context menus:

* **Run at Startup** starts the session every time FastRoute opens.
* **Resume at Startup If It Was Running** starts it only if it was running when
  FastRoute last quit - or crashed, or the Mac lost power, since whether it is
  running is saved the moment it starts or is stopped. For a session that is on
  some days and off others: quitting with it running brings it back, stopping
  it first does not.

A session that cannot start at launch says why in the error log rather than in
a box. An exported session never carries "it was running" with it.

## Latency

Every device FastRoute opens is asked for a cycle of about 5 ms (256 frames at
48 kHz) rather than Core Audio's usual 512 frames; the Audio Interface blocks
keep whatever buffer size you set on them. Between an input and an output on
different clocks sits an 8 ms cushion, which grows by itself - once, up to
30 ms - only if a device turns out to need more, and the slow drift between two
crystals is corrected continuously so the cushion stays where it was put. The
session window's status line shows the live figure.

## When a device goes away

Unplugging something a running session uses does not stop the session. The
block that uses it goes silent, the error log says so once, and the session
window has a line saying the device is not connected and the session is
waiting for it. Plug it back in and it is opened again by itself, at whatever
rate it now runs at, starting from a small cushion rather than from whatever
was queued when it went - so it comes back with no extra delay. The log and
the session window say it is back. Nothing is said for every attempt in
between.

* **The output that clocks the session** (the first output block) is the one
  every other block keeps time by, so while it is away FastRoute keeps the
  time itself: recorders go on recording, network sends go on sending and the
  other outputs go on playing. When it comes back it is the clock again. If it
  comes back at a different sample rate, it is converted rather than played
  at the wrong speed, and the session carries on at the rate it started at.
* **An Audio Interface Input and Output** on the same interface go and come
  back together, since they are one device. These blocks never convert, so an
  interface plugged back in is asked for the session's rate, as starting the
  session asked it; one whose rate somebody changes in Audio MIDI Setup while
  the session runs is left alone, and waits, saying why, until the rate is
  put back.
* **A block on System default** follows the default as it changes - including
  when the default is unplugged and the Mac picks another - and only says
  anything if there is no device left at all.
* **A USB device in a different port** often has a different ID, because many
  devices' IDs include where they are plugged in. When the ID a block was set
  to is not there, the device is looked for by the name the block saved with
  it, which a different port does not change. If two connected devices have
  that name (two identical headsets), the same one is chosen every time, and
  the log says which. The block itself is not changed: when the device is back
  in its old port, the block uses it by its ID again.
* **A device that is not there when a session starts** - a USB interface still
  waking up at login, a headset not yet connected - does not stop the session
  starting. The block waits for it, and the session window says that no
  device of that name is connected. If the clock output is the one missing,
  the session runs at the rate that device last ran at, or 48 kHz.
* **Changes to a device that stays connected** - its sample rate set in Audio
  MIDI Setup, an aggregate edited, a Bluetooth headset switching between music
  and calls, which changes both its rate and its channels - reopen it with the
  new settings, without a word.
* **After sleep**, or when Core Audio itself restarts, every device is checked
  and anything that is not running again is restarted. A device that stays
  connected but stops being called - another application taking it for its
  exclusive use, a driver hiccup - is noticed within a few seconds and
  restarted, logged once, and then tried less and less often if that does not
  help.
* **Application and System Audio blocks** rebuild their capture by themselves
  when the device they follow goes, comes back, changes rate or changes
  default.

A parameters window's device list follows the devices as they come and go.
A device the block is set to that is not connected stays in the list, chosen,
as "(not connected)", so nothing changes the block behind your back.

## Quitting

Command-Q, closing the main window, or Quit on the menu bar item. Escape does
not close the main window. Quitting while sessions run asks first, names
them, and closes any recording properly either way.

## Where settings live

`~/Library/Application Support/FastRoute/sessions.json`. To carry FastRoute
about, put a `sessions.json` beside `FastRoute.app`: from then on everything is
kept there, the way the Windows build keeps it beside the exe. A relative
recording folder is taken relative to wherever the document is kept.

## Updating itself

**Check for Updates** in the FastRoute menu, and how often to check by itself
in Settings - off by default. The build workflow publishes
`FastRoute-macOS.zip` to the `latest` release of this repository; an update
replaces `FastRoute.app` in place once FastRoute has quit, keeps your settings,
and starts the new copy. FastRoute has to be somewhere it can write to
(`/Applications` normally is), and not running straight out of a downloaded zip.

## Layout of the source

See [PORTING.md](PORTING.md). In short: `src/model.*`, `src/json.*` and the
effects, engine and network codecs under `src/audio/` are the Windows code;
`src/platform/` stands in for `windows.h`; the `.mm` files under `src/audio/`
and `src/plugins/` are the Core Audio, process tap, AudioToolbox and plugin
hosting layers; `src/ui/` is the AppKit interface. `tests/` has the offline
harnesses, which open no device and no window.
