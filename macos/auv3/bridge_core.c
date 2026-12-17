/*
 * bridge_core.c: see bridge_core.h
 */

#include "bridge_core.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define RING 16384 // frames per direction, power of two
#define MASK (RING - 1)
#define HIST 4096 // jack output history: one jack period (<= 2048) + interpolation taps
#define HMASK (HIST - 1)
#define NBLK (RING / NB_BLOCK)
#define NONE INT64_MIN
#define FILL_S 0.3     // smoothing of the fill measurement
#define TAU_S 4.0      // control loop time constant
#define MAX_CORR 0.01  // the clocks never differ by more than 1 %
#define INTERP_PAD 8.0 // interpolation taps on both sides, in frames
#define SETTLE_S 0.12  // after this long, one correction of the starting point

struct bc {
    double daw_rate, jack_rate, step0;
    uint32_t latency;
    double period;        // jack period in DAW frames
    uint32_t graph_delay; // jack frames between crone's input and its output reaching us
    double nq;            // DAW burst size (whole packets)
    double lo, hi;        // safe range of the capture fill before a jack read
    double target;        // middle of it
    double smooth_target; // the same, for the smoothed fill the loop sees (see bc_jack_cycle)
    double kp, ki;

    // DAW -> jack: written by the UDP thread, read by jack
    float cap[NB_CHANNELS][RING];
    _Atomic int64_t cap_start, cap_w;
    bc_host_t host[NBLK];
    _Atomic int64_t host_tag[NBLK]; // first DAW frame of the block the slot holds

    // jack -> DAW: written by jack, read by the UDP thread
    float pb[NB_CHANNELS][RING];
    _Atomic int64_t pb_start, pb_w;

    _Atomic uint32_t underruns, under_cap, under_pb;

    // fill seen by each packet when it arrives: sum (1/16 frames) << 16 | count; jack takes it
    _Atomic int64_t fill_acc;
    // jack's read position for the UDP thread (seqlock: odd while jack writes)
    _Atomic uint32_t rd_seq;
    double rd_x, rd_step;
    uint32_t rd_frame;
    int rd_valid;

    // jack thread only
    int started;
    double x;     // DAW position of the current jack frame
    double step;  // DAW frames per jack frame
    double integ; // integral of the fill error, seconds * frames
    int64_t j;    // jack frames since start
    int64_t pb_next;
    int64_t hist_from;
    float hist[NB_CHANNELS][HIST];
    double fill_avg; // smoothed packet fill, frames
    int have_fill;
    int settled; // the starting point has been corrected once
    int64_t started_at;
    double settle_sum, settle_n; // every packet's fill until then
    _Atomic int counting;        // dropouts count from the settled start on

    // host clock as seen by jack (seqlock: odd while jack writes)
    _Atomic uint32_t clk_seq;
    int have_clk;
    bc_clock_t clk;
};

static inline float herm(float y0, float y1, float y2, float y3, float t) {
    float c1 = 0.5f * (y2 - y0);
    float c2 = y0 - 2.5f * y1 + 2.f * y2 - 0.5f * y3;
    float c3 = 0.5f * (y3 - y0) + 1.5f * (y1 - y2);
    return ((c3 * t + c2) * t + c1) * t + y1;
}

bc_t *bc_create(double daw_rate, double jack_rate, uint32_t jack_period, uint32_t graph_delay, uint32_t daw_block,
                uint32_t margin) {
    if (daw_rate <= 0 || jack_rate <= 0 || jack_period == 0 || jack_period + graph_delay > HIST - 16) {
        return NULL;
    }
    bc_t *bc = calloc(1, sizeof(*bc));
    if (bc == NULL) {
        return NULL;
    }
    bc->daw_rate = daw_rate;
    bc->jack_rate = jack_rate;
    bc->step0 = daw_rate / jack_rate;
    bc->step = bc->step0;
    bc->period = ceil(jack_period * bc->step0);
    bc->graph_delay = graph_delay;
    double graph = ceil(graph_delay * bc->step0);
    if (daw_block < NB_BLOCK) {
        daw_block = NB_BLOCK;
    }
    bc->nq = (double)((daw_block + NB_BLOCK - 1) / NB_BLOCK * NB_BLOCK);
    double lat = bc->nq + bc->period + graph + margin + 2 * INTERP_PAD;
    if (lat > RING / 2) {
        lat = RING / 2;
    }
    bc->latency = (uint32_t)lat;
    // a jack read needs the period plus the taps; a packet needs its answer written, which
    // trails the capture read by the latency minus the taps
    bc->lo = bc->period + INTERP_PAD / 2;
    bc->hi = bc->latency - graph - INTERP_PAD / 2;
    bc->target = 0.5 * (bc->lo + bc->hi);
    // each packet measures (its last frame) - (jack's read position at its arrival). averaged,
    // that sits (N - NB_BLOCK)/2 below the top of the staircase the burst leaves behind and
    // (N + NB_BLOCK)/2 above its bottom, whatever the phase between the two clocks
    bc->smooth_target = bc->target + NB_BLOCK / 2.0;
    // critically damped PI on the fill (frames) -> relative rate correction
    bc->kp = 2.0 / (daw_rate * TAU_S);
    bc->ki = 1.0 / (daw_rate * TAU_S * TAU_S);
    atomic_init(&bc->cap_start, NONE);
    atomic_init(&bc->cap_w, NONE);
    atomic_init(&bc->pb_start, NONE);
    atomic_init(&bc->pb_w, NONE);
    atomic_init(&bc->underruns, 0);
    atomic_init(&bc->under_cap, 0);
    atomic_init(&bc->under_pb, 0);
    atomic_init(&bc->counting, 0);
    atomic_init(&bc->clk_seq, 0);
    atomic_init(&bc->fill_acc, 0);
    atomic_init(&bc->rd_seq, 0);
    for (int i = 0; i < NBLK; i++) {
        atomic_init(&bc->host_tag[i], NONE);
    }
    return bc;
}

