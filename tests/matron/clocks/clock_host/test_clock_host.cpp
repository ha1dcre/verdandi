// tests for matron/src/clocks/clock_host.cc: the DAW's tempo and beat from the AUv3

#include <cmath>
#include <doctest/doctest.h>

#include "clocks/clock_host.h"
#include "helpers.h"

double jack_sample_rate = 48000;
static uint32_t g_frame = 0;
uint32_t jack_client_get_frame_time() {
    return g_frame;
}

static int g_starts, g_stops, g_reschedules;
static double g_reschedule_beat;

void clock_reschedule_sync_events_from_source_at(clock_source_t source, double beat) {
    if (source == CLOCK_SOURCE_HOST) {
        g_reschedules++;
        g_reschedule_beat = beat;
    }
}
void clock_post_start_from_source(clock_source_t source) {
    if (source == CLOCK_SOURCE_HOST) {
        g_starts++;
    }
}
void clock_stop_from_source(clock_source_t source) {
    if (source == CLOCK_SOURCE_HOST) {
        g_stops++;
    }
}

static void reset(void) {
    g_starts = g_stops = g_reschedules = 0;
    g_reschedule_beat = 0;
    g_frame = 0;
    tests_set_now(0);
    clock_host_init();
}

static void send(uint32_t flags, double beat, double tempo, uint32_t msg_frame, uint32_t now_frame) {
    clock_host_msg_t m = {CLOCK_HOST_MAGIC, msg_frame, beat, tempo, flags, 0};
    g_frame = now_frame;
    tests_set_now(now_frame / jack_sample_rate);
    clock_host_handle(&m, now_frame);
}

static const uint32_t PLAY = CLOCK_HOST_CONNECTED | CLOCK_HOST_PLAYING;

TEST_CASE("host: free-runs at 120 bpm before any plugin") {
    reset();
    CHECK(clock_host_get_tempo() == doctest::Approx(120.0));
    CHECK(clock_host_get_state() == 0);
}

TEST_CASE("host: start takes the host's beat, carried to now, and lines up the syncs") {
    reset();
    // beat 16 at frame 48000, handled 2400 frames (50 ms) later at 120 bpm: 16.1
    send(PLAY, 16.0, 120.0, 48000, 50400);
    CHECK(clock_host_get_beat() == doctest::Approx(16.1));
    CHECK(clock_host_get_tempo() == doctest::Approx(120.0));
    CHECK(g_starts == 1);
    CHECK(g_reschedules == 1);
    // a sync on beat 16 itself must still fire: rescheduled from before it
    CHECK(g_reschedule_beat <= 16.0);
    CHECK(g_reschedule_beat > 15.9);
    CHECK(clock_host_get_state() == (int)PLAY);
}

TEST_CASE("host: steady messages neither restart nor reschedule; a jump reschedules") {
    reset();
    send(PLAY, 0.0, 100.0, 0, 0);
    g_starts = g_reschedules = 0;
    // 0.6 s later at 100 bpm: beat 1.0
    send(PLAY, 1.0, 100.0, 28800, 28800);
    CHECK(g_starts == 0);
    CHECK(g_reschedules == 0);
    CHECK(clock_host_get_beat() == doctest::Approx(1.0));
    // the host loops back to beat 0
    send(PLAY, 0.0, 100.0, 29000, 29000);
    CHECK(g_reschedules == 1);
    CHECK(g_reschedule_beat == doctest::Approx(0.0));
    CHECK(clock_host_get_beat() == doctest::Approx(0.0));
}

TEST_CASE("host: stop keeps running from the current beat at the host's tempo") {
    reset();
    send(PLAY, 8.0, 90.0, 0, 0);
    send(CLOCK_HOST_CONNECTED, 8.0, 90.0, 48000, 48000); // stopped after 1 s; host says 8 again
    CHECK(g_stops == 1);
    // 1 s at 90 bpm after beat 8 = 9.5, not the host's frozen 8
    CHECK(clock_host_get_beat() == doctest::Approx(9.5));
    CHECK(clock_host_get_tempo() == doctest::Approx(90.0));
    // and still running
    tests_set_now(2.0);
    CHECK(clock_host_get_beat() == doctest::Approx(11.0));
}

TEST_CASE("host: the plugin going away stops the transport once") {
    reset();
    send(PLAY, 0.0, 120.0, 0, 0);
    clock_host_msg_t gone = {0, 0, 0, 0, 0, 0};
    clock_host_handle(&gone, 0);
    clock_host_handle(&gone, 0);
    CHECK(g_stops == 1);
    CHECK(clock_host_get_state() == 0);
}

TEST_CASE("host: nonsense tempo is ignored") {
    reset();
    send(PLAY, 4.0, 120.0, 0, 0);
    send(PLAY, 4.5, NAN, 24000, 24000);
    CHECK(clock_host_get_tempo() == doctest::Approx(120.0));
    send(PLAY, 4.5, 0.0, 24000, 24000);
    CHECK(clock_host_get_tempo() == doctest::Approx(120.0));
}
