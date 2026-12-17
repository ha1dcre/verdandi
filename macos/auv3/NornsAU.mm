// NornsAU.mm
//
// the norns AUv3 (music effect: stereo audio in/out + MIDI in). it carries the DAW's audio
// to Verdandi.app and back (auv3_bridge, see bridge_protocol.h) and passes the DAW's MIDI on.
// norns itself keeps running in its own window; while the plugin renders, norns hears the
// DAW instead of the audio interface and plays into the DAW instead of the speakers.
//
// timing: input frame p goes out in block p / NB_BLOCK; its answer (norns' reaction to the
// input `bridge latency` frames before p) is played at output frame p + own latency, where the
// own latency covers one host buffer plus a block. the sum is a fixed number the plugin reports
// as its latency, so the host's delay compensation puts norns' output back on the grid. the
// host's tempo, beat and transport travel with every block: norns' "host" clock source.
//
// render thread: lock-free rings only. a network thread sends the blocks over UDP to
// 127.0.0.1 and places the answers. without norns the plugin passes audio through.

#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudioKit/CoreAudioKit.h>

#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <functional>
#include <memory>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>

#include "bridge_protocol.h"

namespace {

// the helper threads carry audio with a deadline of one host buffer: run them like audio
// threads (time constraint policy), not as ordinary threads the scheduler may park for ms
void make_realtime(double period_s) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double ticks_per_s = 1e9 * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t policy;
    policy.period = (uint32_t)(period_s * ticks_per_s);
    policy.computation = (uint32_t)(0.0002 * ticks_per_s);
    policy.constraint = (uint32_t)(period_s * ticks_per_s);
    policy.preemptible = 1;
    thread_policy_set(mach_thread_self(), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&policy,
                      THREAD_TIME_CONSTRAINT_POLICY_COUNT);
}

const uint16_t kMargins[NB_N_MARGINS] = NB_MARGINS;

// single producer / single consumer ring of stereo frames; positions count from reset()
class FrameRing {
  public:
    explicit FrameRing(size_t frames) : buf_(frames * NB_CHANNELS), cap_(frames) {}
    size_t available() const { return w_.load(std::memory_order_acquire) - r_.load(std::memory_order_acquire); }
    size_t space() const { return cap_ - available(); }
    size_t written() const { return w_.load(std::memory_order_acquire); }
    void push(const float *l, const float *r, size_t n) {
        size_t w = w_.load(std::memory_order_relaxed);
        for (size_t i = 0; i < n; i++, w++) {
            size_t k = (w % cap_) * NB_CHANNELS;
            buf_[k] = l[i];
            buf_[k + 1] = r[i];
        }
        w_.store(w, std::memory_order_release);
    }
    void pop(float *l, float *r, size_t n) {
        size_t rd = r_.load(std::memory_order_relaxed);
        for (size_t i = 0; i < n; i++, rd++) {
            size_t k = (rd % cap_) * NB_CHANNELS;
            l[i] = buf_[k];
            r[i] = buf_[k + 1];
        }
        r_.store(rd, std::memory_order_release);
    }
    // only while neither side runs
    void reset() {
        r_.store(0);
        w_.store(0);
    }

  private:
    std::vector<float> buf_;
    size_t cap_;
    std::atomic<size_t> r_{0}, w_{0};
};

// single producer / single consumer byte ring for MIDI
class ByteRing {
  public:
    size_t available() const { return w_.load(std::memory_order_acquire) - r_.load(std::memory_order_acquire); }
    void push(const uint8_t *b, size_t n) {
        if (sizeof(buf_) - available() < n) {
            return;
        }
        size_t w = w_.load(std::memory_order_relaxed);
        for (size_t i = 0; i < n; i++, w++) {
            buf_[w % sizeof(buf_)] = b[i];
        }
        w_.store(w, std::memory_order_release);
    }
    size_t pop(uint8_t *out, size_t max) {
        size_t n = available() < max ? available() : max;
        size_t rd = r_.load(std::memory_order_relaxed);
        for (size_t i = 0; i < n; i++, rd++) {
            out[i] = buf_[rd % sizeof(buf_)];
        }
        r_.store(rd, std::memory_order_release);
        return n;
    }

  private:
    uint8_t buf_[8192];
    std::atomic<size_t> r_{0}, w_{0};
};