void bc_destroy(bc_t *bc) {
    free(bc);
}

uint32_t bc_latency(const bc_t *bc) {
    return bc->latency;
}

int bc_settled(const bc_t *bc) {
    return atomic_load_explicit(&((bc_t *)bc)->counting, memory_order_relaxed);
}

uint32_t bc_underruns(const bc_t *bc) {
    return atomic_load_explicit(&((bc_t *)bc)->underruns, memory_order_relaxed);
}

void bc_underruns_split(const bc_t *bc, uint32_t *capture, uint32_t *answer) {
    *capture = atomic_load_explicit(&((bc_t *)bc)->under_cap, memory_order_relaxed);
    *answer = atomic_load_explicit(&((bc_t *)bc)->under_pb, memory_order_relaxed);
}

double bc_target_fill(const bc_t *bc) {
    return bc->target;
}

double bc_step(const bc_t *bc) {
    return bc->step;
}

double bc_fill(const bc_t *bc) {
    return bc->fill_avg - (bc->smooth_target - bc->target);
}

static int64_t block_of(int64_t pos) {
    return pos >= 0 ? pos / NB_BLOCK : -((-pos + NB_BLOCK - 1) / NB_BLOCK);
}

// jack's read position at jack frame `now`, from the UDP thread
static int read_position(bc_t *bc, uint32_t now, double *x) {
    for (int tries = 0; tries < 8; tries++) {
        uint32_t s1 = atomic_load_explicit(&bc->rd_seq, memory_order_acquire);
        if (s1 & 1) {
            continue;
        }
        int valid = bc->rd_valid;
        double x0 = bc->rd_x, step = bc->rd_step;
        uint32_t f0 = bc->rd_frame;
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&bc->rd_seq, memory_order_relaxed) == s1) {
            if (!valid) {
                return 0;
            }
            *x = x0 + (double)(int32_t)(now - f0) * step;
            return 1;
        }
    }
    return 0;
}

void bc_daw_block(bc_t *bc, int64_t pos, uint32_t now, const float *const in[NB_CHANNELS],
                  float *const out[NB_CHANNELS], const bc_host_t *host) {
    int64_t w = atomic_load_explicit(&bc->cap_w, memory_order_relaxed); // this thread writes it
    if (w == NONE) {
        atomic_store_explicit(&bc->cap_start, pos, memory_order_release);
        w = pos;
    } else if (pos > w) {
        // lost packets: silence in their place
        int64_t from = pos - w > RING ? pos - RING : w;
        for (int c = 0; c < NB_CHANNELS; c++) {
            for (int64_t i = from; i < pos; i++) {
                bc->cap[c][i & MASK] = 0;
            }
        }
    }
    if (pos + NB_BLOCK > w - RING / 2) {
        for (int c = 0; c < NB_CHANNELS; c++) {
            for (int i = 0; i < NB_BLOCK; i++) {
                bc->cap[c][(pos + i) & MASK] = in[c][i];
            }
        }
        if (host != NULL) {
            int64_t slot = block_of(pos) & (NBLK - 1);
            atomic_store_explicit(&bc->host_tag[slot], NONE, memory_order_relaxed);
            atomic_thread_fence(memory_order_release);
            bc->host[slot] = *host;
            atomic_store_explicit(&bc->host_tag[slot], pos, memory_order_release);
        }
        if (pos + NB_BLOCK > w) {
            atomic_store_explicit(&bc->cap_w, pos + NB_BLOCK, memory_order_release);
        }
        double x;
        if (read_position(bc, now, &x)) {
            double e = (double)(pos + NB_BLOCK) - x;
            if (e > -RING && e < RING) {
                atomic_fetch_add_explicit(&bc->fill_acc, ((int64_t)lrint(e * 16) << 16) + 1, memory_order_relaxed);
            }
        }
    }

    int64_t pw = atomic_load_explicit(&bc->pb_w, memory_order_acquire);
    int64_t ps = atomic_load_explicit(&bc->pb_start, memory_order_acquire);
    int late = 0;
    for (int i = 0; i < NB_BLOCK; i++) {
        int64_t q = pos + i;
        if (ps != NONE && q >= ps && q < pw && q > pw - RING / 2) {
            for (int c = 0; c < NB_CHANNELS; c++) {
                out[c][i] = bc->pb[c][q & MASK];
            }
        } else {
            for (int c = 0; c < NB_CHANNELS; c++) {
                out[c][i] = 0;
            }
            if (ps != NONE && q >= pw) {
                late = 1;
            }
        }
    }
    if (late && atomic_load_explicit(&bc->counting, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&bc->underruns, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&bc->under_pb, 1, memory_order_relaxed);
    }
}

