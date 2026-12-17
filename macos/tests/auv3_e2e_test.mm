// auv3_e2e_test.mm: the AUv3's audio path end to end, in real time, without a DAW.
//
// a separate jack server (dummy driver) runs the real auv3_bridge; this program is both the
// "DAW" (it drives the plugin's own Bridge class from NornsAU.mm with render calls on a timer)
// and "crone" (a jack client whose output is its input). clicks go in; each must come out
// exactly the latency the plugin reports to the host later. the host clock messages for
// matron are checked too (tempo, transport, beats that advance at the tempo).
//
// run: macos/tests/auv3_e2e_test.sh (builds this, starts jackd + auv3_bridge on spare ports)

#include "../auv3/NornsAU.mm"

#include <jack/jack.h>
#include <math.h>
#include <stdio.h>

#include "clock_host.h"

static jack_port_t *crone_in[2], *crone_out[2];

static int crone_process(jack_nframes_t n, void *arg) {
    (void)arg;
    for (int c = 0; c < 2; c++) {
        memcpy(jack_port_get_buffer(crone_out[c], n), jack_port_get_buffer(crone_in[c], n), n * sizeof(float));
    }
    return 0;
}

struct ClockLog {
    std::atomic<int> count{0}, playing{0};
    double first_beat = 0, last_beat = 0, tempo = 0;
    uint32_t first_frame = 0, last_frame = 0;
};

static void listen_clock(int port, ClockLog *log, std::atomic<bool> *run) {
    int sock = socket(AF_INET, SOCK_DGRAM, 0);
    sockaddr_in addr = {};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    bind(sock, (sockaddr *)&addr, sizeof(addr));
    timeval tv = {0, 100000};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    while (*run) {
        clock_host_msg_t m;
        if (recv(sock, &m, sizeof(m), 0) == sizeof(m) && m.magic == CLOCK_HOST_MAGIC && (m.flags & CLOCK_HOST_CONNECTED)) {
            if (log->count == 0) {
                log->first_beat = m.beat;
                log->first_frame = m.jack_frame;
            }
            log->last_beat = m.beat;
            log->last_frame = m.jack_frame;
            log->tempo = m.tempo;
            if (m.flags & CLOCK_HOST_PLAYING) {
                log->playing++;
            }
            log->count++;
        }
    }
    close(sock);
}

