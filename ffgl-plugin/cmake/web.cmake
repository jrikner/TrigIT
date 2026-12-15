# SPDX-License-Identifier: GPL-3.0-or-later
# Embed exact UTF-8 bytes without requiring a runtime path, compiler source
# encoding or large string literals. All three resources are NUL-terminated.
set(source "// Generated from web/ by cmake/web.cmake\n#include \"EmbeddedWeb.h\"\nnamespace trigit {\n")
foreach(ext IN ITEMS html css js)
    if(ext STREQUAL "html")
        set(file "index.html")
    else()
        set(file "dashboard.${ext}")
    endif()
    file(READ "${WEB}/${file}" hex HEX)
    string(REGEX REPLACE "(..)" "char(0x\\1)," bytes "${hex}")
    string(REPLACE "char(0x0a)," "char(0x0a),\n" bytes "${bytes}")
    string(APPEND source "const char dashboard_${ext}[] = {${bytes}0};\n")
endforeach()
file(WRITE "${OUT}" "${source}}\n")
