/*
 * bridge_core_test.c: the AUv3 bridge's clock crossing under simulated clocks.
 *
 * a DAW renders bursts of N frames on its own (drifting) clock, the AU sends them as
 * NB_BLOCK packets with random network delay, jack runs periods of P frames with random
 * wake-up jitter, crone is a wire (output = input). checked for every scenario:
 *   - no dropouts once running
 *   - every answer frame equals the DAW input exactly bc_latency() frames earlier
 *     (sine through two cubic resamplers, so a small tolerance)
 *   - the host beat jack sees belongs to the DAW frame jack is reading
 *
 * build + run: cc -O2 -I macos/auv3 macos/tests/bridge_core_test.c macos/auv3/bridge_core.c -o /tmp/bct && /tmp/bct
 */

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bridge_core.h"

typedef struct {
    const char *name;
    double daw_rate, jack_rate;
    unsigned n, p, margin;
    double drift;      // DAW clock error (ppm / 1e6)
    double net_jitter; // seconds, max extra delay of a packet
    double jack_jitter;
    double seconds;
    int loop; // crone's output reaches the bridge one period late, as in jack's graph loop
} scenario_t;

static double urand(unsigned *s) {
    *s = *s * 1103515245u + 12345u;
    return ((*s >> 8) & 0xffffff) / (double)0x1000000;
}

#define FREQ 220.0
#define TEMPO 123.0

static double signal_at(double pos, double rate) {
    return 0.5 * sin(2 * M_PI * FREQ * pos / rate);
}

// position ramp on channel 2: cubic interpolation reproduces it exactly
static double ramp_at(double pos) {
    return fmod(pos, 65536.0) / 65536.0;
}

static int run(const scenario_t *s) {
    bc_t *bc = bc_create(s->daw_rate, s->jack_rate, s->p, s->loop ? s->p : 0, s->n, s->margin);
    if (bc == NULL) {
        printf("FAIL %s: bc_create\n", s->name);
        return 1;
    }
    unsigned seed = 1234;
    double lat = bc_latency(bc);
    double daw_period = s->n / (s->daw_rate * (1 + s->drift)); // true seconds per render
    double jack_period = s->p / s->jack_rate;

    // packets ready to arrive: (time, pos), in order
    enum { QMAX = 4096 };
    static double q_time[QMAX];
    static long long q_pos[QMAX];
    int q_head = 0, q_tail = 0;
    long long au_frames = 0, au_sent = 0;
    double last_arrival = 0;

    long long render = 0, cycle = 0;
    float inL[NB_BLOCK], inR[NB_BLOCK], outL[NB_BLOCK], outR[NB_BLOCK];
    float *to[2], *from[2];
    static float tl[4096], tr[4096], pl[4096], pr[4096];
    to[0] = tl;
    to[1] = tr;
    // crone is a wire: its output is this cycle's input, or with the loop the last cycle's
    from[0] = s->loop ? pl : tl;
    from[1] = s->loop ? pr : tr;

    double max_err = 0, max_beat_err = 0;
    long long checked = 0, beats_checked = 0;
    unsigned settle_underruns = 0;
    int settled = 0;

    for (;;) {
        double t_render = render * daw_period;
        double t_jack = cycle * jack_period + urand(&seed) * s->jack_jitter;
        double t_pkt = q_head != q_tail ? q_time[q_head] : INFINITY;
        double t = fmin(t_render, fmin(t_jack, t_pkt));
        if (t > s->seconds) {
            break;
        }
        if (!settled && t > 3.0) {
            settled = 1;
            settle_underruns = bc_underruns(bc);
        }
        if (t == t_pkt) {
            long long pos = q_pos[q_head];
            q_head = (q_head + 1) % QMAX;
            for (int i = 0; i < NB_BLOCK; i++) {
                inL[i] = (float)signal_at(pos + i, s->daw_rate);
                inR[i] = (float)ramp_at(pos + i);
            }
            bc_host_t h = {NB_HOST_TEMPO | NB_HOST_PLAYING, TEMPO, pos / s->daw_rate * TEMPO / 60.0};
            const float *in[2] = {inL, inR};
            float *out[2] = {outL, outR};
            bc_daw_block(bc, pos, (uint32_t)(int64_t)(t * s->jack_rate), in, out, &h);
            if (settled) {
                for (int i = 0; i < NB_BLOCK; i++) {
                    double want = signal_at(pos + i - lat, s->daw_rate);
                    double e = fabs(outL[i] - want);
                    if (e > max_err) {
                        max_err = e;
                    }
                    checked++;
                }
            }
        } else if (t == t_render) {
            // the AU: N new frames, sent as whole packets after a small network delay
            au_frames += s->n;
            while (au_frames - au_sent >= NB_BLOCK) {
                double at = t + 20e-6 + urand(&seed) * s->net_jitter;
                if (at < last_arrival) {
                    at = last_arrival;
                }
                last_arrival = at;
                q_time[q_tail] = at;
                q_pos[q_tail] = au_sent;
                q_tail = (q_tail + 1) % QMAX;
                au_sent += NB_BLOCK;
            }
            render++;
        } else {
            if (s->loop) {
                // last cycle's input, handed back now (before this cycle overwrites to[])
                static float ql[4096], qr[4096];
                memcpy(ql, pl, s->p * sizeof(float));
                memcpy(qr, pr, s->p * sizeof(float));
                from[0] = ql;
                from[1] = qr;
            }
            bc_jack_cycle(bc, (uint32_t)(cycle * s->p), to, (const float *const *)from, s->p);
            if (settled) {
                bc_clock_t c;
                if (bc_clock(bc, &c)) {
                    // tr[0] is the DAW position jack read at the cycle's first frame
                    double pos = tr[0] * 65536.0;
                    double want = fmod(pos / s->daw_rate * TEMPO / 60.0, 65536.0 / s->daw_rate * TEMPO / 60.0);
                    double got = fmod(c.beat, 65536.0 / s->daw_rate * TEMPO / 60.0);
                    double e = fabs(got - want);
                    // the cubic smears the ramp's wrap over its 4 taps: skip those reads
                    double at = fmod(c.beat * 60.0 / TEMPO * s->daw_rate, 65536.0);
                    if (at > 4 && at < 65532 && e > max_beat_err) {
                        max_beat_err = e;
                    }
                    beats_checked++;
                }
            }
            if (s->loop) {
                memcpy(pl, tl, s->p * sizeof(float));
                memcpy(pr, tr, s->p * sizeof(float));
            }
            cycle++;
        }
    }

    unsigned under = bc_underruns(bc) - settle_underruns;
    double want_step = s->daw_rate * (1 + s->drift) / s->jack_rate;
    double step_err = fabs(bc_step(bc) / want_step - 1);
    int fail = under != 0 || max_err > 2e-3 || checked == 0 || max_beat_err > 1e-4 || beats_checked == 0 ||
               step_err > 50e-6;
    printf("%s %-34s latency %5.0f frames (%5.1f ms)  dropouts %u  max err %.1e  beat err %.1e  step err %.0f ppm\n",
           fail ? "FAIL" : "ok  ", s->name, lat, 1000 * lat / s->daw_rate, under, max_err, max_beat_err,
           step_err * 1e6);
    bc_destroy(bc);
    return fail;
}

