cmake_minimum_required(VERSION 3.20)
project(FastRoute C CXX OBJC OBJCXX)

# macOS 14.2 is the floor: per-application and system audio capture use Core
# Audio process taps (AudioHardwareCreateProcessTap), which arrived in 14.2.
# That is the macOS equivalent of the Windows build's Windows 10 2004 floor for
# process loopback - except that here there is no older path worth keeping,
# so the whole application asks for it rather than half of it.
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.2" CACHE STRING "" FORCE)
if (NOT CMAKE_OSX_ARCHITECTURES)
    set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "" FORCE)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 17)
if (NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Which commit this is, when there is one to find. The updater compares
# commits rather than version strings where it can.
find_package(Git QUIET)
set(FASTROUTE_COMMIT "")
if (GIT_FOUND AND EXISTS "${CMAKE_SOURCE_DIR}/.git")
    execute_process(
        COMMAND "${GIT_EXECUTABLE}" rev-parse --short=12 HEAD
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        OUTPUT_VARIABLE FASTROUTE_COMMIT
        OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET)
endif()

add_subdirectory(third_party)

# ---------------------------------------------------------------------------
# The core: everything that is not a window. A library of its own so that the
# test harnesses under tests/ link exactly what the application runs.
# ---------------------------------------------------------------------------
# Each platform area of the port, with the files that make it up. While an
# area is listed in FASTROUTE_PENDING its stub under src/stubs/ is built in its
# place, so the rest of the tree compiles and links around work in progress.
set(AREA_coreaudio src/audio/devices.mm src/audio/capture.mm src/audio/interface.mm)
set(AREA_taps      src/audio/taps.mm src/audio/foreground.mm)
set(AREA_media     src/audio/stream.mm src/audio/recorder.cpp src/audio/encoders.mm
                   src/audio/oggout.cpp)
set(AREA_net       src/audio/net.cpp src/updater.cpp)
set(AREA_plugins   src/plugins/clap_host.mm src/plugins/vst3_host.mm src/plugins/scan.cpp
                   src/plugins/au_host.mm)
set(FASTROUTE_PENDING media)

set(CORE_SOURCES
    src/util.cpp
    src/model.cpp
    src/json.cpp
    src/platform/platform.mm
    src/platform/tone.mm
    src/audio/normalise.cpp
    src/audio/buffer.cpp
    src/audio/engine.cpp
    src/audio/denoise.cpp
    src/audio/eq.cpp
    src/audio/dynamics.cpp
    src/audio/pitch.cpp
    src/audio/plugfx.cpp
    src/audio/netcodec.cpp
    src/audio/netsend.cpp
    src/audio/netrecv.cpp
)
foreach(area coreaudio taps media net plugins)
    if (area IN_LIST FASTROUTE_PENDING)
        list(APPEND CORE_SOURCES src/stubs/${area}_stub.mm)
    else()
        list(APPEND CORE_SOURCES ${AREA_${area}})
    endif()
endforeach()

add_library(fastroute_core STATIC ${CORE_SOURCES})
target_include_directories(fastroute_core PUBLIC src)
target_compile_options(fastroute_core PRIVATE -Wall -Wno-unused-function
    -Wno-unused-variable -Wno-unused-private-field -Wno-missing-braces
    $<$<COMPILE_LANGUAGE:OBJCXX,OBJC>:-fobjc-arc>)
if (FASTROUTE_COMMIT)
    target_compile_definitions(fastroute_core PUBLIC
        FASTROUTE_BUILD_COMMIT="${FASTROUTE_COMMIT}")
endif()
target_link_libraries(fastroute_core PUBLIC
    rnnoise speexdsp signalsmith_stretch FLAC mp3lame
    clap_headers vst3_pluginterfaces
    vorbis vorbisfile vorbisenc ogg opus opusfile
    curl
    "-framework CoreAudio" "-framework AudioToolbox" "-framework AudioUnit"
    "-framework CoreAudioKit"
    "-framework CoreFoundation" "-framework Foundation" "-framework AppKit"
    "-framework Carbon" "-framework SystemConfiguration" "-framework ApplicationServices")

# ---------------------------------------------------------------------------
# The application bundle.
# ---------------------------------------------------------------------------
# Every .mm under src/ui is part of the application.
file(GLOB FASTROUTE_UI_SOURCES CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/src/ui/*.mm)

# While the port is being put together, pieces arrive separately: leaving
# unresolved symbols to run time lets each piece be built and tried before the
# rest exist. Switched off once nothing is pending, so a missing function is a
# link error rather than a crash.
option(FASTROUTE_ALLOW_UNRESOLVED "Link with unresolved symbols (port in progress)" ON)

option(FASTROUTE_APP "Build the application bundle" ON)
if (FASTROUTE_APP)
# The readme, changelog, third party notices and licence go into Resources:
# Help > FastRoute Help opens the readme from there, and About's Licence and
# Notices read the other two, so an application copied out of a zip on its own
# still carries them.
file(GLOB FASTROUTE_DOCS CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/docs/*.txt)
add_executable(FastRoute MACOSX_BUNDLE ${FASTROUTE_UI_SOURCES}
    resources/FastRoute.icns ${FASTROUTE_DOCS} LICENSE)
set_source_files_properties(resources/FastRoute.icns ${FASTROUTE_DOCS} LICENSE PROPERTIES
    MACOSX_PACKAGE_LOCATION Resources)
file(READ src/version.h _ver)
string(REGEX MATCH "#define FASTROUTE_VERSION +\"([^\"]+)\"" _m "${_ver}")
set(FASTROUTE_VERSION "${CMAKE_MATCH_1}")
set_target_properties(FastRoute PROPERTIES
    MACOSX_BUNDLE_INFO_PLIST ${CMAKE_SOURCE_DIR}/resources/Info.plist.in
    MACOSX_BUNDLE_GUI_IDENTIFIER "net.fastroute.FastRoute"
    MACOSX_BUNDLE_BUNDLE_NAME "FastRoute"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "${FASTROUTE_VERSION}"
    MACOSX_BUNDLE_BUNDLE_VERSION "${FASTROUTE_VERSION}"
    MACOSX_BUNDLE_ICON_FILE "FastRoute.icns")
target_compile_options(FastRoute PRIVATE -fobjc-arc -Wall -Wno-unused-variable
    -Wno-unused-function)
# UniformTypeIdentifiers: the Export and Import panels filter on UTType.
target_link_libraries(FastRoute PRIVATE fastroute_core "-framework UniformTypeIdentifiers")
if (FASTROUTE_ALLOW_UNRESOLVED)
    target_link_options(FastRoute PRIVATE -Wl,-undefined,dynamic_lookup)
endif()

# Ad-hoc signed with the entitlements, so that the audio input and process
# tap permissions are asked for under a stable identity rather than a fresh
# one every build. A Developer ID can be substituted for "-" when distributing.
set(FASTROUTE_SIGN_IDENTITY "-" CACHE STRING "codesign identity")
add_custom_command(TARGET FastRoute POST_BUILD
    COMMAND codesign --force --deep --options runtime
            --entitlements ${CMAKE_SOURCE_DIR}/resources/FastRoute.entitlements
            --sign "${FASTROUTE_SIGN_IDENTITY}" $<TARGET_BUNDLE_DIR:FastRoute>
    VERBATIM)
endif()

# ---------------------------------------------------------------------------
# Offline checks: no window is created and no audio device is opened.
# ---------------------------------------------------------------------------
option(FASTROUTE_TESTS "Build the offline test harnesses" ON)
if (FASTROUTE_TESTS)
    enable_testing()
    add_subdirectory(tests)
endif()
