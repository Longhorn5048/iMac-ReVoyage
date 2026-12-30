/* Synthetic images and a local sample queue only: never opens or registers a device. */
#include <assert.h>
#include <stdio.h>
#import <CoreMediaIO/CoreMediaIO.h>
#import "Demand.h"
static NSString *demand;
static BOOL registered, started, denyStart;
static OSStatus fakeSize(CMIOObjectID obj,const CMIOObjectPropertyAddress *a,UInt32 q,const void *qual,UInt32 *n) {
    assert(!q&&!qual);
    assert((obj==kCMIOObjectSystemObject&&a->mSelector==kCMIOHardwarePropertyDevices)||
           (obj==35&&a->mSelector==kCMIODevicePropertyStreams&&a->mScope==kCMIODevicePropertyScopeOutput));
    *n=sizeof(UInt32);return noErr;
}
static OSStatus fakeData(CMIOObjectID obj,const CMIOObjectPropertyAddress *a,UInt32 q,const void *qual,UInt32 capacity,UInt32 *n,void *out) {
    if(a->mSelector==RV_CAMERA_DEMAND_SELECTOR) {
        assert(obj==35 && a->mScope==kCMIOObjectPropertyScopeGlobal && a->mElement==0);
        if(!demand)return -1;
        *(CFStringRef*)out=(__bridge_retained CFStringRef)demand;*n=sizeof(CFStringRef);
    } else if(a->mSelector==kCMIODevicePropertyDeviceUID) {
        assert(obj==35&&capacity==sizeof(CFStringRef));
        *(CFStringRef *)out=CFRetain(CFSTR("re.voyage.imac.camera"));*n=capacity;
    } else {
        fakeSize(obj,a,q,qual,n);assert(capacity==*n);
        *(UInt32 *)out=obj==35?37:35;
    }
    return noErr;
}
static OSStatus fakeQueue(CMIOStreamID stream,CMIODeviceStreamQueueAlteredProc callback,void *context,CMSimpleQueueRef *queue) {
    assert(stream==37);*queue=NULL;
    registered=callback!=NULL;
    if(!callback)return noErr; // Unregister succeeds without returning a queue.
    callback(stream,NULL,context);
    return CMSimpleQueueCreate(NULL,2,queue);
}
static OSStatus fakeStart(CMIODeviceID device,CMIOStreamID stream) {
    assert(device==35&&stream==37&&registered&&!started);
    if(denyStart)return -2;
    started=YES;return noErr;
}
static OSStatus fakeStop(CMIODeviceID device,CMIOStreamID stream) {
    assert(device==35&&stream==37&&registered&&started);
    started=NO;return noErr;
}
#define CMIOObjectGetPropertyDataSize fakeSize
#define CMIOObjectGetPropertyData fakeData
#define CMIOStreamCopyBufferQueue fakeQueue
#define CMIODeviceStartStream fakeStart
#define CMIODeviceStopStream fakeStop
#import "../../TargetBridge-Sender/TBDisplayShared/TBVirtualMediaOutput.m"

static NSData *imageData(size_t width, size_t height, CFStringRef type) {
    NSMutableData *raw = [NSMutableData dataWithLength:width*height*4];
    uint8_t *pixels = raw.mutableBytes;
    for (size_t y=0;y<height;y++) for(size_t x=0;x<width;x++) {
        size_t i=(y*width+x)*4; pixels[i]=y<height/2?0:255;
        pixels[i+2]=y<height/2?255:0; pixels[i+3]=255;
    }
    CGColorSpaceRef color=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context=CGBitmapContextCreate(pixels,width,height,8,width*4,color,
        (CGBitmapInfo)kCGBitmapByteOrder32Little|(CGBitmapInfo)kCGImageAlphaPremultipliedFirst);
    assert(context); CGImageRef image=CGBitmapContextCreateImage(context);
    NSMutableData *data=[NSMutableData data];
    CGImageDestinationRef destination=CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,type,1,NULL);
    assert(destination); CGImageDestinationAddImage(destination,image,NULL);assert(CGImageDestinationFinalize(destination));
    CFRelease(destination);CGImageRelease(image);CGContextRelease(context);CGColorSpaceRelease(color);
    return data;
}
static int push(NSData *data) { return tb_virtual_camera_push_jpeg(data.bytes,data.length); }
int main(void) {
    @autoreleasepool {
        assert(tb_virtual_camera_demand()==-1);
        demand=@"0"; assert(tb_virtual_camera_demand()==0);
        demand=rv_camera_demand_value(YES,NSProcessInfo.processInfo.systemUptime-2);
        assert(tb_virtual_camera_demand()==0);
        demand=rv_camera_demand_value(YES,NSProcessInfo.processInfo.systemUptime);
        assert(tb_virtual_camera_demand()==1&&!registered&&!started);
        denyStart=YES;
        assert(tb_virtual_camera_start()==-2&&!registered&&!started&&!cameraQueue&&!pixelPool);
        denyStart=NO;
        for(int i=0;i<100;i++) {
            assert(!tb_virtual_camera_start()&&registered&&started);
            tb_virtual_camera_stop();assert(!started&&!registered&&!cameraQueue&&!pixelPool);
        }
        assert(!tb_virtual_camera_start()&&registered&&started);
        demand=@"0"; assert(tb_virtual_camera_demand()==0 && started);
        assert(tb_virtual_camera_push_jpeg(NULL,0)<0);
        assert(push(imageData(64,64,CFSTR("public.jpeg")))<0);
        assert(push(imageData(1280,720,CFSTR("public.png")))<0);
        assert(push([NSData dataWithBytes:"garbage" length:7])<0);
        NSData *jpeg=imageData(1280,720,CFSTR("public.jpeg"));
        assert(jpeg.length<=262144&&push(jpeg)==0);
        CMSampleBufferRef sample=(CMSampleBufferRef)CMSimpleQueueDequeue(cameraQueue);assert(sample);
        CVPixelBufferRef pixels=CMSampleBufferGetImageBuffer(sample);assert(pixels);
        assert(CVPixelBufferGetWidth(pixels)==1280&&CVPixelBufferGetHeight(pixels)==720);
        assert(CVPixelBufferLockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly)==kCVReturnSuccess);
        const uint8_t *top=CVPixelBufferGetBaseAddress(pixels);
        const uint8_t *bottom=top+719*CVPixelBufferGetBytesPerRow(pixels);
        assert(top[2]>240&&top[0]<15&&bottom[0]>240&&bottom[2]<15); // Orientation and BGRA channels.
        CVPixelBufferUnlockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly);CFRelease(sample);
        assert(push(jpeg)==0&&push(jpeg)==0&&push(jpeg)==1); // Backpressure stays bounded.
        tb_virtual_camera_stop();assert(!cameraQueue&&!pixelPool);
        puts("Camera JPEG type/dimensions, orientation, BGRA, bounded queue and cleanup tests passed.");
    }
    return 0;
}
