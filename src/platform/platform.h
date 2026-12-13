#pragma once
// ---------------------------------------------------------------------------
// What the Windows build got from windows.h, said once for macOS.
//
// The core of FastRoute - the document, the engine graph, every effect, the
// network codecs - was written against a handful of Win32 conveniences and
// nothing else. Rather than rewrite each call site, the few that matter are
// given here under names that say what they do, and the shared code calls
// those. Everything in this header is plain C++ so that the core stays free of
// Objective-C; the implementations that need Cocoa are in platform.mm.
//
// Strings stay std::wstring throughout the core, exactly as on Windows: it is
// what the document model and every summary function already speak. On macOS
// wchar_t is UTF-32, so a wstring holds any character whole; it is converted
// to UTF-8 only at the edges - file names, sockets, and Cocoa.
// ---------------------------------------------------------------------------
#include <string>
#include <cstdio>
#include <cstdint>

// A window handle, as far as the core is concerned: an NSWindow* (or NSView*
// where a plugin editor wants a parent) carried opaquely. The core never looks
// inside one; it only hands it back to the UI layer.
using WindowHandle = void*;

// Milliseconds since some fixed point, monotonic. Stands in for GetTickCount64:
// a tick count rather than a wall clock, so a running time cannot go backwards
// when the clock is put right.
unsigned long long GetTickCount64();

void SleepMs(unsigned ms);

// UTF-8 <-> wide. Invalid input is replaced rather than refused: a file name
// with one bad byte in it is still a file somebody wants to see listed.
std::string  Utf8(const std::wstring& s);
std::wstring Wide(const std::string& s);
std::wstring Wide(const char* s);

// fopen with a wide path. Binary unless the mode says otherwise; text is
// always UTF-8 on macOS, so there is no ccs= to ask for.
FILE* WFopen(const std::wstring& path, const char* mode);

// File system helpers the Windows build got from the shell.
bool  FileExists(const std::wstring& path);
bool  MakeDirs(const std::wstring& path);         // mkdir -p; true if it exists after
bool  ReplaceFile(const std::wstring& from, const std::wstring& to);  // atomic rename
unsigned long long FileSize(const std::wstring& path);
std::wstring TempDir();                           // with a trailing slash
std::wstring HomeDir();
std::wstring MusicDir();                          // ~/Music
// The .app bundle's own path ("/Applications/FastRoute.app"), or the
// executable's folder when not running from a bundle (the test harnesses).
std::wstring BundlePath();
// Reveals a folder (or a file within it) in the Finder.
void RevealInFinder(const std::wstring& path);
// Opens a URL with the default handler.
void OpenUrl(const std::wstring& url);

// The process's own id, and whether `pid` is still running.
unsigned long SelfPid();
bool ProcessAlive(unsigned long pid);

// The computer's name as other machines see it, for the net blocks' announce.
std::wstring ComputerName();

// "macOS 15.2 (24C101)", for messages that have to explain a shortfall.
std::wstring MacOSVersionText();
// True when the running macOS is at least major.minor.
bool MacOSAtLeast(int major, int minor);

// ---------------------------------------------------------------------------
// Tones
//
// The Windows build answers a hotkey with Beep(800, 50) or Beep(400, 50), and
// the clipping monitor beeps with Beep(1200, 120). Beep() played a sine on the
// default output device and blocked for its length. This does the same: a
// short sine, rendered on the default output device by a player of its own -
// never into a session's bus, so nobody downstream hears it.
//
// PlayTone blocks for the tone's length, as Beep did; it is for threads that
// exist to beep. PlayToneAsync returns at once and is what the UI uses.
// ---------------------------------------------------------------------------
void PlayTone(int hz, int ms);
void PlayToneAsync(int hz, int ms);

// Beep(hz, ms) as the shared code calls it.
inline void Beep(int hz, int ms) { PlayTone(hz, ms); }

// Case-insensitive comparison of two wide strings, for exe names and the like.
int WCaseCompare(const std::wstring& a, const std::wstring& b);
std::wstring WLower(const std::wstring& s);

// Orders two names the way the user's locale sorts them, ignoring case:
// "Ausgabe" sorts where a reader expects it to and not where its code points
// fall. CompareStringW on Windows; CFStringCompare with the current locale here.
int LocaleCompare(const std::wstring& a, const std::wstring& b);

// Runs `fn` on the main thread, soon, without waiting for it - and, unlike
// dispatch_async to the main queue, also while a modal dialog is up. The main
// queue is only drained when the run loop is in its default mode; a modal
// dialog runs it in the modal panel mode, so work posted to the queue waits
// for the dialog to close - a progress bar that never moves, a scan result
// that arrives after Settings has gone. This posts in the common modes, which
// include the modal one. Safe from any thread.
#include <functional>
void PostToMain(std::function<void()> fn);
