/*
 * bridge_core.h
 *
 * the clock crossing between the DAW (blocks of NB_BLOCK frames, arriving in bursts from the
 * AU) and jack (one period per process cycle). no jack or socket calls here, so a test can
 * drive it with simulated clocks (macos/tests/bridge_core_test.c).
 *
 * one fixed distance: the answer to DAW frame p carries norns' output for DAW input frame
 * p - latency, whatever the clocks do. jack reads the DAW input at a fractional position x
 * (cubic interpolation, so DAW and jack rates may differ and drift); norns' output of the same
 * jack frame goes to x + latency. a slow control loop moves x to keep the capture fill in the
 * middle of its safe range; it never changes the distance. a late packet or a late jack cycle
 * costs a dropout (counted), never a shift in time.
 *
 *   latency = DAW block + jack period + graph delay (both in DAW frames) + safety margin + 16
 *
 * the graph delay: the bridge feeds crone and listens to crone, a loop in jack's graph, so
 * jack hands crone's output to the bridge one period late (bc_create's graph_delay).
 *
 * threads: bc_daw_block from one thread (the UDP loop), bc_jack_cycle from the jack process
 * callback. a bc_t is configured once; a new configuration means a new bc_t.
 */

#pragma once

#include <stdint.h>

#include "bridge_protocol.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct bc bc_t;

// host transport for one DAW block (from the AU header)
typedef struct {
    uint32_t flags; // NB_HOST_*
    double tempo;   // bpm
    double beat;    // beat at the block's first frame
} bc_host_t;

// the host clock as seen from jack: `beat` belongs to jack frame `jack_frame`
typedef struct {
    uint32_t jack_frame;
    uint32_t flags; // NB_HOST_*
    double beat;
    double tempo;
} bc_clock_t;

bc_t *bc_create(double daw_rate, double jack_rate, uint32_t jack_period, uint32_t graph_delay, uint32_t daw_block,
                uint32_t margin);
void bc_destroy(bc_t *bc);

// distance between a DAW input frame and the answer that carries norns' reaction to it
uint32_t bc_latency(const bc_t *bc);
// dropouts since the start settled (a few tenths of a second after the first block)
uint32_t bc_underruns(const bc_t *bc);
int bc_settled(const bc_t *bc);
// the dropouts split: DAW input missing when jack read it / answer missing when a packet came
void bc_underruns_split(const bc_t *bc, uint32_t *capture, uint32_t *answer);

// UDP thread: one DAW block of NB_BLOCK frames starting at DAW frame `pos`, arrived at jack
// frame `now` (jack_frame_time); fills `out` with the answer for the same frames
void bc_daw_block(bc_t *bc, int64_t pos, uint32_t now, const float *const in[NB_CHANNELS],
                  float *const out[NB_CHANNELS], const bc_host_t *host);

// jack thread: one process cycle of n frames starting at jack frame `jack_frame`; `to` is
// the DAW input for crone, `from` is crone's output for the DAW
void bc_jack_cycle(bc_t *bc, uint32_t jack_frame, float *const to[NB_CHANNELS], const float *const from[NB_CHANNELS],
                   uint32_t n);

// latest host clock seen by jack; returns 0 until the first DAW block with a tempo
int bc_clock(bc_t *bc, bc_clock_t *out);

// for tests and NORNS_AUV3_DEBUG: the capture fill the control loop aims at, the current
// resampling step, the smoothed fill it sees (approximate when read from another thread)
double bc_target_fill(const bc_t *bc);
double bc_step(const bc_t *bc);
double bc_fill(const bc_t *bc);

#ifdef __cplusplus
}
#endif
