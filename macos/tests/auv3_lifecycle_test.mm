// Exercise the AU itself, including AUAudioUnit's teardown callback, without
// touching a running Verdandi. Build with the same flags as auv3_e2e_test.mm.
#include "../auv3/bridge_protocol.h"
#undef NB_PORT
#define NB_PORT 10490
#include "../auv3/NornsAU.mm"

static bool cycle(int iteration) {
    NSError *error = nil;
    AudioComponentDescription desc = {'aumf', 'vrdn', 'Vrdn', 0, 0};
    NornsAudioUnit *unit = [[NornsAudioUnit alloc] initWithComponentDescription:desc options:0 error:&error];
    if (!unit || ![unit allocateRenderResourcesAndReturnError:&error]) {
        NSLog(@"AU allocation failed: %@", error);
        return false;
    }
    AUInternalRenderBlock render = unit.internalRenderBlock;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:unit.outputBusses[0].format frameCapacity:512];
    out.frameLength = 512;
    AudioTimeStamp time = {};
    time.mFlags = kAudioTimeStampSampleTimeValid;
    AudioUnitRenderActionFlags flags = 0;
    AURenderEvent event = {};
    event.parameter.parameterAddress = 0;
    if (unit.bufferIndex != NB_DEFAULT_MARGIN_INDEX) {
        return false;
    }
    for (int index : {1, 4}) {
        event.parameter.eventType = index == 1 ? AURenderEventParameter : AURenderEventParameterRamp;
        event.parameter.value = index;
        if (render(&flags, &time, 512, 0, out.mutableAudioBufferList, &event, nil) != noErr ||
            unit.bufferIndex != index || unit.parameterTree.implementorValueProvider(unit.bufferParameter) != index) {
            return false;
        }
        time.mSampleTime += 512;
    }
    unit.bufferParameter.value = 3;
    if (unit.bufferIndex != 3) {
        return false;
    }
    if (iteration % 2 == 0) {
        [unit deallocateRenderResources];
    }
    return true;
}

int main() {
    for (int i = 0; i < 10; i++) {
        @autoreleasepool {
            if (!cycle(i)) {
                fprintf(stderr, "FAIL AU render/teardown cycle %d\n", i);
                return 1;
            }
        }
    }
    printf("ok   10 AU render and teardown cycles\n");
    return 0;
}
