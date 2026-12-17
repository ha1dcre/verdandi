#pragma once

// the "host" clock source: the tempo and beat of the DAW that runs the Verdandi AUv3.
// auv3_bridge (macos/auv3) sends one message every few ms while the plugin renders: the
// host's beat at a jack frame, measured on the DAW input norns is hearing at that frame. so
// whatever norns plays on a beat comes back into the DAW on that beat once the host has
// compensated the plugin's latency.

#include <stdint.h>

#define CLOCK_HOST_MAGIC 0x4e524843u // 'NRHC'
#define CLOCK_HOST_PORT 10202        // UDP on 127.0.0.1 (env NORNS_HOST_CLOCK_PORT)

#define CLOCK_HOST_CONNECTED 1u // a plugin is rendering
#define CLOCK_HOST_PLAYING 2u   // the host's transport runs

typedef struct {
    uint32_t magic;
    uint32_t jack_frame; // jack_frame_time the beat belongs to
    double beat;
    double tempo;   // bpm
    uint32_t flags; // CLOCK_HOST_*
    uint32_t reserved;
} clock_host_msg_t;

#ifdef __cplusplus
extern "C" {
#endif

void clock_host_init(void);
void clock_host_start(void);
double clock_host_get_beat(void);
double clock_host_get_tempo(void);
// for the lua side: 1 while a plugin is rendering, 2 while its host also plays
int clock_host_get_state(void);
// apply one message (the receiving thread calls this; tests call it directly)
void clock_host_handle(const clock_host_msg_t *m, uint32_t now_frame);

#ifdef __cplusplus
}
#endif
