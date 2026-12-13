#!/bin/bash
# Builds FastRoute and packages it into a distributable zip.
#
# Collects build/FastRoute.app and everything in docs/ into
# dist/FastRoute-<version>-macOS.zip.
#
# The zip holds FastRoute.app and a docs folder beside it, at the top level,
# so unpacking it gives the app ready to run (or to move to Applications) with
# the documentation next to it. This is also exactly what the updater expects
# to find: it unpacks the zip and takes FastRoute.app out of it. Nothing is
# installed and nothing is written outside the repository.
#
# Options, the same as dist.ps1's:
#   --configuration Release|Debug   Release by default.
#   --version X                     The version in the zip's name. Defaults to
#                                   whatever src/version.h says, so a zip is
#                                   named for the build it contains without
#                                   being told.
#   --skip-build                    Package whatever is already built instead
#                                   of building first.
#
# Examples:
#   ./dist.sh
#   ./dist.sh --version 1.0 --configuration Release
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
configuration=Release
version=
skip_build=0

while [ $# -gt 0 ]; do
    case "$1" in
        --configuration|-c) configuration="${2:?--configuration needs a value}"; shift 2 ;;
        --version|-v)       version="${2:?--version needs a value}"; shift 2 ;;
        --skip-build)       skip_build=1; shift ;;
        -h|--help)          sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
    esac
done

case "$configuration" in
    Release|Debug) ;;
    *) echo "--configuration must be Release or Debug, not $configuration." >&2; exit 2 ;;
esac

say() { printf '%s\n' "$*"; }

# The version lives in src/version.h and nowhere else, so a release cannot be
# labelled with one number and built from another.
if [ -z "$version" ]; then
    vh="$root/src/version.h"
    version="$(sed -n 's/^#define FASTROUTE_VERSION *"\([^"]*\)".*/\1/p' "$vh")"
    if [ -z "$version" ]; then echo "No FASTROUTE_VERSION in $vh." >&2; exit 1; fi
fi

build="$root/build"
dist="$root/dist"

# --- build ------------------------------------------------------------------
if [ "$skip_build" -eq 0 ]; then
    say "Building $configuration..."
    if [ ! -f "$build/CMakeCache.txt" ]; then
        cmake -S "$root" -B "$build" -DCMAKE_BUILD_TYPE="$configuration"
    else
        # The build type of a single-configuration generator is fixed at
        # configure time, so asking for a different one means re-configuring.
        cmake -S "$root" -B "$build" -DCMAKE_BUILD_TYPE="$configuration" > /dev/null
    fi
    cmake --build "$build" --parallel
fi

# --- gather -----------------------------------------------------------------
app="$build/FastRoute.app"
if [ ! -x "$app/Contents/MacOS/FastRoute" ]; then
    echo "No FastRoute.app in $build. Build first, or drop --skip-build." >&2
    exit 1
fi

# A staging folder, so the zip contains exactly what is meant to be in it and
# nothing left over from a previous run.
stage="$dist/stage-$configuration"
rm -rf "$stage"
mkdir -p "$stage"

payload=()

# The bundle, copied with ditto so that its symlinks, permissions and code
# signature come across intact.
ditto "$app" "$stage/FastRoute.app"
payload+=("FastRoute.app")

# Documentation: everything under docs/, keeping its structure. The repository
# README is deliberately not included - it documents how FastRoute is built,
# which is not what someone unpacking a zip is holding.
if [ -d "$root/docs" ]; then
    if [ -n "$(find "$root/docs" -type f -print -quit)" ]; then
        ditto "$root/docs" "$stage/docs"
        while IFS= read -r f; do
            payload+=("docs/${f#"$root/docs/"}")
        done < <(find "$root/docs" -type f ! -name .DS_Store | sort)
    else
        say "docs/ is empty, so nothing from it is in this build."
    fi
else
    say "No docs/ folder, so nothing from it is in this build."
fi
find "$stage" -name .DS_Store -delete

# --- zip --------------------------------------------------------------------
name="FastRoute-$version-macOS"
if [ "$configuration" != Release ]; then name="$name-$configuration"; fi
zip="$dist/$name.zip"

rm -f "$zip"
# ditto rather than zip(1): it is what the Finder's Compress uses, and it keeps
# the bundle's symlinks and signature. The staging folder's contents go in at
# the top level (no --keepParent, which would add a stage-Release folder
# around them), so FastRoute.app and docs/ sit side by side in the zip.
# Extended attributes stay out: a bundle's signature lives in its files, and
# all they would add is a __MACOSX folder of build-machine bookkeeping.
ditto -c -k --norsrc --noextattr --noqtn --noacl "$stage" "$zip"
rm -rf "$stage"

# --- report -----------------------------------------------------------------
size="$(stat -f %z "$zip")"
say ""
say "$zip  ($(awk -v b="$size" 'BEGIN { printf "%.2f", b / 1048576 }') MB)"
for p in "${payload[@]}"; do say "  $p"; done
