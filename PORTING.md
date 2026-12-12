# Porting notes: FastRoute for macOS

This tree is the macOS build of FastRoute. The Windows original is at
`/Users/bryn/git/FastRoute` (read-only reference: never edit it). Its
`README.md` is the specification: every feature it describes must exist here,
behaving the same way, unless a section below says how macOS differs.

## Ground rules

* **Objective-C++ and AppKit.** No SwiftUI, no Swift, no nibs/storyboards. Every
  window is built in code.
* **Accessibility comes first.** FastRoute is built for screen reader users. Use
  standard AppKit controls, label every control (`accessibilityLabel`), keep
  tab/VoiceOver order equal to reading order, and make every action reachable
  from the keyboard and from a menu. Use the toolkit in `src/ui/controls.h`
  (FRDialog, FRSlider, FRList, FRReadout) for every dialog.
* **Keep the shared core shared.** `model.*`, `json.*`, `audio/engine.cpp`, the
  effects and the net codecs are the Windows code with minimal changes. Do not
  restyle or rewrite them; change only what macOS needs, and comment why.
* **Comments in the house style**: explain *why*, in full sentences, as the
  Windows sources do. Read a Windows file before writing its macOS counterpart
  and keep its reasoning where it still applies.
* **Strings**: the core speaks `std::wstring` (UTF-32 on macOS). Convert with
  `Utf8()`/`Wide()` (platform.h) and `NS()`/`WS()` (ui/app.h) at the edges.
  `FormatW` accepts the MSVC dialect: `%s` is a wide string, `%hs` a narrow one.
* **Paths** use `/`. `WFopen(path, "rb")` replaces `_wfopen_s`.
  `GetTickCount64()`, `SleepMs()`, `Beep()` exist in `platform/platform.h`.
* **Threads**: the audio callback must never block, allocate, lock a contended
  mutex, or call Objective-C. The Windows code's rules about which thread does
  what carry over unchanged.

## Layout

| Area | Files | Windows source it replaces |
|------|-------|----------------------------|
| platform | `src/platform/platform.{h,mm}`, `tone.mm` | windows.h conveniences, `Beep()` |
| coreaudio | `src/audio/devices.mm`, `capture.mm`, `interface.mm` | `devices.cpp`, `capture.cpp`, `asiodev.cpp`, `asioio.cpp` |
| taps | `src/audio/taps.mm`, `foreground.mm` | process loopback in `capture.cpp`/`devices.cpp`, `foreground.cpp` |
| media | `src/audio/stream.mm`, `recorder.cpp`, `encoders.mm`, `oggout.cpp` | `stream.cpp`, `recorder.cpp`, `oggout.cpp` |
| net | `src/audio/net.cpp`, `src/updater.cpp` | `net.cpp`, `updater.cpp` |
| plugins | `src/plugins/clap_host.mm`, `vst3_host.mm`, `scan.cpp` | the same names |
| ui | `src/ui/*.mm` (see `src/ui/app.h` for who implements what) | `ui_*.cpp`, `tray.cpp`, `main.cpp`, `scheduler.cpp` |

While an area is listed in `FASTROUTE_PENDING` (top-level `CMakeLists.txt`),
its stub `src/stubs/<area>_stub.mm` is built instead of its real files. When an
area's real files compile, remove it from `FASTROUTE_PENDING` and delete its
stub. `FASTROUTE_ALLOW_UNRESOLVED` lets the app and the harnesses link with
symbols from unfinished areas left unresolved; it is switched off at the end.

## Building

    cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug -DCMAKE_OSX_ARCHITECTURES=arm64
    ninja -C build
    ctest --test-dir build --output-on-failure

The app is `build/FastRoute.app`. Offline harnesses live in `tests/` (see
`tests/harness.h`); add one per area with `fr_test(name file.cpp)` in
`tests/CMakeLists.txt`. Harnesses must not open audio devices, make sound,
create windows, or touch the user's `sessions.json`.

## How macOS differs, decided

* **Endpoint ids** are Core Audio device UIDs (`kAudioDevicePropertyDeviceUID`).
* **Application and System Audio blocks** use Core Audio process taps
  (`CATapDescription`, `AudioHardwareCreateProcessTap`, macOS 14.2+), read
  through a private aggregate device. FastRoute always excludes its own process
  from a tap, so a session can never capture its own output, and the Windows
  "capture a device and play back to it" refusal is gone.
* **Process names**: an Application block names programs by executable file
  name (`Google Chrome`, `Discord`, `Safari`), case-insensitively - the macOS
  form of `chrome.exe`. A program's "tree" is its descendants by parent pid
  plus the processes it is *responsible* for (WebKit/Chromium XPC helpers are
  launched by launchd, so the parent chain alone misses them).
* **ASIO blocks** keep their type ids (`input.asio`, `output.asio`) so documents
  carry across, and become **Audio Interface Input/Output**: a Core Audio
  device by UID, a channel pair, and the device's own buffer size and rate (what
  ASIO's control panel held). Input and output on one device share one IOProc.
* **Hotkeys** are stored as Windows virtual-key codes with HK_* modifiers, as
  the Windows build writes them. HK_CTRL is Control, HK_ALT is Option, HK_WIN is
  Command. Global keys are Carbon `RegisterEventHotKey`; window keys are a local
  NSEvent monitor. The default show/hide key is Shift+Option+Command+R, because
  Control+Option belongs to VoiceOver.
* **Menu shortcuts** follow the Mac: Ctrl+N becomes Command-N and so on. Hide to
  the menu bar is Command-H (the Mac's own Hide, repurposed). Settings is
  Command-comma. Apply in a dialog is Command-Shift-A.
* **The tray** is an `NSStatusItem`, present only while hidden, as on Windows.
* **Settings** live in `~/Library/Application Support/FastRoute`, or beside
  `FastRoute.app` if a `sessions.json` is already there (portable mode).
* **Recording formats**: WAV and FLAC (libFLAC) written directly, MP3 by LAME,
  AAC (M4A) by AudioToolbox, Ogg Vorbis and Opus by the Xiph libraries.
* **Streams**: HTTP by libcurl; Ogg Vorbis/Opus by vorbisfile/opusfile; MP3,
  AAC, FLAC and the rest by AudioToolbox (AudioFileStream + AudioConverter).
* **Updates** replace the `.app` bundle from a release zip, with a shell script
  that waits for the process to exit, exactly as the Windows batch file does.