static void publish_clock(bc_t *bc, uint32_t jack_frame) {
    if (bc->x < 0) {
        return;
    }
    int64_t i = (int64_t)floor(bc->x);
    int64_t blk = block_of(i) * NB_BLOCK;
    int64_t slot = block_of(i) & (NBLK - 1);
    int64_t tag = atomic_load_explicit(&bc->host_tag[slot], memory_order_acquire);
    if (tag != blk) {
        return;
    }
    bc_host_t h = bc->host[slot];
    atomic_thread_fence(memory_order_acquire);
    if (atomic_load_explicit(&bc->host_tag[slot], memory_order_relaxed) != tag || !(h.flags & NB_HOST_TEMPO) ||
        h.tempo <= 0) {
        return;
    }
    double beat = h.beat;
    if (h.flags & NB_HOST_PLAYING) {
        beat += (bc->x - (double)blk) / bc->daw_rate * h.tempo / 60.0;
    }
    uint32_t s = atomic_load_explicit(&bc->clk_seq, memory_order_relaxed);
    atomic_store_explicit(&bc->clk_seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    bc->clk.jack_frame = jack_frame;
    bc->clk.flags = h.flags;
    bc->clk.beat = beat;
    bc->clk.tempo = h.tempo;
    bc->have_clk = 1;
    atomic_store_explicit(&bc->clk_seq, s + 2, memory_order_release);
}

int bc_clock(bc_t *bc, bc_clock_t *out) {
    for (int tries = 0; tries < 8; tries++) {
        uint32_t s1 = atomic_load_explicit(&bc->clk_seq, memory_order_acquire);
        if (s1 & 1) {
            continue;
        }
        int have = bc->have_clk;
        bc_clock_t c = bc->clk;
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&bc->clk_seq, memory_order_relaxed) == s1) {
            if (have) {
                *out = c;
            }
            return have;
        }
    }
    return 0;
}

