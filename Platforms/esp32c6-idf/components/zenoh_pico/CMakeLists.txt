# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# ESP-IDF component wrapper for a pinned zenoh-pico checkout.
#
# zenoh-pico ships no ESP-IDF component and is not on the Espressif component
# registry (phynics/axoloty#797, #813). This wrapper compiles a checkout
# prepared by Tools/prepare-zenoh-pico.sh into the firmware with the v1 feature
# profile from docs/dependencies/zenoh.md.
#
# The build never fetches. AXOLOTY_ZENOH_PICO_REPORT is the only source of the
# prepared path and revision, exactly as Tools/prepare-core.sh is for Core.
#
# The generated-header tokens below are taken from the pinned tree's
# include/zenoh-pico/config.h.in and include/zenoh-pico.h.in, and the source
# list mirrors its top-level CMakeLists.txt plus cmake/platforms/espidf.cmake.
#
# The assumptions that can be checked cheaply fail closed: a missing
# template, a missing listed source, or a missing report is a configure
# error, not a silent misbuild -- but only once this transport is selected.

# ESP-IDF walks every directory under components/ during its requirements
# pass, including components no profile selected. A component that fails
# closed there fails every other profile's build too: adding this wrapper
# broke the working esp32c6-mqtt build with
# "AXOLOTY_ZENOH_PICO_REPORT must name a prepared zenoh-pico report".
#
# So fail closed only when this transport is the selected one. Unselected, the
# component registers empty and contributes nothing. The transport axis is the
# authority on selection, exactly as it is for the main component's sources.
if(NOT DEFINED AXOLOTY_TRANSPORT_DIR OR "${AXOLOTY_TRANSPORT_DIR}" STREQUAL "")
    if(DEFINED ENV{AXOLOTY_TRANSPORT_DIR})
        set(AXOLOTY_TRANSPORT_DIR "$ENV{AXOLOTY_TRANSPORT_DIR}")
    endif()
endif()
get_filename_component(AXOLOTY_SELECTED_TRANSPORT "${AXOLOTY_TRANSPORT_DIR}" NAME)
if(NOT AXOLOTY_SELECTED_TRANSPORT STREQUAL "zenoh-pico")
    idf_component_register()
    return()
endif()

if(NOT DEFINED AXOLOTY_ZENOH_PICO_REPORT OR "${AXOLOTY_ZENOH_PICO_REPORT}" STREQUAL "")
    if(DEFINED ENV{AXOLOTY_ZENOH_PICO_REPORT})
        set(AXOLOTY_ZENOH_PICO_REPORT "$ENV{AXOLOTY_ZENOH_PICO_REPORT}")
    endif()
endif()
if(NOT IS_ABSOLUTE "${AXOLOTY_ZENOH_PICO_REPORT}" OR NOT EXISTS "${AXOLOTY_ZENOH_PICO_REPORT}")
    message(FATAL_ERROR
        "AXOLOTY_ZENOH_PICO_REPORT must name a prepared zenoh-pico report; "
        "run Tools/prepare-zenoh-pico.sh first"
    )
endif()
file(READ "${AXOLOTY_ZENOH_PICO_REPORT}" AXOLOTY_ZENOH_PICO_JSON)
string(JSON AXOLOTY_ZENOH_PICO_SCHEMA GET "${AXOLOTY_ZENOH_PICO_JSON}" schemaVersion)
string(JSON AXOLOTY_ZENOH_PICO_STATUS GET "${AXOLOTY_ZENOH_PICO_JSON}" status)
string(JSON AXOLOTY_ZENOH_PICO_DIR GET "${AXOLOTY_ZENOH_PICO_JSON}" sourceDir)
string(JSON AXOLOTY_ZENOH_PICO_VERSION GET "${AXOLOTY_ZENOH_PICO_JSON}" version)
string(JSON AXOLOTY_ZENOH_PICO_REVISION GET "${AXOLOTY_ZENOH_PICO_JSON}" revision)
if(NOT AXOLOTY_ZENOH_PICO_SCHEMA EQUAL 1 OR NOT AXOLOTY_ZENOH_PICO_STATUS STREQUAL "prepared")
    message(FATAL_ERROR "the zenoh-pico preparation report is not a prepared report")
endif()
if(NOT IS_ABSOLUTE "${AXOLOTY_ZENOH_PICO_DIR}" OR NOT IS_DIRECTORY "${AXOLOTY_ZENOH_PICO_DIR}")
    message(FATAL_ERROR "the zenoh-pico preparation report sourceDir is not a directory")
