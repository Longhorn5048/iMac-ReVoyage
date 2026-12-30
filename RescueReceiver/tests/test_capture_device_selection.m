#import "../CaptureDeviceSelection.h"
#include <assert.h>
static NSDictionary *device(NSString *name, NSString *identifier, BOOL external) {
    return @{@"name":name, @"id":identifier, @"external":@(external)};
}
int main(void) { @autoreleasepool {
    NSDictionary *camera = device(@"FaceTime HD Camera", @"internal", NO);
    for (NSString *name in @[@"USB3 Video", @"USB Video", @"USB 3.0 Video", @"MS2130S", @"HDMI Capture", @"Acme Input", @"外接视频设备"]) {
        NSArray *devices = @[camera, device(name, @"card", YES)];
        assert([RVRescueSelectDevice(devices, nil, nil, NO) isEqual:@"card"]);
        assert([RVRescueSelectDevice(devices, @"old card name", @"old-port-id", NO) isEqual:@"card"]);
    }
    assert(RVRescueSelectDevice(@[camera], nil, nil, NO) == nil);
    NSArray *two = @[camera, device(@"USB3 Video", @"one", YES), device(@"USB Video", @"two", YES)];
    assert(RVRescueSelectDevice(two, nil, nil, NO) == nil);
    assert([RVRescueSelectDevice(two, nil, @"two", NO) isEqual:@"two"]);
    assert([RVRescueSelectDevice(two, @"USB3", nil, NO) isEqual:@"one"]);
    assert(RVRescueSelectDevice(two, @"missing", nil, NO) == nil);
    assert([RVRescueSelectDevice(two, @"USB3", @"two", NO) isEqual:@"two"]);
    assert(RVRescueSelectDevice(@[camera], @"FaceTime", nil, NO) == nil);
    NSArray *audio = @[device(@"Built-in Microphone", @"mic", NO), device(@"USB3 Audio", @"hdmi-audio", YES)];
    assert([RVRescueSelectDevice(audio, nil, nil, YES) isEqual:@"hdmi-audio"]);
    assert([RVRescueSelectDevice(@[device(@"Unbranded Digital Input", @"new-audio-port", YES)],
        @"USB3 Audio", @"old-audio-port", YES) isEqual:@"new-audio-port"]);
    assert(RVRescueSelectDevice(@[device(@"Built-in Microphone", @"internal", NO)], nil, nil, YES) == nil);
    puts("Capture device selection passed");
} return 0; }
