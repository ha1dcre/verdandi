#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "clock.h"
#include "clock_host.h"
#include "jack_client.h"

// a jump of the host's beat (a locate, a loop) bigger than this reschedules the syncs
#define JUMP_BEATS 0.01
// no message for this long: the plugin is gone
#define TIMEOUT_S 1.0
// how far back a host start still catches a sync boundary
#define START_GRACE_S 0.05

static clock_reference_t clock_host_reference;
static pthread_t clock_host_thread;
static pthread_mutex_t clock_host_lock;
static int clock_host_state = 0; // CLOCK_HOST_* of the last message
static double clock_host_tempo = 120;

void clock_host_init(void) {
    pthread_mutex_init(&clock_host_lock, NULL);
    clock_reference_init(&clock_host_reference);
    clock_update_source_reference(&clock_host_reference, 0, 60.0 / clock_host_tempo);
}

static void set_reference(double beat, double tempo) {
    clock_update_source_reference(&clock_host_reference, beat, 60.0 / tempo);
}

void clock_host_handle(const clock_host_msg_t *m, uint32_t now_frame) {
    pthread_mutex_lock(&clock_host_lock);
    int was = clock_host_state;
    int now_state = (m->flags & CLOCK_HOST_CONNECTED) ? (int)m->flags : 0;
    bool tempo_ok = isfinite(m->tempo) && m->tempo >= 1 && m->tempo <= 999 && isfinite(m->beat);
    if (tempo_ok) {
        clock_host_tempo = m->tempo;
    }
    double current = clock_get_reference_beat(&clock_host_reference);

    if ((now_state & CLOCK_HOST_PLAYING) && tempo_ok) {
        // the message's beat, carried forward to now
        double late_s = (double)(int32_t)(now_frame - m->jack_frame) / jack_sample_rate;
        double beat = m->beat + late_s * m->tempo / 60.0;
        set_reference(beat, m->tempo);
        if (!(was & CLOCK_HOST_PLAYING)) {
            // the host started: line the syncs up with its position (a sync on the start
            // beat itself still fires, this message comes a few ms after it), tell the script
            clock_reschedule_sync_events_from_source_at(CLOCK_SOURCE_HOST,
                                                        beat - START_GRACE_S * m->tempo / 60.0);
            clock_post_start_from_source(CLOCK_SOURCE_HOST);
        } else if (fabs(beat - current) > JUMP_BEATS) {
            clock_reschedule_sync_events_from_source_at(CLOCK_SOURCE_HOST, beat);
        }
    } else {
        // stopped or gone: keep running from where we are, at the host's tempo
        set_reference(current, clock_host_tempo);
        if (was & CLOCK_HOST_PLAYING) {
            clock_stop_from_source(CLOCK_SOURCE_HOST);
        }
    }
    clock_host_state = now_state;
    pthread_mutex_unlock(&clock_host_lock);
}

static void *clock_host_run(void *p) {
    (void)p;
    int port = getenv("NORNS_HOST_CLOCK_PORT") ? atoi(getenv("NORNS_HOST_CLOCK_PORT")) : CLOCK_HOST_PORT;
    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (sock < 0 || bind(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "clock_host: cannot listen on 127.0.0.1:%d, no host clock\n", port);
        if (sock >= 0) {
            close(sock);
        }
        return NULL;
    }
    struct timeval tv = {0, 250000};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    double last = 0;
    for (;;) {
        clock_host_msg_t m;
        ssize_t n = recv(sock, &m, sizeof(m), 0);
        double now = clock_get_system_time();
        if (n == (ssize_t)sizeof(m) && m.magic == CLOCK_HOST_MAGIC) {
            last = now;
            clock_host_handle(&m, jack_client_get_frame_time());
        } else if (clock_host_state != 0 && now - last > TIMEOUT_S) {
            clock_host_msg_t gone;
            memset(&gone, 0, sizeof(gone));
            clock_host_handle(&gone, jack_client_get_frame_time());
        }
    }
    return NULL;
}

void clock_host_start(void) {
    pthread_create(&clock_host_thread, NULL, &clock_host_run, NULL);
    pthread_setname_np(clock_host_thread, "clock_host");
}

double clock_host_get_beat(void) {
    return clock_get_reference_beat(&clock_host_reference);
}

double clock_host_get_tempo(void) {
    return clock_get_reference_tempo(&clock_host_reference);
}

int clock_host_get_state(void) {
    pthread_mutex_lock(&clock_host_lock);
    int s = clock_host_state;
    pthread_mutex_unlock(&clock_host_lock);
    return s;
}