endif()
file(REAL_PATH "${AXOLOTY_ZENOH_PICO_DIR}" AXOLOTY_ZENOH_PICO_DIR_REAL)
if(NOT "${AXOLOTY_ZENOH_PICO_DIR}" STREQUAL "${AXOLOTY_ZENOH_PICO_DIR_REAL}")
    message(FATAL_ERROR "the zenoh-pico preparation report sourceDir must be canonical")
endif()
string(LENGTH "${AXOLOTY_ZENOH_PICO_REVISION}" AXOLOTY_ZENOH_PICO_REVISION_LENGTH)
if(NOT AXOLOTY_ZENOH_PICO_REVISION_LENGTH EQUAL 40 OR
   NOT AXOLOTY_ZENOH_PICO_REVISION MATCHES "^[0-9a-f]+$")
    message(FATAL_ERROR "the zenoh-pico preparation report revision is not a full commit SHA")
endif()

# Project version tokens used by include/zenoh-pico.h.in.
if(NOT AXOLOTY_ZENOH_PICO_VERSION MATCHES "^([0-9]+)\\.([0-9]+)\\.([0-9]+)")
    message(FATAL_ERROR "the pinned zenoh-pico version is not semantic: ${AXOLOTY_ZENOH_PICO_VERSION}")
endif()
set(ZENOH_PICO "${AXOLOTY_ZENOH_PICO_VERSION}")
set(ZENOH_PICO_MAJOR "${CMAKE_MATCH_1}")
set(ZENOH_PICO_MINOR "${CMAKE_MATCH_2}")
set(ZENOH_PICO_PATCH "${CMAKE_MATCH_3}")
set(ZENOH_PICO_TWEAK 0)

# v1 feature profile from docs/dependencies/zenoh.md: client mode over TCP with
# publication and subscription only. The tuning values are that document's
# starting points, not a measured optimum; the hardware gate sets the final
# numbers. Every token in config.h.in is set so the generated header has no
# leftover @...@ placeholder.
#
# The composed bounds. The selected application's topic and payload capacities
# reach this component through the same generator that writes the carrier's C
# and Swift constants, so this value and the carrier's storage cannot disagree.
# ESP-IDF's requirements pass does not inherit -D variables, so the profile and
# repository root come from the environment, exactly as the main component's.
foreach(AXOLOTY_VARIABLE IN ITEMS AXOLOTY_REPOSITORY_ROOT AXOLOTY_PROFILE_DIR)
    if(NOT DEFINED ${AXOLOTY_VARIABLE} OR "${${AXOLOTY_VARIABLE}}" STREQUAL "")
        if(DEFINED ENV{${AXOLOTY_VARIABLE}})
            set(${AXOLOTY_VARIABLE} "$ENV{${AXOLOTY_VARIABLE}}")
        endif()
    endif()
    if(NOT DEFINED ${AXOLOTY_VARIABLE} OR "${${AXOLOTY_VARIABLE}}" STREQUAL "")
        message(FATAL_ERROR "${AXOLOTY_VARIABLE} is required; build through Profiles/<name>/build.sh")
    endif()
endforeach()
find_package(Python3 COMPONENTS Interpreter REQUIRED)
set(AXOLOTY_CARRIER_BOUNDS_CMAKE "${CMAKE_CURRENT_BINARY_DIR}/carrier_bounds.cmake")
execute_process(
    COMMAND "${Python3_EXECUTABLE}" "${AXOLOTY_REPOSITORY_ROOT}/Tools/validate-composition.py"
        --repo-root "${AXOLOTY_REPOSITORY_ROOT}"
        --profile "${AXOLOTY_PROFILE_DIR}/profile.json"
        --emit-carrier-bounds-cmake "${AXOLOTY_CARRIER_BOUNDS_CMAKE}"
    RESULT_VARIABLE AXOLOTY_BOUNDS_STATUS
    OUTPUT_QUIET
    ERROR_VARIABLE AXOLOTY_BOUNDS_ERROR
)
if(NOT AXOLOTY_BOUNDS_STATUS EQUAL 0)
    message(FATAL_ERROR "the carrier bounds could not be composed: ${AXOLOTY_BOUNDS_ERROR}")
