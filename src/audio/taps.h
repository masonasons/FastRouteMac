#pragma once
// ---------------------------------------------------------------------------
// The pure halves of the process tap capture, kept apart from Core Audio so
// that the decisions - which processes a tap takes, which it leaves out - can
// be checked against a made-up process table with no audio hardware in sight.
// audio.h has the public face; this is what taps.mm and its harness share.
// ---------------------------------------------------------------------------
#include <vector>
#include "audio/audio.h"

// The parent a process is given in the tree, which is not always its real one.
//
// WebKit's and Chromium's helpers on macOS are often XPC services: launchd
// starts them, so by parent pid they belong to nobody, and capturing Safari by
// its parent chain alone would capture a process that never plays a sound -
// the audio comes out of com.apple.WebKit.GPU. macOS does record who such a
// process works for, its *responsible* process. So a process whose parent is
// launchd (or nothing) and which is the responsibility of some other process
// is filed under that process instead, and from then on every rule written
// for the parent chain - a tree, the top of a tree, excluding the children of
// what is excluded - covers the helpers without knowing they exist.
//
// A process launched by something other than launchd keeps its real parent:
// the shell that started it is the better answer, and responsibility there
// mostly names the terminal, which the parent chain reaches anyway.
unsigned long FoldParent(unsigned long pid, unsigned long ppid, unsigned long responsible);

// `root` and everything below it in `tree`, root first. Empty when `root` is
// not in the table at all.
std::vector<unsigned long> ProcessTreeOf(const std::vector<ProcessEntry>& tree,
                                         unsigned long root);

// What an including tap should take: every process in the trees of `roots`,
// never `self` or anything below it. Capturing a program that FastRoute was
// started from would otherwise take FastRoute's own output with it.
std::vector<unsigned long> TapIncludePids(const std::vector<ProcessEntry>& tree,
                                          const std::vector<unsigned long>& roots,
                                          unsigned long self);

// What a System Audio tap should leave out: every process whose own exe name,
// or any ancestor's, is in `excludeNames` - excluding an application excludes
// its children and the helpers it is responsible for - and always `self` and
// everything below it, so the session can never hear its own output.
std::vector<unsigned long> TapExcludePids(const std::vector<ProcessEntry>& tree,
                                          const std::vector<std::wstring>& excludeNames,
                                          unsigned long self);
