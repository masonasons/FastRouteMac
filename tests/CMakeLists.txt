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
# ring_fallback.cpp stands in for the coreaudio area's Ring until that lands;
# see the note at its top.
fr_test(test_net test_net.cpp ring_fallback.cpp)
fr_test(test_updater test_updater.cpp)