endif()
include("${AXOLOTY_CARRIER_BOUNDS_CMAKE}")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${AXOLOTY_PROFILE_DIR}/profile.json"
    "${AXOLOTY_REPOSITORY_ROOT}/Tools/validate-composition.py"
)

# FRAG_MAX_SIZE follows from the composed bounds; fragmentation.cmake states why.
include("${CMAKE_CURRENT_LIST_DIR}/fragmentation.cmake")
axoloty_zenoh_pico_frag_max_size(
    "${AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES}" "${AXOLOTY_CARRIER_MAX_TOPIC_BYTES}" FRAG_MAX_SIZE)
message(STATUS "zenoh-pico FRAG_MAX_SIZE ${FRAG_MAX_SIZE} for payload ${AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES}, key ${AXOLOTY_CARRIER_MAX_TOPIC_BYTES}")
# BATCH_UNICAST_SIZE is the transport batch, not a frame bound: a frame larger
# than one batch is fragmented and reassembled under FRAG_MAX_SIZE. 1 KiB holds
# a frame at the sensor bounds whole; the smoke bounds fragment, as before.
set(BATCH_UNICAST_SIZE 1024)
set(BATCH_MULTICAST_SIZE 2048)
set(Z_CONFIG_SOCKET_TIMEOUT 100)
set(Z_TRANSPORT_LEASE 10000)
set(Z_TRANSPORT_LEASE_EXPIRE_FACTOR 3)
set(Z_RUNTIME_MAX_TASKS 8)
# With 0, zenoh-pico's unicast read task returns "continue" when the socket
# has nothing to read (src/transport/unicast/read.c) and runs again at once.
# On the single-core ESP32-C6 that loop starved the IDLE task until the task
# watchdog fired during an idle Zenoh session. Sleep 10 ms between empty reads.
set(Z_RUNTIME_IDLE_READ_TASK_SLEEP 10)
set(Z_TRANSPORT_ACCEPT_TIMEOUT 1000)
set(Z_TRANSPORT_CONNECT_TIMEOUT 10000)
set(Z_FEATURE_UNSTABLE_API 0)
set(Z_FEATURE_CONNECTIVITY 0)
set(Z_FEATURE_MULTI_THREAD 1)
set(Z_FEATURE_PUBLICATION 1)
set(Z_FEATURE_ADVANCED_PUBLICATION 0)
set(Z_FEATURE_SUBSCRIPTION 1)
set(Z_FEATURE_ADVANCED_SUBSCRIPTION 0)
set(Z_FEATURE_QUERY 0)
set(Z_FEATURE_QUERYABLE 0)
set(Z_FEATURE_LIVELINESS 0)
set(Z_FEATURE_RAWETH_TRANSPORT 0)
set(Z_FEATURE_INTEREST 1)
set(Z_FEATURE_LINK_TCP 1)
set(Z_FEATURE_LINK_BLUETOOTH 0)
set(Z_FEATURE_LINK_WS 0)
set(Z_FEATURE_LINK_SERIAL 0)
set(Z_FEATURE_LINK_SERIAL_USB 0)
set(Z_FEATURE_LINK_TLS 0)
set(Z_FEATURE_SCOUTING 0)
set(Z_FEATURE_LINK_UDP_MULTICAST 0)
set(Z_FEATURE_LINK_UDP_UNICAST 1)
set(Z_FEATURE_MULTICAST_TRANSPORT 0)
set(Z_FEATURE_UNICAST_TRANSPORT 1)
set(Z_FEATURE_FRAGMENTATION 1)
set(Z_FEATURE_ENCODING_VALUES 1)
set(Z_FEATURE_TCP_NODELAY 1)
set(Z_FEATURE_LOCAL_SUBSCRIBER 0)
set(Z_FEATURE_LOCAL_QUERYABLE 0)
set(Z_FEATURE_SESSION_CHECK 1)
set(Z_FEATURE_BATCHING 1)
set(Z_FEATURE_BATCH_TX_MUTEX 0)
set(Z_FEATURE_BATCH_PEER_MUTEX 0)
set(Z_FEATURE_MATCHING 0)
set(Z_FEATURE_RX_CACHE 0)
set(Z_FEATURE_UNICAST_PEER 0)
set(Z_FEATURE_AUTO_RECONNECT 1)
set(Z_FEATURE_MULTICAST_DECLARATIONS 0)
set(Z_FEATURE_ADMIN_SPACE 0)
# The espidf platform profile sets no ZP_SYSTEM_PLATFORM_HEADER, so this is
# deliberately left unset and the generated header leaves it undefined.