// the host's transport at the start of a render call
struct Transport {
    uint64_t pos; // first input frame of the call
    uint32_t flags;
    double tempo, beat;
};

// render thread -> network thread, newest wins when full
class TransportRing {
  public:
    void push(const Transport &t) {
        size_t w = w_.load(std::memory_order_relaxed);
        if (w - r_.load(std::memory_order_acquire) >= kN) {
            return;
        }
        buf_[w % kN] = t;
        w_.store(w + 1, std::memory_order_release);
    }
    // the last transport that starts at or before `pos`
    bool at(uint64_t pos, Transport *out) {
        size_t r = r_.load(std::memory_order_relaxed), w = w_.load(std::memory_order_acquire);
        while (r < w && buf_[r % kN].pos <= pos) {
            cur_ = buf_[r % kN];
            have_ = true;
            r++;
        }
        r_.store(r, std::memory_order_release);
        *out = cur_;
        return have_;
    }
    void reset() {
        r_.store(0);
        w_.store(0);
        have_ = false;
    }

  private:
    static constexpr size_t kN = 256;
    Transport buf_[kN];
    std::atomic<size_t> r_{0}, w_{0};
    Transport cur_ = {};
    bool have_ = false; // network thread only
};

double now_s() {
    return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();
}

uint32_t ceil_block(uint32_t n) {
    return (n + NB_BLOCK - 1) / NB_BLOCK * NB_BLOCK;
}

class Bridge {
  public:
    static constexpr size_t kOut = 32768; // output frames placed ahead, power of two
    static constexpr uint32_t kGuessJackPeriod = 256;

    Bridge() : toNorns_(16384), outL_(kOut), outR_(kOut), tag_(kOut) {
        semaphore_create(mach_task_self(), &wake_, SYNC_POLICY_FIFO, 0);
    }
    ~Bridge() {
        stop();
        semaphore_destroy(mach_task_self(), wake_);
    }

    // network thread: the reported latency changed (call it on the main thread)
    std::function<void()> latencyChanged;

