#import <Foundation/Foundation.h>

/* Enumerate external devices rather than guessing hardware from firmware names.
 * Legacy name arguments are preferences, never a requirement for reconnecting.
 * Keep the active device if present; an unplug/replug may change its unique ID. */
static NSString *RVRescueSelectDevice(NSArray<NSDictionary *> *devices, NSString *filter,
                                     NSString *currentID, BOOL audio) {
    (void)audio;
    NSMutableArray<NSString *> *matches = [NSMutableArray new];
    NSMutableArray<NSString *> *external = [NSMutableArray new];
    for (NSDictionary *device in devices) {
        NSString *name = device[@"name"], *identifier = device[@"id"];
        if (![device[@"external"] boolValue]) continue;
        [external addObject:identifier];
        if (filter.length) {
            if ([name rangeOfString:filter options:NSCaseInsensitiveSearch].location != NSNotFound)
                [matches addObject:identifier];
        }
    }
    if (currentID && [external containsObject:currentID]) return currentID;
    if (matches.count == 1) return matches.firstObject;
    return external.count == 1 ? external.firstObject : nil;
}