void bc_jack_cycle(bc_t *bc, uint32_t jack_frame, float *const to[NB_CHANNELS], const float *const from[NB_CHANNELS],
                   uint32_t n) {
    int64_t w = atomic_load_explicit(&bc->cap_w, memory_order_acquire);
    int64_t cs = atomic_load_explicit(&bc->cap_start, memory_order_acquire);
    if (w == NONE || n == 0 || n > HIST - 16) {
        for (int c = 0; c < NB_CHANNELS; c++) {
            memset(to[c], 0, n * sizeof(float));
        }
        return;
    }
    if (!bc->started) {
        bc->started = 1;
        bc->x = (double)w - bc->target;
        bc->pb_next = (int64_t)ceil(bc->x + bc->latency);
        bc->hist_from = bc->j;
        bc->started_at = bc->j;
        bc->settled = 0;
        bc->settle_sum = bc->settle_n = 0;
        bc->have_fill = 0;
        atomic_store_explicit(&bc->fill_acc, 0, memory_order_relaxed);
        atomic_store_explicit(&bc->pb_start, bc->pb_next, memory_order_release);
        atomic_store_explicit(&bc->pb_w, bc->pb_next, memory_order_release);
    }

    double dt = n / bc->jack_rate;
    double fill = (double)w - bc->x;
    int64_t acc = atomic_exchange_explicit(&bc->fill_acc, 0, memory_order_relaxed);
    if (fill < 0 || fill > bc->latency + bc->nq) {
        // one side stalled (a paused host, a blocked jack): start over around the middle.
        // x + latency still marks the answer, so the latency stays what the host was told.
        bc->x = (double)w - bc->target;
        bc->have_fill = 0;
        acc = 0;
    }
    int64_t count = acc & 0xffff;
    if (count > 0) {
        double mean = (double)((acc - count) >> 16) / 16.0 / (double)count;
        bc->settle_sum += mean * count;
        bc->settle_n += count;
        if (!bc->have_fill) {
            bc->fill_avg = mean;
            bc->have_fill = 1;
        } else {
            bc->fill_avg += (mean - bc->fill_avg) * fmin(1.0, dt / FILL_S);
        }
    }
    double err = bc->have_fill ? bc->fill_avg - bc->smooth_target : 0;
    if (!bc->settled && bc->settle_n > 0 && (bc->j - bc->started_at) > SETTLE_S * bc->jack_rate) {
        // the first read position came from one look at a bursty fill; the packets have
        // measured it properly by now: move there at once instead of drifting for seconds
        // (the first moments after connecting). x + latency keeps marking the answer.
        double off = bc->settle_sum / bc->settle_n - bc->smooth_target;
        bc->settled = 1;
        bc->x += off;
        bc->fill_avg = bc->smooth_target;
        err = 0;
    } else if (bc->settled == 1 && (bc->j - bc->started_at) > 2 * SETTLE_S * bc->jack_rate) {
        bc->settled = 2;
        atomic_store_explicit(&bc->counting, 1, memory_order_relaxed);
    }
    double corr = bc->kp * err + bc->ki * (bc->integ + err * dt);
    if (corr > MAX_CORR) {
        corr = MAX_CORR;
    } else if (corr < -MAX_CORR) {
        corr = -MAX_CORR;
    } else {
        bc->integ += err * dt; // no wind-up while clamped
    }
    bc->step = bc->step0 * (1.0 + corr);

    publish_clock(bc, jack_frame);

    uint32_t rs = atomic_load_explicit(&bc->rd_seq, memory_order_relaxed);
    atomic_store_explicit(&bc->rd_seq, rs + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    bc->rd_x = bc->x;
    bc->rd_step = bc->step;
    bc->rd_frame = jack_frame;
    bc->rd_valid = 1;
    atomic_store_explicit(&bc->rd_seq, rs + 2, memory_order_release);

    // DAW input for crone, read at x + k * step
    int late = 0;
    for (uint32_t k = 0; k < n; k++) {
        double xx = bc->x + k * bc->step;
        double fi = floor(xx);
        int64_t i = (int64_t)fi;
        float t = (float)(xx - fi);
        if (i - 1 >= cs && i + 2 < w && i - 1 > w - RING / 2) {
            for (int c = 0; c < NB_CHANNELS; c++) {
                const float *b = bc->cap[c];
                to[c][k] = herm(b[(i - 1) & MASK], b[i & MASK], b[(i + 1) & MASK], b[(i + 2) & MASK], t);
            }
        } else {
            for (int c = 0; c < NB_CHANNELS; c++) {
                to[c][k] = 0;
            }
            if (i + 2 >= w) {
                late = 1;
            }
        }
    }
    if (late && atomic_load_explicit(&bc->counting, memory_order_relaxed)) {
        atomic_fetch_add_explicit(&bc->underruns, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&bc->under_cap, 1, memory_order_relaxed);
    }

    // crone's reaction to the input of jack frame J belongs to DAW answer position
    // x(J) + latency; it reaches us graph_delay frames after J
    int64_t gd = bc->graph_delay;
    for (uint32_t k = 0; k < n; k++) {
        for (int c = 0; c < NB_CHANNELS; c++) {
            bc->hist[c][(bc->j - gd + k) & HMASK] = from[c][k];
        }
    }
    int64_t jend = bc->j + n - gd; // hist holds input frames up to here
    int64_t q = bc->pb_next;
    for (;;) {
        double jq = bc->j + ((double)q - bc->latency - bc->x) / bc->step;
        double jf = floor(jq);
        if (jf + 2 > (double)(jend - 1)) {
            break;
        }
        int64_t j0 = (int64_t)jf;
        float t = (float)(jq - jf);
        for (int c = 0; c < NB_CHANNELS; c++) {
            float y[4];
            for (int d = 0; d < 4; d++) {
                int64_t jj = j0 - 1 + d;
                y[d] = (jj >= bc->hist_from && jj > jend - HIST + 16) ? bc->hist[c][jj & HMASK] : 0.f;
            }
            bc->pb[c][q & MASK] = herm(y[0], y[1], y[2], y[3], t);
        }
        q++;
    }
    bc->pb_next = q;
    atomic_store_explicit(&bc->pb_w, q, memory_order_release);

    bc->x += n * bc->step;
    bc->j += n;
}
