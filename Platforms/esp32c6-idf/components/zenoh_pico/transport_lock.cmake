# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# The zenoh-pico calls that transport_lock.c and tcp_deadline.c replace, one source file at a time.
# A definition renames the call and its prototype together. zenoh-pico itself is
# unmodified, and its other files keep the original functions.
#
# Kept in its own file so that the host contract suite builds zenoh-pico with
# exactly the firmware's redirects. Call this from the directory whose
# CMakeLists.txt creates the zenoh-pico target, because source file properties
# apply to that directory only.

function(axoloty_zenoh_pico_lock_transport zenoh_pico_dir)
    # Every message that an API call sends, and the cache update that follows it.
    set_source_files_properties("${zenoh_pico_dir}/src/net/primitives.c" PROPERTIES COMPILE_DEFINITIONS
        "_z_send_n_msg=axoloty_transport_send;_z_cache_declaration=axoloty_transport_declaration_done;_z_prune_declaration=axoloty_transport_declaration_done"
    )
    # The task that replaces a failed transport.
    set_source_files_properties("${zenoh_pico_dir}/src/transport/unicast/lease.c" PROPERTIES COMPILE_DEFINITIONS
        "_z_client_reopen_task_fn=axoloty_transport_reopen"
    )
    # Both initial open and reopen. Established reads use the ordinary
    # _z_tcp_read on the socket configured here.
    set_source_files_properties("${zenoh_pico_dir}/src/net/session.c" PROPERTIES COMPILE_DEFINITIONS
        "_z_new_transport=axoloty_new_transport"
    )
    set_source_files_properties("${zenoh_pico_dir}/src/link/unicast/tcp.c" PROPERTIES COMPILE_DEFINITIONS
        "_z_tcp_open=axoloty_tcp_open;_z_tcp_read_exact=axoloty_tcp_read_exact"
    )
    # The writer of one encoded batch. This renames zenoh-pico's definition, so
    # that every caller reaches the one in transport_lock.c, which retires a
    # stream after a write that may be partial.
    set_source_files_properties("${zenoh_pico_dir}/src/link/link.c" PROPERTIES COMPILE_DEFINITIONS
        "_z_link_send_wbuf=axoloty_replaced_link_send_wbuf"
    )
endfunction()
