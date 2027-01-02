// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// The production MQTT carrier table and the optional tail of #239. The table
// has the full length and provides no function of the tail. No carrier call
// runs here, so the entry points are stand-ins that end the test.

#include <stdio.h>
#include <stdlib.h>

#include "axoloty_carrier_v1.h"

int host_carrier_tail_tests(const axoloty_carrier_v1 *production, int expects_tail);

int32_t axoloty_mqtt_v1_supports_last_will(void *c, uint32_t *s) { (void)c; (void)s; abort(); }
int32_t axoloty_mqtt_v1_configure_last_will(void *c, const uint8_t *t, uint32_t n, const uint8_t *p, uint32_t l) {
    (void)c; (void)t; (void)n; (void)p; (void)l; abort();
}
int32_t axoloty_mqtt_v1_connect(void *c, uint32_t ms) { (void)c; (void)ms; abort(); }
int32_t axoloty_mqtt_v1_subscribe(void *c, const uint8_t *t, uint32_t n, uint32_t ms) {
    (void)c; (void)t; (void)n; (void)ms; abort();
}
int32_t axoloty_mqtt_v1_unsubscribe(void *c, const uint8_t *t, uint32_t n, uint32_t ms) {
    (void)c; (void)t; (void)n; (void)ms; abort();
}
int32_t axoloty_mqtt_v1_publish(void *c, const uint8_t *t, uint32_t n, const uint8_t *p, uint32_t l) {
    (void)c; (void)t; (void)n; (void)p; (void)l; abort();
}
int32_t axoloty_mqtt_v1_poll_one_event(void *c, uint8_t *t, uint32_t n, uint32_t *a, uint8_t *p, uint32_t m,
                                       uint32_t *b) {
    (void)c; (void)t; (void)n; (void)a; (void)p; (void)m; (void)b; abort();
}
int32_t axoloty_mqtt_v1_wait_for_reconnect(void *c, uint32_t ms) { (void)c; (void)ms; abort(); }
int32_t axoloty_mqtt_v1_wait_for_loopback(void *c, uint32_t ms) { (void)c; (void)ms; abort(); }
int32_t axoloty_mqtt_v1_disconnect(void *c) { (void)c; abort(); }
int axoloty_network_copy_topic(unsigned char *b, int n) { (void)b; (void)n; abort(); }
int axoloty_network_copy_payload(unsigned char *b, int n) { (void)b; (void)n; abort(); }

int main(void) {
    const axoloty_carrier_v1 *table = axoloty_carrier_get_v1();
    if (!host_carrier_tail_tests(table, 0)) {
        fputs("MQTT carrier table: the optional tail vectors failed\n", stderr);
        return 1;
    }
    // The v1 functions an MQTT caller depends on are all still there.
    if (!axoloty_carrier_v1_validate_requirements(table, table->capabilities, (UINT64_C(1) << 11) - 1)) {
        fputs("MQTT carrier table: a v1 function is missing\n", stderr);
        return 1;
    }
    puts("PASS MQTT carrier table: full length, v1 functions present, optional tail absent");
    return 0;
}
