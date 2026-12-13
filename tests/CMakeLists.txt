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
fr_test(test_recorder test_recorder.cpp)
# The stream harness reads through a capture's Ring, which belongs to the
# coreaudio area; ring_weak.cpp stands in for it until that area is merged and
# gives way to the real one, being weak, once it is.
fr_test(test_stream test_stream.cpp ring_weak.cpp)