    void start(double sampleRate, uint32_t maxFrames, uint16_t port = NB_PORT) {
        stop();
        rate_ = (uint32_t)sampleRate;
        toNorns_.reset();
        transport_.reset();
        for (auto &t : tag_) {
            t.store(-1, std::memory_order_relaxed);
        }
        // the host's real buffer shows with the first render calls; until then, a guess
        guessBlock_ = maxFrames > 0 && maxFrames <= 2048 ? maxFrames : 512;
        hostBlock_.store(0);
        ownLatency_.store(ceil_block(guessBlock_) + NB_BLOCK + kMargins[margin_.load()] / 2);
        bridgeLatency_.store(0);
        underruns_.store(0);
        late_.store(0);
        settled_.store(false);
        primed_ = false;
        sock_ = socket(AF_INET, SOCK_DGRAM, 0);
        if (sock_ < 0) {
            return;
        }
        sockaddr_in addr = {};
        addr.sin_family = AF_INET;
        addr.sin_port = htons(port);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        connect(sock_, (sockaddr *)&addr, sizeof(addr));
        timeval tv = {0, 100000};
        setsockopt(sock_, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        running_ = true;
        sender_ = std::thread([this] { sendLoop(); });
        receiver_ = std::thread([this] { receiveLoop(); });
    }

    void stop() {
        if (!running_) {
            return;
        }
        running_ = false;
        semaphore_signal(wake_);
        sender_.join();
        receiver_.join();
        nb_header_t h = {};
        h.magic = NB_MAGIC;
        h.type = NB_BYE;
        h.sample_rate = rate_;
        send(sock_, &h, sizeof(h), 0);
        close(sock_);
        sock_ = -1;
    }

    bool connected() const { return now_s() - lastReply_.load() < 0.5; }

    // frames between a DAW input frame and norns' answer to it in this plugin's output
    uint32_t latencyFrames() const {
        uint32_t block = hostBlock_.load() > 0 ? hostBlock_.load() : guessBlock_;
        uint32_t own = hostBlock_.load() > 0 ? ownLatency_.load() : ceil_block(block) + NB_BLOCK + kMargins[margin_.load()] / 2;
        uint32_t bridge = bridgeLatency_.load();
        if (bridge == 0) {
            // not connected yet: what the bridge will most likely say
            bridge = ceil_block(block) + kGuessJackPeriod + kMargins[margin_.load()] + 16;
        }
        return own + bridge;
    }
    // dropouts: the bridge's, plus answers that came too late for this plugin's output
    uint32_t underruns() const { return underruns_.load() + late_.load(); }
    uint32_t hostBlock() const { return hostBlock_.load(); }
    void setMarginIndex(int i) { margin_.store(i < 0 ? 0 : i >= NB_N_MARGINS ? NB_N_MARGINS - 1 : i); }
    int marginIndex() const { return margin_.load(); }

    // Hosts can schedule the indexed buffer control on the render thread instead
    // of writing the parameter tree. A latency change applies to a whole block.
    void handleEvents(const AURenderEvent *events) {
        for (auto ev = events; ev != nullptr; ev = ev->head.next) {
            if (ev->head.eventType == AURenderEventMIDI) {
                midi(ev->MIDI.data, ev->MIDI.length);
            } else if ((ev->head.eventType == AURenderEventParameter || ev->head.eventType == AURenderEventParameterRamp) &&
                       ev->parameter.parameterAddress == 0) {
                setMarginIndex((int)lrintf(ev->parameter.value));
            }
        }
    }

    double tempo() const { return tempo_.load(); }
    bool playing() const { return playing_.load(); }

    // render thread
    void midi(const uint8_t *bytes, size_t n) { midi_.push(bytes, n); }

    void process(const float *inL, const float *inR, float *outL, float *outR, size_t n, uint32_t flags,
                 double tempo, double beat) {
        uint64_t p0 = toNorns_.written();
        if (n > hostBlock_.load(std::memory_order_relaxed)) {
            hostBlock_.store((uint32_t)n); // the network thread adjusts the latency
        }
        transport_.push({p0, flags, tempo, beat});
        if (toNorns_.space() >= n) {
            toNorns_.push(inL, inR, n);
        }
        semaphore_signal(wake_);
        if (!connected()) {
            // no norns: stay transparent
            if (outL != inL) memcpy(outL, inL, n * sizeof(float));
            if (outR != inR) memcpy(outR, inR, n * sizeof(float));
            primed_ = false;
            return;
        }
        bool missing = false;
        for (size_t i = 0; i < n; i++) {
            int64_t pos = (int64_t)(p0 + i);
            size_t k = (size_t)pos & (kOut - 1);
            if (tag_[k].load(std::memory_order_acquire) == pos) {
                outL[i] = outL_[k];
                outR[i] = outR_[k];
                primed_ = true;
            } else {
                outL[i] = 0;
                outR[i] = 0;
                missing = true;
            }
        }
        if (missing && primed_ && settled_.load(std::memory_order_relaxed)) {
            late_.fetch_add(1, std::memory_order_relaxed);
        }
    }

  private:
    double hostPeriod() const {
        uint32_t block = hostBlock_.load() > 0 ? hostBlock_.load() : guessBlock_;
        return rate_ > 0 ? (double)block / rate_ : 0.005;
    }

    // DAW input -> norns, woken by each render call
    void sendLoop() {
        make_realtime(hostPeriod());
        uint8_t pkt[NB_MAX_PACKET];
        float l[NB_BLOCK], r[NB_BLOCK];
        uint32_t seq = 0;
        bool sized = false;
        int lastMargin = -1;
        while (running_) {
            mach_timespec_t wait = {0, 20 * 1000 * 1000};
            semaphore_timedwait(wake_, wait);
            // the own latency follows the biggest host buffer so far: set by the first render
            // call (before any answer is placed), afterwards it only grows
            uint32_t block = hostBlock_.load();
            int margin = margin_.load();
            if (block > 0) {
                uint32_t own = ceil_block(block) + NB_BLOCK + kMargins[margin] / 2;
                if (!sized || own > ownLatency_.load() || margin != lastMargin) {
                    ownLatency_.store(own);
                    sized = true;
                    lastMargin = margin;
                }
            }
            while (toNorns_.available() >= NB_BLOCK) {
                toNorns_.pop(l, r, NB_BLOCK);
                uint64_t pos = (uint64_t)seq * NB_BLOCK;
                nb_header_t h = {};
                h.magic = NB_MAGIC;
                h.type = NB_AUDIO;
                h.frames = NB_BLOCK;
                h.seq = seq++;
                h.sample_rate = rate_;
                h.daw_block = (uint16_t)(hostBlock_.load() > 8192 ? 8192 : hostBlock_.load());
                h.margin = kMargins[margin];
                Transport t;
                if (transport_.at(pos, &t)) {
                    h.flags = t.flags;
                    h.tempo = t.tempo;
                    h.beat = t.beat;
                    if ((t.flags & NB_HOST_PLAYING) && rate_ > 0) {
                        h.beat += (double)(pos - t.pos) / rate_ * t.tempo / 60.0;
                    }
                    tempo_.store((t.flags & NB_HOST_TEMPO) ? t.tempo : 0);
                    playing_.store((t.flags & NB_HOST_PLAYING) != 0);
                }
                memcpy(pkt, &h, sizeof(h));
                memcpy(pkt + sizeof(h), l, sizeof(l));
                memcpy(pkt + sizeof(h) + sizeof(l), r, sizeof(r));
                send(sock_, pkt, sizeof(h) + NB_AUDIO_BYTES(NB_BLOCK), 0);
            }
            size_t m = midi_.pop(pkt + sizeof(nb_header_t), NB_MAX_MIDI);
            if (m > 0) {
                nb_header_t h = {};
                h.magic = NB_MAGIC;
                h.type = NB_MIDI;
                h.frames = (uint16_t)m;
                h.seq = seq;
                h.sample_rate = rate_;
                memcpy(pkt, &h, sizeof(h));
                send(sock_, pkt, sizeof(h) + m, 0);
            }
        }
    }

    // norns' answers -> the output, as soon as they arrive
    void receiveLoop() {
        make_realtime(hostPeriod());
        uint8_t pkt[NB_MAX_PACKET];
        uint32_t reported = 0;
        while (running_) {
            ssize_t got = recv(sock_, pkt, sizeof(pkt), 0);
            if (got == (ssize_t)(sizeof(nb_header_t) + NB_AUDIO_BYTES(NB_BLOCK))) {
                nb_header_t h;
                memcpy(&h, pkt, sizeof(h));
                if (h.magic == NB_MAGIC && h.type == NB_AUDIO && h.frames == NB_BLOCK) {
                    bridgeLatency_.store(h.latency);
                    underruns_.store(h.underruns);
                    settled_.store((h.flags & NB_SETTLED) != 0);
                    place(h.seq, (const float *)(pkt + sizeof(h)),
                          (const float *)(pkt + sizeof(h) + NB_BLOCK * sizeof(float)));
                    lastReply_ = now_s();
                }
            }
            uint32_t lat = latencyFrames();
            if (lat != reported) {
                reported = lat;
                if (latencyChanged) {
                    latencyChanged();
                }
            }
        }
    }

    // the answer to block seq plays at its input position + the own latency
    void place(uint32_t seq, const float *l, const float *r) {
        int64_t at = (int64_t)seq * NB_BLOCK + ownLatency_.load();
        for (int i = 0; i < NB_BLOCK; i++) {
            int64_t pos = at + i;
            size_t k = (size_t)pos & (kOut - 1);
            tag_[k].store(-1, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_release);
            outL_[k] = l[i];
            outR_[k] = r[i];
            tag_[k].store(pos, std::memory_order_release);
        }
    }

    FrameRing toNorns_;
    ByteRing midi_;
    TransportRing transport_;
    std::vector<float> outL_, outR_;
    std::vector<std::atomic<int64_t>> tag_;
    std::thread sender_, receiver_;
    semaphore_t wake_;
    std::atomic<bool> running_{false};
    std::atomic<uint32_t> late_{0};
    std::atomic<bool> settled_{false};
    bool primed_ = false; // render thread only
    std::atomic<double> lastReply_{0};
    std::atomic<uint32_t> hostBlock_{512}, ownLatency_{640}, bridgeLatency_{0}, underruns_{0};
    std::atomic<int> margin_{NB_DEFAULT_MARGIN_INDEX};
    std::atomic<double> tempo_{0};
    std::atomic<bool> playing_{false};
    uint32_t guessBlock_ = 512;
    int sock_ = -1;
    uint32_t rate_ = 48000;
};

// the host's blocks, captured once per allocation (never fetched on the render thread)
struct HostBlocks {
    AUHostMusicalContextBlock musical = nil;
    AUHostTransportStateBlock transport = nil;
};

} // namespace

