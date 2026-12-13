#pragma once
#include "platform/platform.h"
#include <functional>
#include <string>

// ---------------------------------------------------------------------------
// Updating itself
//
// The continuous build replaces one release, tagged "latest", on every push,
// and this looks at that release and puts it in place of the copy that is
// running. The Mac build publishes to a repository of its own, so the two
// platforms' releases never get in each other's way; updater.cpp names it, the
// tag and the zip, once each.
//
// On Windows FastRoute is a folder with the exe in it, unpacked over itself.
// Here it is FastRoute.app, and the whole bundle is replaced: the zip holds
// FastRoute.app and the documentation and nothing else.
//
// Settings are left alone by that, because they are not in the bundle: they
// live in ~/Library/Application Support/FastRoute, or beside the bundle in
// portable mode, and neither is touched.
//
// Every call that talks to the network blocks, and none of them may be made
// from the UI thread. ShowCheckForUpdates (app.h) is the UI thread's entry
// point and starts its own.
// ---------------------------------------------------------------------------

struct UpdateInfo
{
    bool available = false;
    std::wstring version;      // what the release says it is
    std::wstring commit;       // and which commit it was built from
    std::wstring zipUrl;
    unsigned long long zipBytes = 0;   // the size the release gives, 0 unknown
    std::wstring notes;
    std::wstring error;        // empty unless the check itself failed
};

// What the server has. Blocking; call from a background thread.
UpdateInfo CheckForUpdates();

// Fetches it to a temporary file. The callback is given bytes so far and the
// total, which is zero when the server did not say, and returns false to give
// up. `expectBytes` is the size the release advertised, when known: a file of
// any other size, or one that does not begin "PK" the way every zip does, is
// thrown away rather than kept - a proxy's error page saved as the update is
// otherwise discovered only when it fails to unpack. Blocking.
using UpdateProgressFn = std::function<bool(unsigned long long, unsigned long long)>;
bool DownloadUpdate(const std::wstring& url, UpdateProgressFn progress,
                    std::wstring* err, unsigned long long expectBytes = 0);

// Where the download is kept between being fetched and being installed, and
// after an install that held off.
std::wstring UpdateZipPath();
bool UpdateDownloaded();

// Puts the downloaded update in place of this copy and restarts it.
// Implemented in ui/updater_ui.mm, because it asks the question about running
// sessions and quits the application; main thread only.
//
// `mayAsk` is whether a question may be put on screen: true for an update
// somebody asked for, false for one installing itself quietly. Either way
// nothing is changed until it is settled that FastRoute can actually exit,
// because the script that replaces the bundle cannot be called back once it
// has started.
//
// False when it held off. The download is kept, so the next attempt has
// nothing to fetch again.
bool ApplyUpdate(bool mayAsk);

// The parts of that which do not need a window, in the order ApplyUpdate uses
// them.
//
// Whether the bundle can be replaced at all: its folder has to be writable,
// which /Applications is for an administrator and is not for a standard
// account, and is not for a copy macOS is running translocated out of
// Downloads. Asked before anything else so that nobody agrees to stop their
// sessions for an update that cannot go in.
bool CanReplaceBundle(std::wstring* err);
// Unpacks the download into a temporary folder, checks that it holds
// FastRoute.app, writes the script and starts it, detached, waiting for this
// process to go. After this returns true the application must quit.
bool LaunchUpdateScript(std::wstring* err);

// The script that does it, as text: a /bin/sh script that waits for process
// `pid` to go, moves the bundle at `app` aside, moves `tmp`/FastRoute.app into
// its place (putting the old one back if that fails), removes the old one,
// refreshes a docs folder beside the bundle if there is one, clears the
// quarantine flag, deletes the download and the unpacked folder, starts `app`
// again with `openCmd` and deletes itself. If the process has not gone after
// `waitSeconds` it gives up having changed nothing, keeping the download.
//
// Separated from ApplyUpdate because this is the part that cannot be tried
// out any other way. ApplyUpdate replaces the running program, so there is no
// watching it work; the script is a string, and a string can be read, and
// pointed somewhere harmless and actually run. `openCmd` and `waitSeconds`
// exist for exactly that: a harness relaunches nothing and waits seconds.
std::wstring UpdateScriptFor(unsigned long pid, const std::wstring& app,
                             const std::wstring& zip, const std::wstring& tmp,
                             const std::wstring& openCmd = L"/usr/bin/open",
                             int waitSeconds = 120);

// ShowCheckForUpdates, StartUpdateChecks, StopUpdateChecks and
// CheckForUpdatesOnStartup are the UI's, and are declared in ui/app.h.

// The two decisions, exposed so they can be checked without a network.
//
// ReleaseField pulls "**Version:** 0.6" and "**Commit:** abc" out of a release
// body, in the shapes the build workflow writes them. CompareVersions orders
// two version strings the way a person reads them, so 0.10 is newer than 0.6
// rather than older as a plain string comparison would have it. Negative when
// the first is older, zero when they match, positive when it is newer.
std::wstring ReleaseField(const std::wstring& body, const wchar_t* label);
int CompareVersions(const std::wstring& a, const std::wstring& b);

// What this build is, for the About dialog and for comparing against a
// release. The commit is empty when the build did not know its own.
std::wstring RunningVersion();
std::wstring RunningCommit();
