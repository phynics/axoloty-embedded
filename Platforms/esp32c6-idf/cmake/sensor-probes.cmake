# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# AXOLOTY_SENSOR_PROBES selects the engineering probes of the recovery trial
# (Tests/sensor-probes, docs/sensor-trial.md). It is off by default. With the
# option off, no probe source, include path, definition or configuration
# reaches any image.
#
# build.sh exports the normalized value, including OFF. ESP-IDF's requirements
# pass only sees that environment, so read it as axoloty-source.cmake does.
# Reject a cache value that differs from the exported one before the main,
# zenoh_pico and freertos components can compile with different settings.
if(NOT DEFINED AXOLOTY_SENSOR_PROBES OR "${AXOLOTY_SENSOR_PROBES}" STREQUAL "")
    if(DEFINED ENV{AXOLOTY_SENSOR_PROBES})
        set(AXOLOTY_SENSOR_PROBES "$ENV{AXOLOTY_SENSOR_PROBES}")
    endif()
elseif(DEFINED ENV{AXOLOTY_SENSOR_PROBES} AND NOT "$ENV{AXOLOTY_SENSOR_PROBES}" STREQUAL "")
    if(("${AXOLOTY_SENSOR_PROBES}" AND NOT "$ENV{AXOLOTY_SENSOR_PROBES}") OR
       (NOT "${AXOLOTY_SENSOR_PROBES}" AND "$ENV{AXOLOTY_SENSOR_PROBES}"))
        message(FATAL_ERROR "AXOLOTY_SENSOR_PROBES differs from the exported value")
    endif()
endif()
if(AXOLOTY_SENSOR_PROBES)
    set(AXOLOTY_SENSOR_PROBES ON)
    if(NOT DEFINED AXOLOTY_REPOSITORY_ROOT OR "${AXOLOTY_REPOSITORY_ROOT}" STREQUAL "")
        if(DEFINED ENV{AXOLOTY_REPOSITORY_ROOT})
            set(AXOLOTY_REPOSITORY_ROOT "$ENV{AXOLOTY_REPOSITORY_ROOT}")
        endif()
    endif()
    set(AXOLOTY_SENSOR_PROBE_DIR "${AXOLOTY_REPOSITORY_ROOT}/Tests/sensor-probes")
    if(NOT EXISTS "${AXOLOTY_SENSOR_PROBE_DIR}/sensor_probes.c")
        message(FATAL_ERROR
            "AXOLOTY_SENSOR_PROBES is set, but AXOLOTY_REPOSITORY_ROOT names no Tests/sensor-probes: "
            "'${AXOLOTY_REPOSITORY_ROOT}'")
    endif()
else()
    set(AXOLOTY_SENSOR_PROBES OFF)
endif()