static int run(double rate, uint32_t block, int margin_index, int au_port, int clock_port) {
    const double seconds = 8, tempo = 123;
    const long total = (long)(seconds * rate);
    std::vector<float> in((size_t)total + block), out((size_t)total + block);
    const long click_every = (long)(rate * 0.37), click_at = 1000;
    for (long p = click_at; p < total; p += click_every) {
        in[(size_t)p] = 0.9f;
    }

    ClockLog log;
    std::atomic<bool> listening{true};
    std::thread clock_thread(listen_clock, clock_port, &log, &listening);

    Bridge bridge;
    bridge.setMarginIndex(margin_index);
    bridge.start(rate, block, (uint16_t)au_port);
    make_realtime(block / rate); // a DAW renders on an audio thread
    auto t0 = std::chrono::steady_clock::now();
    std::vector<float> scratch(block);
    for (long pos = 0; pos + (long)block <= total; pos += block) {
        auto due = t0 + std::chrono::duration<double>(pos / rate);
        std::this_thread::sleep_until(due);
        double beat = pos / rate * tempo / 60.0;
        bridge.process(&in[(size_t)pos], &in[(size_t)pos], &out[(size_t)pos], scratch.data(), block,
                       NB_HOST_TEMPO | NB_HOST_PLAYING, tempo, beat);
    }
    uint32_t latency = bridge.latencyFrames();
    uint32_t underruns = bridge.underruns();
    bridge.stop();
    listening = false;
    clock_thread.join();

    // every click after the first 2 s, found again `latency` frames later
    int found = 0, wrong = 0;
    long worst = 0;
    for (long p = click_at; p + (long)latency + 8 < total; p += click_every) {
        if (p < 2 * rate) {
            continue;
        }
        long best = -1;
        float peak = 0;
        for (long q = p; q < p + 2 * (long)latency + 4096 && q < total; q++) {
            if (fabsf(out[(size_t)q]) > peak) {
                peak = fabsf(out[(size_t)q]);
                best = q;
            }
        }
        long d = best - p - (long)latency;
        if (peak > 0.3f && labs(d) <= 1) {
            found++;
        } else {
            wrong++;
        }
        if (labs(d) > worst) {
            worst = labs(d);
        }
    }

    double frames = (double)(int32_t)(log.last_frame - log.first_frame);
    double slope = frames > 0 ? (log.last_beat - log.first_beat) / (frames / 48000.0) * 60.0 : 0;
    bool clock_ok = log.count > 100 && log.playing == log.count && fabs(log.tempo - tempo) < 1e-6 &&
                    fabs(slope - tempo) < 0.5;
    bool ok = found > 5 && wrong == 0 && underruns == 0 && clock_ok;
    printf("%s %.0f Hz, host block %u, safety %u: latency %u frames (%.1f ms), clicks %d ok / %d off (worst %ld), "
           "dropouts %u, clock msgs %d, tempo %.3f, beat slope %.2f bpm\n",
           ok ? "ok  " : "FAIL", rate, block, kMargins[margin_index], latency, 1000.0 * latency / rate, found, wrong,
           worst, underruns, log.count.load(), log.tempo, slope);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    int au_port = argc > 1 ? atoi(argv[1]) : 10290;
    int clock_port = argc > 2 ? atoi(argv[2]) : 10292;
    // A DAW may still be rendering when Verdandi restarts. Let the AU connect
    // before crone even exists, then check both directions on both channels.
    Bridge early;
    early.start(48000, 256, (uint16_t)au_port);
    float silence[256] = {}, left[256], right[256];
    auto render = [&] {
        early.process(silence, silence, left, right, 256, NB_HOST_TEMPO, 120, 0);
        usleep(5333);
    };
    for (int i = 0; i < 150 && !early.connected(); ++i) {
        render();
    }
    if (!early.connected()) {
        printf("FAIL AU did not connect before crone startup\n");
        early.stop();
        return 1;
    }
    // A scheduled parameter change from the DAW must reach both the AU and
    // the bridge. Wait for the round trip, including the new reported latency.
    uint32_t previous = early.latencyFrames();
    AURenderEvent change = {};
    change.parameter.eventType = AURenderEventParameter;
    change.parameter.parameterAddress = 0;
    change.parameter.value = 1; // 256 -> 128 samples
    early.handleEvents(&change);
    for (int i = 0; i < 150 && early.latencyFrames() + 192 != previous; ++i) {
        render();
    }
    if (early.marginIndex() != 1 || early.latencyFrames() + 192 != previous) {
        printf("FAIL scheduled safety buffer: latency %u -> %u\n", previous, early.latencyFrames());
        early.stop();
        return 1;
    }
    printf("ok   scheduled safety buffer: latency %u -> %u\n", previous, early.latencyFrames());
    jack_client_t *client = jack_client_open("crone", JackNoStartServer, NULL);
    if (client == NULL) {
        printf("FAIL no jack server (JACK_DEFAULT_SERVER=%s)\n", getenv("JACK_DEFAULT_SERVER"));
        return 1;
    }
    for (int c = 0; c < 2; c++) {
        char name[16];
        snprintf(name, sizeof(name), "input_%d", c + 1);
        crone_in[c] = jack_port_register(client, name, JACK_DEFAULT_AUDIO_TYPE, JackPortIsInput, 0);
        snprintf(name, sizeof(name), "output_%d", c + 1);
        crone_out[c] = jack_port_register(client, name, JACK_DEFAULT_AUDIO_TYPE, JackPortIsOutput, 0);
    }
    jack_set_process_callback(client, crone_process, NULL);
    jack_activate(client);
    printf("jack %u Hz, period %u\n", jack_get_sample_rate(client), jack_get_buffer_size(client));

    bool routed = false;
    for (int i = 0; i < 150 && !routed; ++i) {
        render();
        routed = jack_port_connected_to(crone_in[0], "auv3:out_1") && jack_port_connected_to(crone_in[1], "auv3:out_2") &&
                 jack_port_connected_to(crone_out[0], "auv3:in_1") && jack_port_connected_to(crone_out[1], "auv3:in_2");
    }
    early.stop();
    if (!routed) {
        printf("FAIL AU connected before crone but stereo routing never came up\n");
        jack_client_close(client);
        return 1;
    }
    printf("ok   stereo routing after late crone startup\n");
    usleep(1500000);
    int fails = 0;
    fails += run(48000, 256, 2, au_port, clock_port);
    usleep(1500000); // the bridge lets go after a bye; next run connects anew
    fails += run(44100, 512, 1, au_port, clock_port);
    usleep(1500000);
    fails += run(48000, 128, 0, au_port, clock_port);
    jack_client_close(client);
    printf(fails ? "%d run(s) failed\n" : "all runs passed\n", fails);
    return fails ? 1 : 0;
}
