cmake_minimum_required(VERSION 3.21)
project(scena_cef_helper LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# Unit tests always build with zero CEF dependency (IPC framing + Widevine discovery).
add_executable(scena_cef_helper_tests
    tests/helper_tests.cpp
    src/widevine_discovery.cpp
)
target_include_directories(scena_cef_helper_tests PRIVATE src)
enable_testing()
add_test(NAME scena_cef_helper_tests COMMAND scena_cef_helper_tests)

# Optional CEF helper binary (built when CEF_ROOT points to staged CEF distribution).
set(CEF_ROOT "$ENV{CEF_ROOT}" CACHE PATH "Path to Chromium Embedded Framework binary distribution")
if(NOT CEF_ROOT AND EXISTS "$ENV{HOME}/scena-deps/cef/Release/libcef.so")
    set(CEF_ROOT "$ENV{HOME}/scena-deps/cef")
endif()

if(CEF_ROOT AND EXISTS "${CEF_ROOT}/Release/libcef.so")
    message(STATUS "Found CEF at ${CEF_ROOT}")
    find_package(Threads REQUIRED)

    set(CEF_WRAPPER_LIB "${CEF_ROOT}/build/libcef_dll_wrapper/libcef_dll_wrapper.a")
    if(NOT EXISTS "${CEF_WRAPPER_LIB}")
        message(WARNING "libcef_dll_wrapper.a not found at ${CEF_WRAPPER_LIB}; skipping scena-cef-helper target.")
    else()
        add_executable(scena-cef-helper
            src/main.cpp
            src/browser_pool.cpp
            src/scena_app.cpp
            src/scena_client.cpp
            src/widevine_discovery.cpp
        )
        target_include_directories(scena-cef-helper PRIVATE
            src
            "${CEF_ROOT}"
            "${CEF_ROOT}/include"
        )
        target_compile_definitions(scena-cef-helper PRIVATE
            USING_CEF_SHARED
            WRAPPING_CEF_SHARED
        )
        # Note: link against prebuilt libcef_dll_wrapper.a and Release/libcef.so with rpath.
        target_link_libraries(scena-cef-helper PRIVATE
            "${CEF_WRAPPER_LIB}"
            "${CEF_ROOT}/Release/libcef.so"
            Threads::Threads
            dl
        )
        # Load co-located libcef.so from $ORIGIN first so Chromium's DIR_MODULE finds icudtl.dat & resources.pak.
        set_target_properties(scena-cef-helper PROPERTIES
            BUILD_RPATH "$ORIGIN:${CEF_ROOT}/Release"
            INSTALL_RPATH "$ORIGIN:${CEF_ROOT}/Release"
        )
        # Copy CEF runtime files next to binary only if explicitly requested via SCENA_STAGE_CEF_RUNTIME=ON
        option(SCENA_STAGE_CEF_RUNTIME "Copy CEF Release & Resources alongside scena-cef-helper" OFF)
        if(SCENA_STAGE_CEF_RUNTIME)
            add_custom_command(TARGET scena-cef-helper POST_BUILD
                COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CEF_ROOT}/Release/libcef.so" "$<TARGET_FILE_DIR:scena-cef-helper>/"
                COMMAND ${CMAKE_COMMAND} -E copy_if_different "${CEF_ROOT}/Release/v8_context_snapshot.bin" "$<TARGET_FILE_DIR:scena-cef-helper>/"
                COMMAND ${CMAKE_COMMAND} -E copy_directory "${CEF_ROOT}/Resources" "$<TARGET_FILE_DIR:scena-cef-helper>/"
            )
        endif()
    endif()
else()
    message(STATUS "CEF_ROOT not configured; building scena_cef_helper_tests only.")
endif()