@interface NornsAudioUnit : AUAudioUnit
@property(nonatomic, readonly) BOOL nornsConnected;
@property(nonatomic, readonly) NSUInteger latencyFrames;
@property(nonatomic, readonly) NSUInteger underruns;
@property(nonatomic, readonly) NSUInteger hostBlock;
@property(nonatomic, readonly) double hostTempo;
@property(nonatomic, readonly) BOOL hostPlaying;
@property(nonatomic, readonly) AUParameter *bufferParameter;
@property(nonatomic, readonly) NSInteger bufferIndex;
@end

@implementation NornsAudioUnit {
    AUAudioUnitBus *_inputBus;
    AUAudioUnitBus *_outputBus;
    AUAudioUnitBusArray *_inputBusArray;
    AUAudioUnitBusArray *_outputBusArray;
    AVAudioPCMBuffer *_inputBuffer;
    // AUAudioUnit calls our deallocateRenderResources during superclass
    // teardown. Let Objective-C++ destroy these ivars after that call.
    std::shared_ptr<Bridge> _bridge;
    std::unique_ptr<HostBlocks> _host;
    AUParameter *_buffer;
}

- (instancetype)initWithComponentDescription:(AudioComponentDescription)componentDescription
                                     options:(AudioComponentInstantiationOptions)options
                                       error:(NSError **)outError {
    self = [super initWithComponentDescription:componentDescription options:options error:outError];
    if (self == nil) {
        return nil;
    }
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
    _inputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:nil];
    _outputBus = [[AUAudioUnitBus alloc] initWithFormat:format error:nil];
    _inputBus.maximumChannelCount = 2;
    _outputBus.maximumChannelCount = 2;
    _inputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self
                                                            busType:AUAudioUnitBusTypeInput
                                                             busses:@[ _inputBus ]];
    _outputBusArray = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self
                                                             busType:AUAudioUnitBusTypeOutput
                                                              busses:@[ _outputBus ]];
    self.maximumFramesToRender = 4096;
    _bridge = std::make_shared<Bridge>();
    _host = std::make_unique<HostBlocks>();

    // the safety buffer between the DAW and norns: smaller = less latency, bigger = fewer
    // dropouts. saved with the host's project like any parameter.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    const uint16_t margins[NB_N_MARGINS] = NB_MARGINS;
    for (int i = 0; i < NB_N_MARGINS; i++) {
        [names addObject:[NSString stringWithFormat:@"%u samples", margins[i]]];
    }
    _buffer = [AUParameterTree createParameterWithIdentifier:@"buffer"
                                                        name:@"Safety Buffer"
                                                     address:0
                                                         min:0
                                                         max:NB_N_MARGINS - 1
                                                        unit:kAudioUnitParameterUnit_Indexed
                                                    unitName:nil
                                                       flags:kAudioUnitParameterFlag_IsReadable |
                                                             kAudioUnitParameterFlag_IsWritable
                                                valueStrings:names
                                         dependentParameters:nil];
    _buffer.value = NB_DEFAULT_MARGIN_INDEX;
    self.parameterTree = [AUParameterTree createTreeWithChildren:@[ _buffer ]];
    // A host may retain the parameter tree longer than the audio unit.
    auto bridge = _bridge;
    self.parameterTree.implementorValueObserver = ^(AUParameter *param, AUValue value) {
        (void)param;
        bridge->setMarginIndex((int)lrintf(value));
    };
    self.parameterTree.implementorValueProvider = ^AUValue(AUParameter *param) {
        (void)param;
        return bridge->marginIndex();
    };

    __weak NornsAudioUnit *weakSelf = self;
    _bridge->latencyChanged = [weakSelf]() {
        dispatch_async(dispatch_get_main_queue(), ^{
            NornsAudioUnit *unit = weakSelf;
            if (unit != nil) {
                // hosts watch this key to redo their delay compensation
                [unit willChangeValueForKey:@"latency"];
                [unit didChangeValueForKey:@"latency"];
            }
        });
    };
    return self;
}

