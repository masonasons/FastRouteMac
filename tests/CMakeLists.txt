# Offline harnesses. Each is a plain executable linked against fastroute_core;
# none opens an audio device or creates a window. Run them with ctest.
function(fr_test name)
    add_executable(${name} ${ARGN} harness.cpp)
    target_link_libraries(${name} PRIVATE fastroute_core)
    target_include_directories(${name} PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
    # While parts of the port are still stubs, a harness links with whatever
    # it does not call left unresolved, so each area can be checked on its own.
    if (FASTROUTE_ALLOW_UNRESOLVED)
        target_link_options(${name} PRIVATE -Wl,-undefined,dynamic_lookup)
    endif()
    add_test(NAME ${name} COMMAND ${name})
endfunction()

fr_test(test_model test_model.cpp)
fr_test(test_taps test_taps.cpp)
fr_test(test_coreaudio test_coreaudio.cpp)

# Opens the default output device and renders silence through it, so it is
# not run by ctest. Run it by hand: build/tests/live_render
add_executable(live_render live_render.cpp harness.cpp)
target_link_libraries(live_render PRIVATE fastroute_core)
target_include_directories(live_render PRIVATE ${CMAKE_CURRENT_SOURCE_DIR})
if (FASTROUTE_ALLOW_UNRESOLVED)
    target_link_options(live_render PRIVATE -Wl,-undefined,dynamic_lookup)
endif()

# The shell's key mapping and the scheduler's clock, compiled in from the
# application's own sources; the harness stands in for what they call.
fr_test(test_shell test_shell.mm ${CMAKE_SOURCE_DIR}/src/ui/hotkeys.mm
        ${CMAKE_SOURCE_DIR}/src/ui/scheduler.mm)
target_compile_options(test_shell PRIVATE $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
target_include_directories(test_shell PRIVATE ${CMAKE_SOURCE_DIR}/src/ui)
fr_test(test_dialogs_logic test_dialogs_logic.cpp)
fr_test(test_block_dialogs test_block_dialogs.cpp)
fr_test(test_plugins test_plugins.cpp)
fr_test(test_net test_net.cpp)
fr_test(test_updater test_updater.cpp)