int main(void) {
    const scenario_t scenarios[] = {
        {"48k/48k N256 P256 +150ppm", 48000, 48000, 256, 256, 256, 150e-6, 300e-6, 300e-6, 60, 0},
        {"48k/48k N256 P256 -150ppm m64", 48000, 48000, 256, 256, 64, -150e-6, 100e-6, 100e-6, 60, 0},
        {"44.1k/48k N512 P128 -300ppm", 44100, 48000, 512, 128, 128, -300e-6, 300e-6, 300e-6, 60, 0},
        {"96k/48k N1024 P512 +80ppm", 96000, 48000, 1024, 512, 256, 80e-6, 500e-6, 300e-6, 60, 0},
        {"48k/44.1k N192 P256 0ppm", 48000, 44100, 192, 256, 128, 0, 200e-6, 200e-6, 60, 0},
        {"48k/48k N128 P64 +500ppm", 48000, 48000, 128, 64, 128, 500e-6, 200e-6, 100e-6, 60, 0},
        {"48k/48k N2048 P1024 -50ppm", 48000, 48000, 2048, 1024, 256, -50e-6, 1e-3, 500e-6, 60, 0},
        {"loop 48k/48k N256 P256 +150ppm", 48000, 48000, 256, 256, 256, 150e-6, 300e-6, 300e-6, 60, 1},
        {"loop 44.1k/48k N512 P256 -300ppm", 44100, 48000, 512, 256, 128, -300e-6, 300e-6, 300e-6, 60, 1},
    };
    int fails = 0;
    for (size_t i = 0; i < sizeof(scenarios) / sizeof(scenarios[0]); i++) {
        fails += run(&scenarios[i]);
    }
    printf(fails ? "%d scenario(s) failed\n" : "all scenarios passed\n", fails);
    return fails ? 1 : 0;
}