- (AUAudioUnitBusArray *)inputBusses {
    return _inputBusArray;
}

- (AUAudioUnitBusArray *)outputBusses {
    return _outputBusArray;
}

// (in, out) pairs: mono, stereo, mono into stereo
- (NSArray<NSNumber *> *)channelCapabilities {
    return @[ @1, @1, @2, @2, @1, @2 ];
}

- (NSTimeInterval)latency {
    return _bridge->latencyFrames() / _outputBus.format.sampleRate;
}

- (NSUInteger)latencyFrames {
    return _bridge->latencyFrames();
}

- (NSUInteger)underruns {
    return _bridge->underruns();
}

- (NSUInteger)hostBlock {
    return _bridge->hostBlock();
}

- (double)hostTempo {
    return _bridge->tempo();
}

- (BOOL)hostPlaying {
    return _bridge->playing();
}

- (NSInteger)bufferIndex {
    return _bridge->marginIndex();
}

- (AUParameter *)bufferParameter {
    return _buffer;
}

- (BOOL)nornsConnected {
    return _bridge->connected();
}

- (BOOL)allocateRenderResourcesAndReturnError:(NSError **)outError {
    if (![super allocateRenderResourcesAndReturnError:outError]) {
        return NO;
    }
    _inputBuffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_inputBus.format frameCapacity:self.maximumFramesToRender];
    _host->musical = self.musicalContextBlock;
    _host->transport = self.transportStateBlock;
    _bridge->start(_outputBus.format.sampleRate, (uint32_t)self.maximumFramesToRender);
    return YES;
}