# --- Generated headers -----------------------------------------------------
# Both zenoh-pico.h and config.h are configure_file outputs, not usable
# checked-in sources, and must exist before idf_component_register.
foreach(template IN ITEMS
    "${AXOLOTY_ZENOH_PICO_DIR}/include/zenoh-pico.h.in"
    "${AXOLOTY_ZENOH_PICO_DIR}/include/zenoh-pico/config.h.in"
)
    if(NOT EXISTS "${template}")
        message(FATAL_ERROR
            "zenoh-pico wrapper assumption is wrong: ${template} is missing. "
            "The pinned tree layout changed; reconcile this wrapper before building."
        )
    endif()
endforeach()

set(AXOLOTY_ZENOH_PICO_GENERATED_INCLUDE "${CMAKE_CURRENT_BINARY_DIR}/include")
file(MAKE_DIRECTORY "${AXOLOTY_ZENOH_PICO_GENERATED_INCLUDE}/zenoh-pico")
configure_file(
    "${AXOLOTY_ZENOH_PICO_DIR}/include/zenoh-pico.h.in"
    "${AXOLOTY_ZENOH_PICO_GENERATED_INCLUDE}/zenoh-pico.h" @ONLY
)
configure_file(
    "${AXOLOTY_ZENOH_PICO_DIR}/include/zenoh-pico/config.h.in"
    "${AXOLOTY_ZENOH_PICO_GENERATED_INCLUDE}/zenoh-pico/config.h" @ONLY
)

# --- Sources ---------------------------------------------------------------
# Mirrors the upstream file(GLOB_RECURSE ...) sets, the explicit additions,
# and the espidf platform source list. Compiled sources are internally guarded
# by their Z_FEATURE_* config, so the full set is correct for the profile.
set(AXOLOTY_ZENOH_PICO_SOURCES "")
foreach(pattern IN ITEMS
    "src/api/*.c"
    "src/collections/*.c"
    "src/net/*.c"
    "src/protocol/*.c"
    "src/runtime/*.c"
    "src/session/*.c"
    "src/transport/*.c"
    "src/utils/*.c"
    "src/system/common/*.c"
    "src/link/config/*.c"
    "src/link/multicast/*.c"
    "src/link/unicast/*.c"
    "src/link/transport/common/*.c"
)
    file(GLOB_RECURSE _globbed "${AXOLOTY_ZENOH_PICO_DIR}/${pattern}")
    list(APPEND AXOLOTY_ZENOH_PICO_SOURCES ${_globbed})
endforeach()
list(APPEND AXOLOTY_ZENOH_PICO_SOURCES
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/link.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/endpoint.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/tcp/address.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/udp/address.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/upper/serial_protocol.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/upper/tls_stream.c"
    "${CMAKE_CURRENT_LIST_DIR}/executor_task.c"
    "${CMAKE_CURRENT_LIST_DIR}/transport_lock.c"
    "${CMAKE_CURRENT_LIST_DIR}/tcp_deadline.c"
    # cmake/platforms/espidf.cmake
    "${AXOLOTY_ZENOH_PICO_DIR}/src/system/espidf/system.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/system/socket/esp32.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/tcp/tcp_esp32.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/udp/udp_esp32.c"
    "${AXOLOTY_ZENOH_PICO_DIR}/src/link/transport/serial/uart_espidf.c"
)
list(REMOVE_DUPLICATES AXOLOTY_ZENOH_PICO_SOURCES)
foreach(source IN LISTS AXOLOTY_ZENOH_PICO_SOURCES)
    if(NOT EXISTS "${source}")
        message(FATAL_ERROR "zenoh-pico source listed but missing: ${source}")
    endif()
endforeach()

idf_component_register(
    SRCS ${AXOLOTY_ZENOH_PICO_SOURCES}
    INCLUDE_DIRS
        "${AXOLOTY_ZENOH_PICO_GENERATED_INCLUDE}"
        "${AXOLOTY_ZENOH_PICO_DIR}/include"
        # transport_lock.h, for the facade backend.
        "${CMAKE_CURRENT_LIST_DIR}"
    # Public, not private: zenoh-pico's espidf platform header includes
    # driver/uart.h, so every component that includes a zenoh-pico header needs
    # the driver include path. The v1 feature profile disables serial links and
    # still requires the driver for exactly this reason.
    REQUIRES esp_driver_uart
)

