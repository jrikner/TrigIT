# SPDX-License-Identifier: GPL-3.0-or-later
# TrigIT as an FFGL plugin for Resolume. See README.md.
#   cmake -B build -DCMAKE_BUILD_TYPE=Release && cmake --build build --config Release
#   ctest --test-dir build -C Release --output-on-failure
cmake_minimum_required(VERSION 3.20)
# Set before project() so CMake does not select the build machine's OS.
set(CMAKE_OSX_DEPLOYMENT_TARGET 10.15 CACHE STRING "Oldest supported macOS")
project(TrigITFFGL VERSION 0.3.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>") # no VC++ runtime to install
if(WIN32)
    add_compile_definitions(_WIN32_WINNT=0x0A00 NOMINMAX WIN32_LEAN_AND_MEAN)
endif()

include(FetchContent)
if(POLICY CMP0135)
    cmake_policy(SET CMP0135 NEW)
endif()

# Header-only dependencies. Never build their tools, samples or test suites.
FetchContent_Declare(httplib
    URL https://codeload.github.com/yhirose/cpp-httplib/tar.gz/1f59c57662156cc07bd7638b68534d90b430dff1
    URL_HASH SHA256=3ac45e4c76297393eda99822bae1d5c6b8b57c08b0a473911be424a92687a0fa
    SOURCE_SUBDIR headers-only
)
FetchContent_Declare(nlohmann_json
    URL https://codeload.github.com/nlohmann/json/tar.gz/refs/tags/v3.12.0
    URL_HASH SHA256=4b92eb0c06d10683f7447ce9406cb97cd4b453be18d7279320f7b2f025c10187
    SOURCE_SUBDIR headers-only
)
FetchContent_Declare(qr
    URL https://registry.npmjs.org/qrcode-generator/-/qrcode-generator-1.4.4.tgz
    URL_HASH SHA256=ab6ed47d378877441deae95972e07b2716c26545a735a23aa6b9d442b33026ed
    SOURCE_SUBDIR headers-only
)
FetchContent_MakeAvailable(httplib nlohmann_json qr)
# A plugin cannot change signal handling for the whole host. Listener threads
# block SIGPIPE locally instead. Keep the upstream checkout untouched.
file(READ "${httplib_SOURCE_DIR}/httplib.h" HTTP_HEADER)
string(REPLACE "  signal(SIGPIPE, SIG_IGN);" "  // Handled on TrigIT listener threads." HTTP_HEADER "${HTTP_HEADER}")
# WSAStartup must run outside the Windows loader lock. Listener owns WSInit.
string(REPLACE "static WSInit wsinit_;" "// Winsock lifetime is scoped to the TrigIT listener." HTTP_HEADER "${HTTP_HEADER}")
# A partially uploaded Set must not hold up the host unloading this bundle.
# Apply the read budget to the body too and interrupt reads during shutdown.
string(REPLACE "strm.set_max_timeout(0);" "strm.set_max_timeout(read_timeout_msec);" HTTP_HEADER "${HTTP_HEADER}")
string(REPLACE "strm.set_max_timeout(read_timeout_msec);" "strm.set_max_timeout(read_timeout_msec); strm.set_read_interrupt([this] { return is_stopping(); });" HTTP_HEADER "${HTTP_HEADER}")
file(GENERATE OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/generated/httplib.h" CONTENT "${HTTP_HEADER}")
unset(HTTP_HEADER)

# Lua runs the Show Engine: the same engine.lua the grandMA3 plugin runs.
FetchContent_Declare(lua
    GIT_REPOSITORY https://github.com/lua/lua.git
    GIT_TAG        6e22fedb74cf0c9b6656e9fce8b7331db847c605 # v5.4.8
)
FetchContent_MakeAvailable(lua)
add_library(lua STATIC ${lua_SOURCE_DIR}/onelua.c)
target_compile_definitions(lua PRIVATE MAKE_LIB)
target_include_directories(lua PUBLIC ${lua_SOURCE_DIR})

set(MA3_SRC ${CMAKE_CURRENT_SOURCE_DIR}/../ma3-plugin/src)
set(LUA_MODULES
    json=${MA3_SRC}/json.lua
    timecode=${MA3_SRC}/timecode.lua
    engine=${MA3_SRC}/engine.lua
    host=${CMAKE_CURRENT_SOURCE_DIR}/src/host.lua
)
set(EMBEDDED ${CMAKE_CURRENT_BINARY_DIR}/generated/EmbeddedLua.h)
add_custom_command(
    OUTPUT  ${EMBEDDED}
    COMMAND ${CMAKE_COMMAND} "-DMODULES=${LUA_MODULES}" -DOUT=${EMBEDDED} -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/embed.cmake
    DEPENDS ${MA3_SRC}/json.lua ${MA3_SRC}/timecode.lua ${MA3_SRC}/engine.lua src/host.lua cmake/embed.cmake
    VERBATIM
)

add_library(trigit-core STATIC core/TrigITCore.cpp core/TrigITCore.h core/Dante.cpp core/Dante.h
    core/Feedback.cpp core/Feedback.h core/ShowTools.cpp core/ShowTools.h ${EMBEDDED})
target_include_directories(trigit-core PUBLIC core PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/generated)
target_include_directories(trigit-core SYSTEM PRIVATE ${nlohmann_json_SOURCE_DIR}/single_include)
target_link_libraries(trigit-core PRIVATE lua)
find_package(Threads REQUIRED)
target_link_libraries(trigit-core PUBLIC Threads::Threads)
if (WIN32)
    target_link_libraries(trigit-core PUBLIC ws2_32 iphlpapi)
endif()

set(EMBEDDED_WEB ${CMAKE_CURRENT_BINARY_DIR}/generated/EmbeddedWeb.cpp)
add_custom_command(
    OUTPUT ${EMBEDDED_WEB}
    COMMAND ${CMAKE_COMMAND} -DQR=${qr_SOURCE_DIR}/qrcode.js -DWEB=${CMAKE_CURRENT_SOURCE_DIR}/web -DOUT=${EMBEDDED_WEB} -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/web.cmake
    DEPENDS ${qr_SOURCE_DIR}/qrcode.js web/index.html web/dashboard.css web/dashboard.js cmake/web.cmake
    VERBATIM
)
add_library(trigit-dashboard STATIC core/Dashboard.cpp core/Dashboard.h core/EmbeddedWeb.h ${EMBEDDED_WEB})
target_include_directories(trigit-dashboard PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/generated)
target_link_libraries(trigit-dashboard PUBLIC trigit-core)
target_include_directories(trigit-dashboard SYSTEM PRIVATE ${nlohmann_json_SOURCE_DIR}/single_include)

add_executable(TrigITDashboard standalone/main.cpp)
target_link_libraries(TrigITDashboard PRIVATE trigit-dashboard)
target_include_directories(TrigITDashboard SYSTEM PRIVATE ${nlohmann_json_SOURCE_DIR}/single_include)
if(WIN32)
    target_link_libraries(TrigITDashboard PRIVATE shell32)
    if(MINGW)
        target_link_options(TrigITDashboard PRIVATE -municode)
    endif()
elseif(APPLE)
    add_custom_command(TARGET TrigITDashboard POST_BUILD
        COMMAND codesign --force --sign - "$<TARGET_FILE:TrigITDashboard>" VERBATIM)
endif()
install(TARGETS TrigITDashboard RUNTIME DESTINATION .)
install(FILES "${CMAKE_CURRENT_BINARY_DIR}/TrigIT-Notices.txt" ../LICENSE ../docs/dashboard.md DESTINATION .)

enable_testing()
find_package(Python3 QUIET COMPONENTS Interpreter)
if(Python3_Interpreter_FOUND AND NOT CMAKE_CROSSCOMPILING)
    add_test(NAME standalone COMMAND Python3::Interpreter "${CMAKE_CURRENT_SOURCE_DIR}/test/standalone.py" "$<TARGET_FILE:TrigITDashboard>")
    set_tests_properties(standalone PROPERTIES TIMEOUT 30)
endif()
add_executable(core-test test/core_test.cpp)
target_include_directories(core-test SYSTEM PRIVATE ${nlohmann_json_SOURCE_DIR}/single_include)
target_link_libraries(core-test PRIVATE trigit-core)
add_test(NAME core COMMAND core-test)
add_executable(dante-test test/dante_test.cpp)
target_link_libraries(dante-test PRIVATE trigit-core)
add_test(NAME dante COMMAND dante-test)
add_executable(lua-test-host ${lua_SOURCE_DIR}/lua.c)
target_link_libraries(lua-test-host PRIVATE lua)
if(UNIX)
    target_link_libraries(lua-test-host PRIVATE m)
endif()
add_test(NAME failover COMMAND lua-test-host "${CMAKE_CURRENT_SOURCE_DIR}/test/failover.lua")
add_executable(feedback-test test/feedback_test.cpp)
target_link_libraries(feedback-test PRIVATE trigit-core)
add_test(NAME feedback COMMAND feedback-test)
add_executable(dashboard-test test/dashboard_test.cpp)
target_include_directories(dashboard-test SYSTEM PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/generated ${nlohmann_json_SOURCE_DIR}/single_include)
target_link_libraries(dashboard-test PRIVATE trigit-dashboard)
add_test(NAME dashboard COMMAND dashboard-test)

# The plugin itself needs OpenGL and the FFGL SDK, which has no Linux host.
if (APPLE OR WIN32)
    FetchContent_Declare(ffgl
        GIT_REPOSITORY https://github.com/resolume/ffgl.git
        GIT_TAG        5b6e07840277df9ec35a228b9eb067636316350f
        SOURCE_SUBDIR  source/lib # Use the SDK sources directly, without its examples.
    )
    FetchContent_MakeAvailable(ffgl)
endif()

# Keep upstream notices with the binaries, even when installed offline.
set(NOTICES "${CMAKE_CURRENT_BINARY_DIR}/TrigIT-Notices.txt")
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/../NOTICE" credits)
file(READ "${lua_SOURCE_DIR}/lua.h" lua_header)
string(FIND "${lua_header}" "Copyright (C) 1994-2025 Lua.org" license_start REVERSE)
string(SUBSTRING "${lua_header}" ${license_start} -1 lua_license)
string(FIND "${lua_license}" "\n***" license_end)
string(SUBSTRING "${lua_license}" 0 ${license_end} lua_license)
string(REPLACE "\n*" "\n" lua_license "${lua_license}")
string(APPEND credits "\n\nLua\n${lua_license}\n")
set(licenses "${httplib_SOURCE_DIR}/LICENSE" "${nlohmann_json_SOURCE_DIR}/LICENSE.MIT")
if(APPLE OR WIN32)
    list(APPEND licenses "${ffgl_SOURCE_DIR}/LICENSE.md")
endif()
if(WIN32)
    list(APPEND licenses "${ffgl_SOURCE_DIR}/deps/glew-2.1.0/LICENSE.txt")
endif()
foreach(license IN LISTS licenses)
    file(READ "${license}" terms)
    string(APPEND credits "\n${terms}\n")
endforeach()
file(GENERATE OUTPUT "${NOTICES}" CONTENT "${credits}")

if(APPLE OR WIN32)
    add_library(TrigIT MODULE plugin/TrigITFFGL.cpp ${ffgl_SOURCE_DIR}/source/lib/FFGLSDK.cpp)
    set_property(TARGET TrigIT APPEND PROPERTY LINK_DEPENDS "${NOTICES}")
    target_compile_definitions(TrigIT PRIVATE TRIGIT_MAJOR=${PROJECT_VERSION_MAJOR} TRIGIT_MINOR=${PROJECT_VERSION_MINOR})
    target_include_directories(TrigIT PRIVATE ${ffgl_SOURCE_DIR}/source/lib)
    target_link_libraries(TrigIT PRIVATE trigit-dashboard)
    if (APPLE)
        target_compile_definitions(TrigIT PRIVATE GL_SILENCE_DEPRECATION)
        target_link_libraries(TrigIT PRIVATE "-framework OpenGL" "-framework CoreServices")
        set_target_properties(TrigIT PROPERTIES
            BUNDLE TRUE
            BUNDLE_EXTENSION bundle
            MACOSX_BUNDLE_GUI_IDENTIFIER com.trigit.ffgl
            MACOSX_BUNDLE_BUNDLE_NAME TrigIT
            MACOSX_BUNDLE_BUNDLE_VERSION ${PROJECT_VERSION}
            MACOSX_BUNDLE_SHORT_VERSION_STRING ${PROJECT_VERSION}
        )
        add_custom_command(TARGET TrigIT POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E make_directory "$<TARGET_BUNDLE_DIR:TrigIT>/Contents/Resources"
            COMMAND ${CMAKE_COMMAND} -E copy_if_different "${NOTICES}" "$<TARGET_BUNDLE_DIR:TrigIT>/Contents/Resources/"
            COMMAND codesign --force --sign - "$<TARGET_BUNDLE_DIR:TrigIT>"
            VERBATIM)
        add_executable(ffgl-test test/ffgl_test.cpp)
        target_compile_definitions(ffgl-test PRIVATE GL_SILENCE_DEPRECATION)
        target_include_directories(ffgl-test PRIVATE ${ffgl_SOURCE_DIR}/source/lib)
        target_link_libraries(ffgl-test PRIVATE "-framework OpenGL")
        add_dependencies(ffgl-test TrigIT)
        add_test(NAME ffgl COMMAND ffgl-test "$<TARGET_FILE:TrigIT>" "${CMAKE_CURRENT_SOURCE_DIR}/../ma3-plugin/spec/fixtures/example.trigit")
        set_tests_properties(ffgl PROPERTIES SKIP_RETURN_CODE 77)
    else()
        set(GLEW ${ffgl_SOURCE_DIR}/deps/glew-2.1.0)
        target_compile_definitions(TrigIT PRIVATE GLEW_STATIC NOMINMAX WIN32_LEAN_AND_MEAN)
        target_include_directories(TrigIT PRIVATE ${GLEW}/include)
        set_target_properties(TrigIT PROPERTIES PREFIX "")
        if(MINGW)
            # The SDK's glew32s.lib embeds directives for the MSVC runtime.
            FetchContent_Declare(glew_src
                URL https://github.com/nigels-com/glew/releases/download/glew-2.1.0/glew-2.1.0.tgz
                URL_HASH SHA256=04de91e7e6763039bc11940095cd9c7f880baba82196a7765f727ac05a993c95
                SOURCE_SUBDIR headers-only
            )
            FetchContent_MakeAvailable(glew_src)
            target_sources(TrigIT PRIVATE ${glew_src_SOURCE_DIR}/src/glew.c)
        else()
            target_link_libraries(TrigIT PRIVATE ${GLEW}/lib/Release/x64/glew32s.lib)
        endif()
        target_link_libraries(TrigIT PRIVATE opengl32 shell32)
        add_executable(ffgl-test test/ffgl_test.cpp)
        target_compile_definitions(ffgl-test PRIVATE GLEW_STATIC)
        target_include_directories(ffgl-test PRIVATE ${ffgl_SOURCE_DIR}/source/lib ${GLEW}/include)
        add_dependencies(ffgl-test TrigIT)
        add_test(NAME ffgl COMMAND ffgl-test "$<TARGET_FILE:TrigIT>")
        add_custom_command(TARGET TrigIT POST_BUILD
            COMMAND ${CMAKE_COMMAND} -E copy_if_different "${NOTICES}" "$<TARGET_FILE_DIR:TrigIT>/"
            VERBATIM)
    endif()
endif()