- (void)deallocateRenderResources {
    if (_bridge) {
        _bridge->stop();
    }
    if (_host) {
        _host->musical = nil;
        _host->transport = nil;
    }
    _inputBuffer = nil;
    [super deallocateRenderResources];
}

- (AUInternalRenderBlock)internalRenderBlock {
    Bridge *bridge = _bridge.get();
    HostBlocks *host = _host.get();
    __block AVAudioPCMBuffer *inputBuffer = nil;
    __unsafe_unretained NornsAudioUnit *weakSelf = self;
    return ^AUAudioUnitStatus(AudioUnitRenderActionFlags *actionFlags, const AudioTimeStamp *timestamp,
                              AVAudioFrameCount frameCount, NSInteger outputBusNumber, AudioBufferList *outputData,
                              const AURenderEvent *events, AURenderPullInputBlock pullInputBlock) {
        (void)outputBusNumber;
        if (inputBuffer == nil) {
            inputBuffer = weakSelf->_inputBuffer;
        }
        bridge->handleEvents(events);

        // the host's tempo and beat at this call's first frame
        uint32_t flags = 0;
        double tempo = 0, beat = 0;
        if (host->musical != nil && host->musical(&tempo, NULL, NULL, &beat, NULL, NULL) && tempo > 0) {
            flags |= NB_HOST_TEMPO;
        }
        AUHostTransportStateFlags state = 0;
        if (host->transport != nil && host->transport(&state, NULL, NULL, NULL) &&
            (state & AUHostTransportStateMoving)) {
            flags |= NB_HOST_PLAYING;
        }

        AudioBufferList *in = inputBuffer.mutableAudioBufferList;
        for (UInt32 i = 0; i < in->mNumberBuffers; i++) {
            in->mBuffers[i].mDataByteSize = frameCount * sizeof(float);
        }
        if (pullInputBlock == nil || pullInputBlock(actionFlags, timestamp, frameCount, 0, in) != noErr) {
            for (UInt32 i = 0; i < in->mNumberBuffers; i++) {
                memset(in->mBuffers[i].mData, 0, frameCount * sizeof(float));
            }
        }
        const float *inL = (const float *)in->mBuffers[0].mData;
        const float *inR = in->mNumberBuffers > 1 ? (const float *)in->mBuffers[1].mData : inL;

        // hosts may hand us null output buffers: render into our own
        for (UInt32 i = 0; i < outputData->mNumberBuffers; i++) {
            if (outputData->mBuffers[i].mData == NULL) {
                outputData->mBuffers[i].mData = in->mBuffers[i < in->mNumberBuffers ? i : 0].mData;
            }
            outputData->mBuffers[i].mDataByteSize = frameCount * sizeof(float);
        }
        float *outL = (float *)outputData->mBuffers[0].mData;
        float *outR = outputData->mNumberBuffers > 1 ? (float *)outputData->mBuffers[1].mData : outL;
        if (outR == outL) {
            // mono out: render the right channel into scratch space
            static float scratch[4096];
            outR = scratch;
        }
        bridge->process(inL, inR, outL, outR, frameCount, flags, tempo, beat);
        return noErr;
    };
}