# These definitions select the platform profile inside zenoh-pico's own headers,
# so they must be PUBLIC: a component that includes zenoh-pico.h (the Zenoh
# facade backend) has to see the same platform and standard selection as the
# compiled library. A PRIVATE definition here compiles the library and leaves
# every consumer on "#error Unknown platform".
target_compile_definitions(${COMPONENT_LIB} PUBLIC
    ZENOH_ESPIDF
    ZENOH_C_STANDARD=11
    Z_BUILD_LOG=0
)

# The production configuration builds at -Os, where GCC 14 reports
# `sleeping_idx` in `_z_executor_get_next_fut` as maybe uninitialized. It is a
# false positive: the queue pop that writes it follows a non-empty peek, and the
# compiler cannot see that across the call. Keep the warning for this one file
# of pinned upstream source, without failing the build on it. zenoh-pico 1.10.2
# initializes the variable, so this option can go in a change of its own.
set_source_files_properties("${AXOLOTY_ZENOH_PICO_DIR}/src/runtime/executor.c"
    PROPERTIES COMPILE_OPTIONS "-Wno-error=maybe-uninitialized"
)

# One lock covers every use and every replacement of a session's transport.
include("${CMAKE_CURRENT_LIST_DIR}/transport_lock.cmake")
axoloty_zenoh_pico_lock_transport("${AXOLOTY_ZENOH_PICO_DIR}")

include("${CMAKE_CURRENT_LIST_DIR}/../../cmake/publishing.cmake")
if(AXOLOTY_EXPERIMENTAL_PUBLISHING STREQUAL "both")
    set_source_files_properties("${CMAKE_CURRENT_LIST_DIR}/transport_lock.c"
        PROPERTIES COMPILE_DEFINITIONS AXOLOTY_BACKGROUND_PUBLISH=1)
endif()

# Only the executor joins a copy of an inline task. Redirect its two calls
# and their prototypes together. Other zenoh-pico task users own their
# task differently, so the component-wide definitions must stay unchanged.
set_source_files_properties("${AXOLOTY_ZENOH_PICO_DIR}/src/runtime/background_executor.c"
    PROPERTIES COMPILE_DEFINITIONS
    "_z_task_init=axoloty_executor_task_init;_z_task_join=axoloty_executor_task_join"
)

# The sensor-node engineering probes count executor spins and register the
# executor task. The wrapper is a probe source, so this component's own sources
# stay unchanged. See cmake/sensor-probes.cmake.
include("${CMAKE_CURRENT_LIST_DIR}/../../cmake/sensor-probes.cmake")
# Private pressure experiment only. Keep the release and ordinary probe
# images on the pinned socket policy. Use a fresh build tree for each arm.
if("$ENV{AXOLOTY_PROBE_SEND_TIMEOUT}" STREQUAL "1")
    if(NOT AXOLOTY_SENSOR_PROBES)
        message(FATAL_ERROR "AXOLOTY_PROBE_SEND_TIMEOUT requires AXOLOTY_SENSOR_PROBES")
    endif()
    set_property(SOURCE "${CMAKE_CURRENT_LIST_DIR}/tcp_deadline.c"
        APPEND PROPERTY COMPILE_DEFINITIONS "AXOLOTY_PROBE_SEND_TIMEOUT=1")
elseif(NOT "$ENV{AXOLOTY_PROBE_SEND_TIMEOUT}" MATCHES "^(0)?$")
    message(FATAL_ERROR "AXOLOTY_PROBE_SEND_TIMEOUT must be 0 or 1")
endif()
if(AXOLOTY_SENSOR_PROBES)
    set_property(SOURCE "${AXOLOTY_ZENOH_PICO_DIR}/src/runtime/background_executor.c"
        APPEND PROPERTY COMPILE_DEFINITIONS "_z_executor_spin=axoloty_probe_spin")
    target_sources(${COMPONENT_LIB} PRIVATE "${AXOLOTY_SENSOR_PROBE_DIR}/executor_probe.c")
    set_property(SOURCE "${AXOLOTY_SENSOR_PROBE_DIR}/executor_probe.c"
        APPEND PROPERTY INCLUDE_DIRECTORIES "${AXOLOTY_SENSOR_PROBE_DIR}")
endif()
