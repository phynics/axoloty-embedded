# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# build.sh exports the selected mode, including off. ESP-IDF's requirements
# pass only sees that environment. Reject a conflicting cache value before
# main and zenoh_pico can compile with different worker settings.
if(NOT "$ENV{AXOLOTY_EXPERIMENTAL_PUBLISHING}" MATCHES "^(off|direct|both)$")
    message(FATAL_ERROR "AXOLOTY_EXPERIMENTAL_PUBLISHING must be exported as off, direct or both")
endif()
if(DEFINED AXOLOTY_EXPERIMENTAL_PUBLISHING AND
   NOT "${AXOLOTY_EXPERIMENTAL_PUBLISHING}" STREQUAL "$ENV{AXOLOTY_EXPERIMENTAL_PUBLISHING}")
    message(FATAL_ERROR "AXOLOTY_EXPERIMENTAL_PUBLISHING differs from the exported mode")
endif()
set(AXOLOTY_EXPERIMENTAL_PUBLISHING "$ENV{AXOLOTY_EXPERIMENTAL_PUBLISHING}")
