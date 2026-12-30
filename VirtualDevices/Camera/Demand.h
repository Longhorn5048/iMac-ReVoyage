#ifndef RV_CAMERA_DEMAND_H
#define RV_CAMERA_DEMAND_H
#import <Foundation/Foundation.h>

// Core Media IO exposes an NSString custom property as a CFStringRef.
#define RV_CAMERA_DEMAND_KEY @"4cc_rvdu_glob_0000"
#define RV_CAMERA_DEMAND_SELECTOR 'rvdu'
static inline NSString *rv_camera_demand_value(BOOL reading, double uptime) {
    return reading ? [NSString stringWithFormat:@"%.6f",uptime] : @"0";
}
static inline int rv_camera_demand_state(NSString *value, double now) {
    if ([value isEqualToString:@"0"]) return 0;
    double stamp=value.doubleValue;
    if (!isfinite(stamp) || stamp<=0) return -1;
    // Stale cached property values cannot keep capture running after a crash.
    return now>=stamp && now-stamp<1.0;
}
#endif
