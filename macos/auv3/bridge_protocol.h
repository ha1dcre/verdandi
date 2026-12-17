/*
 * bridge_protocol.h
 *
 * UDP on 127.0.0.1 between the norns AUv3 (in the DAW) and auv3_bridge (a jack client next
 * to norns). the AU sends fixed blocks of the DAW's input, numbered by seq (block seq starts
 * at DAW frame seq * NB_BLOCK); the bridge answers each block with as many frames of norns'
 * output. the answer to block seq is norns' reaction to the DAW input `latency` frames
 * earlier: the bridge keeps that distance fixed (see bridge_core.h), so the AU can report an
 * exact latency to the host. MIDI from the DAW travels as raw bytes. one machine, so native
 * byte order. AU and bridge ship in the same app, so a new magic is enough for a new layout.
 */

#pragma once

#include <stdint.h>

#define NB_MAGIC 0x4e524e32u // 'NRN2'
#define NB_PORT 10200        // bridge port on 127.0.0.1 (env NORNS_AUV3_PORT)
#define NB_BLOCK 128         // frames per audio packet
#define NB_CHANNELS 2
#define NB_MAX_MIDI 1024

enum {
    NB_AUDIO = 1, // AU -> bridge: DAW input; bridge -> AU: norns output (same seq, same frames)
    NB_MIDI = 2,  // AU -> bridge: raw MIDI bytes (count in frames)
    NB_BYE = 3,   // AU -> bridge: stopped rendering
};

// host transport bits in nb_header_t.flags (AU -> bridge)
#define NB_HOST_TEMPO 1u   // tempo and beat are valid
#define NB_HOST_PLAYING 2u // the host transport is running
// bridge -> AU
#define NB_SETTLED 0x100u // the bridge runs steadily: answers missing from now on are dropouts

typedef struct {
    uint32_t magic;
    uint16_t type;
    uint16_t frames;      // audio frames, or MIDI byte count
    uint32_t seq;         // audio: block number (first frame = seq * NB_BLOCK)
    uint32_t sample_rate; // DAW sample rate (audio packets)
    uint16_t daw_block;   // AU -> bridge: largest render call of the host so far (frames)
    uint16_t margin;      // AU -> bridge: safety buffer setting (frames); echoed back
    uint32_t latency;     // bridge -> AU: block seq answers the input of seq*NB_BLOCK - latency
    uint32_t flags;       // AU -> bridge: NB_HOST_*
    uint32_t underruns;   // bridge -> AU: dropouts since the AU connected
    double tempo;         // AU -> bridge: host tempo, bpm
    double beat;          // AU -> bridge: host beat at the first frame of this block
} nb_header_t;

// audio payload: NB_CHANNELS planar float blocks of `frames` samples
#define NB_AUDIO_BYTES(frames) ((frames) * NB_CHANNELS * (int)sizeof(float))
#define NB_MAX_PACKET ((int)sizeof(nb_header_t) + NB_AUDIO_BYTES(NB_BLOCK) + NB_MAX_MIDI)

// safety buffer choices (frames), the AU's "buffer" parameter indexes this list
#define NB_MARGINS {64, 128, 256, 512, 1024, 2048}
#define NB_N_MARGINS 6
#define NB_DEFAULT_MARGIN_INDEX 2
