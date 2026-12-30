#define main extensionMain
#import "main.m"
#undef main
#include <assert.h>
static int demand(RVCamera *camera) {
    NSSet *keys=[camera availableProperties]; assert([keys containsObject:RV_CAMERA_DEMAND_KEY]);
    CMIOExtensionDeviceProperties *p=[camera devicePropertiesForProperties:keys error:NULL];
    NSString *v=p.propertiesDictionary[RV_CAMERA_DEMAND_KEY].value;
    assert(v); return rv_camera_demand_state(v,NSProcessInfo.processInfo.systemUptime);
}
int main() { @autoreleasepool {
    RVCamera *camera=[RVCamera new];assert(camera);
    dispatch_sync(camera.queue,^{
        assert(!demand(camera));
        [camera.sink startStreamAndReturnError:NULL];assert(!demand(camera));
        [camera.source startStreamAndReturnError:NULL]; assert(demand(camera)==1);
        [camera.source startStreamAndReturnError:NULL]; assert(demand(camera)==1);
        [camera.source stopStreamAndReturnError:NULL]; assert(demand(camera)==1);
        [camera.source stopStreamAndReturnError:NULL]; assert(demand(camera)==0);
        [camera.sink stopStreamAndReturnError:NULL]; assert(demand(camera)==0);
    });
    puts("camera property: idle, writer alone, two readers, partial stop, last stop passed");
}}
