#pragma once
#include <string>
#include <vector>
#include "platform/platform.h"

// printf for wide strings, with the Windows reading of %s.
//
// The shared code was written for MSVC, where %s in a wide format takes a wide
// string. C99 - and so macOS - says %s takes a narrow one, and %ls the wide.
// Every call site in the core passes wide strings to %s, so this rewrites the
// format on the way through: a bare %s or %c becomes %ls or %lc. A call that
// really means a narrow string says %hs, which MSVC also reads that way.
std::wstring FormatW(const wchar_t* fmt, ...);

// ---------------------------------------------------------------------------
// Where the document lives
//
// The Windows build keeps sessions.json beside the executable, always, so the
// whole folder can be carried on a memory stick. A macOS application is a
// bundle that may be translocated, signed and read-only, so the default here is
// ~/Library/Application Support/FastRoute - but the portable arrangement is
// kept: if there is a sessions.json beside FastRoute.app, that is the one used,
// and the whole folder travels as it does on Windows.
// ---------------------------------------------------------------------------
std::wstring AppDataDir();   // ~/Library/Application Support/FastRoute, created on demand
std::wstring ExeDir();       // the folder FastRoute.app is in
std::wstring ConfigDir();    // where sessions.json is kept
bool         PortableMode(); // true when ConfigDir() is beside the app

// Every error the application reports also lands here, so there is one place
// to go back to after a dialog has been dismissed. Help > Error Log shows it.
struct LogEntry
{
    std::wstring when;   // local time, "14:03:22"
    std::wstring text;
};
void LogError(const std::wstring& msg);
std::vector<LogEntry> ErrorLogEntries();
void ClearErrorLog();

// Shows a message on screen, and for ErrorBox records it in the log as well.
// Safe from any thread: the box is put up on the main thread. `owner` is the
// window it belongs to, or null. Implemented by the UI layer; the test
// harnesses provide their own that print instead.
void ErrorBox(WindowHandle owner, const std::wstring& msg);
void InfoBox(WindowHandle owner, const std::wstring& msg);

std::wstring Trim(const std::wstring& s);
bool IEquals(const std::wstring& a, const std::wstring& b);

// True only for a folder that is there now. A path on a drive that is not
// plugged in is not an error in itself, so callers warn rather than refuse.
bool DirectoryExists(const std::wstring& path);

// Where a Recorder block with this folder setting actually writes. Blank means
// ~/Music/FastRoute. A relative folder is taken relative to the folder the
// document is kept in - beside the app in portable mode - because a macOS
// application started from the Finder has / as its working directory, and
// "Recordings" meaning "/Recordings" is nobody's intention. The folder is only
// worked out here, never created.
std::wstring ResolveRecordFolder(const std::wstring& folder);

// "1:02:03", or "4:07" under an hour.
std::wstring DurationText(int seconds);
// "1.4 MB", "812 KB".
std::wstring SizeText(unsigned long long bytes);

// An OSStatus as something a person can read: "'!dev' (1852797029)" plus a
// description where Core Audio has one to give.
std::wstring OSStatusText(int status);