@end

@interface NornsViewController : AUViewController <AUAudioUnitFactory>
@end

@implementation NornsViewController {
    NornsAudioUnit *_unit;
    NSTextField *_status;
    NSPopUpButton *_buffer;
    NSTimer *_timer;
}

- (AUAudioUnit *)createAudioUnitWithComponentDescription:(AudioComponentDescription)desc error:(NSError **)error {
    _unit = [[NornsAudioUnit alloc] initWithComponentDescription:desc error:error];
    return _unit;
}

- (void)loadView {
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 460, 210)];
    view.wantsLayer = YES;
    view.layer.backgroundColor = NSColor.blackColor.CGColor;

    NSTextField *title = [NSTextField labelWithString:@"Verdandi"];
    title.font = [NSFont monospacedSystemFontOfSize:28 weight:NSFontWeightBold];
    title.textColor = NSColor.whiteColor;
    title.frame = NSMakeRect(20, 152, 420, 40);
    [view addSubview:title];

    NSTextField *label = [NSTextField labelWithString:@"safety buffer"];
    label.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    label.textColor = [NSColor colorWithWhite:0.75 alpha:1];
    label.frame = NSMakeRect(20, 120, 120, 20);
    [view addSubview:label];

    _buffer = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(140, 115, 160, 26) pullsDown:NO];
    const uint16_t margins[NB_N_MARGINS] = NB_MARGINS;
    for (int i = 0; i < NB_N_MARGINS; i++) {
        [_buffer addItemWithTitle:[NSString stringWithFormat:@"%u samples", margins[i]]];
    }
    _buffer.target = self;
    _buffer.action = @selector(bufferChosen:);
    [view addSubview:_buffer];

    _status = [NSTextField wrappingLabelWithString:@""];
    _status.font = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    _status.textColor = [NSColor colorWithWhite:0.75 alpha:1];
    _status.frame = NSMakeRect(20, 10, 420, 100);
    [view addSubview:_status];

    self.view = view;
    self.preferredContentSize = view.frame.size;
}

- (void)viewWillAppear {
    [super viewWillAppear];
    [self refresh];
    [_timer invalidate];
    __weak NornsViewController *weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { [weakSelf refresh]; }];
}

- (void)bufferChosen:(NSPopUpButton *)sender {
    // through the parameter, so the host saves it and sees the change
    [_unit.bufferParameter setValue:(AUValue)sender.indexOfSelectedItem originator:nil];
}

- (void)viewDidDisappear {
    [super viewDidDisappear];
    [_timer invalidate];
    _timer = nil;
}

- (void)refresh {
    if (_unit == nil) {
        return;
    }
    NSInteger index = _unit.bufferIndex;
    if (_buffer.indexOfSelectedItem != index) {
        [_buffer selectItemAtIndex:index];
    }
    double rate = _unit.outputBusses[0].format.sampleRate;
    NSString *latency = [NSString stringWithFormat:@"latency %lu samples (%.1f ms), reported to the host",
                                                   (unsigned long)_unit.latencyFrames, 1000.0 * _unit.latencyFrames / rate];
    NSString *tempo = _unit.hostTempo > 0
                          ? [NSString stringWithFormat:@"host %.2f bpm, %@: clock source \"host\" follows it.",
                                                       _unit.hostTempo, _unit.hostPlaying ? @"playing" : @"stopped"]
                          : @"the host sends no tempo.";
    if (_unit.nornsConnected) {
        _status.stringValue = [NSString
            stringWithFormat:@"connected. %@\nhost buffer %lu, dropouts %lu (raise the safety buffer if they "
                             @"grow).\n%@\nMIDI from this track arrives as \"Verdandi AUv3\".",
                             latency, (unsigned long)_unit.hostBlock, (unsigned long)_unit.underruns, tempo];
    } else {
        _status.stringValue = @"Verdandi is not running: audio passes through unchanged. "
                              @"start Verdandi, then press play.";
    }
}

@end
