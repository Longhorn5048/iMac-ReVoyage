// Load a trusted build in a synthetic host. No HAL registration, audio I/O or hardware access.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#define CHECK(cond) do { if (!(cond)) { fprintf(stderr, "HAL check failed at %d: %s\n", __LINE__, #cond); return 1; } } while (0)

int main(int argc, char **argv) {
    CHECK(argc == 3);
    int mic = !strcmp(argv[1], "Microphone");
    CHECK(mic || !strcmp(argv[1], "Speaker"));
    void *bundle = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
    if (!bundle) { fprintf(stderr, "%s\n", dlerror()); return 1; }
    void *(*factory)(CFAllocatorRef, CFUUIDRef) = dlsym(bundle, mic ? "ReVoyageMicrophoneFactory" : "ReVoyageSpeakerFactory");
    CHECK(factory);
    AudioServerPlugInDriverRef d = factory(NULL, kAudioServerPlugInTypeUUID);
    AudioServerPlugInHostInterface host = {0};
    CHECK(d && (*d)->Initialize(d, &host) == noErr);
    AudioObjectPropertyAddress a = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectID device = 0;
    UInt32 n = 0, val = 0;
    CHECK((*d)->GetPropertyData(d,kAudioObjectPlugInObject,0,&a,0,NULL,sizeof(device),&n,&device)==noErr && n==4 && device);
    a.mSelector = kAudioObjectPropertyOwnedObjects;
    AudioClassID filter = kAudioControlClassID;
    CHECK((*d)->GetPropertyDataSize(d,device,0,&a,sizeof(filter),&filter,&n)==noErr && n==(mic?0:8));
    a.mSelector = kAudioDevicePropertyIsHidden;
    CHECK((*d)->GetPropertyData(d,device,0,&a,0,NULL,4,&n,&val)==noErr && n==4 && !val);
    a.mSelector = kAudioDevicePropertyDeviceUID;
    CFStringRef uid = NULL;
    CHECK((*d)->GetPropertyData(d,device,0,&a,0,NULL,sizeof(uid),&n,&uid)==noErr && uid);
    CHECK(CFEqual(uid,mic?CFSTR("re.voyage.imac.microphone"):CFSTR("re.voyage.imac.speaker")));
    CFRelease(uid);
    a.mSelector = kAudioDevicePropertyStreams;
    a.mScope = mic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    CHECK((*d)->GetPropertyData(d,device,0,&a,0,NULL,4,&n,&val)==noErr && n==4 && val);
    a.mScope = mic ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeInput;
    CHECK((*d)->GetPropertyDataSize(d,device,0,&a,0,NULL,&n)==noErr && !n);
    printf("%s: device, visibility, controls, UID and streams passed\n",argv[1]);
    return 0;
}
