#import <Foundation/Foundation.h>

/* Only changes the iMac host's sleep settings. Panel sleep is owned by Rescue.
 * Keep the original values until uninstall; do not overwrite later user edits. */
static NSString * const RVReceiverPowerBackupKey = @"receiverPowerBackup.v1";
static inline NSNumber *RVPowerNumber(NSString *text, NSString *key) {
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSArray *parts = [[line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
            filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
        if (parts.count < 2 || ![parts[0] isEqualToString:key]) continue;
        NSScanner *scanner = [NSScanner scannerWithString:parts[1]];
        NSInteger value;
        if ([scanner scanInteger:&value] && scanner.isAtEnd && value >= 0 && value <= 1440) return @(value);
    }
    return nil;
}
static inline NSString *RVPowerRead(NSArray<NSString *> *arguments) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/pmset"];
    task.arguments = arguments;
    NSPipe *pipe = [NSPipe pipe]; task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    return task.terminationStatus == 0 ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
static inline NSDictionary *RVReceiverPowerCurrent(void) {
    NSString *custom = RVPowerRead(@[@"-g", @"custom"]);
    if (!custom) return nil;
    NSRange ac = [custom rangeOfString:@"AC Power:"];
    if (ac.location == NSNotFound) return nil;
    NSNumber *sleep = RVPowerNumber([custom substringFromIndex:NSMaxRange(ac)], @"sleep");
    NSString *general = RVPowerRead(@[@"-g"]);
    if (!general) return nil;
    NSNumber *disabled = RVPowerNumber(general, @"SleepDisabled");
    // pmset omits SleepDisabled on some older systems when it is zero.
    return sleep ? @{@"sleep":sleep, @"disablesleep":disabled ?: @0} : nil;
}
static inline BOOL RVPowerAuthorize(NSString *command) {
    // Commands below contain only constant tool paths and validated integers.
    NSString *source = [NSString stringWithFormat:@"do shell script \"%@\" with administrator privileges", command];
    NSDictionary *error = nil;
    NSAppleScript *script = [[NSAppleScript alloc] initWithSource:source];
    return [script executeAndReturnError:&error] != nil && !error;
}
static inline BOOL RVReceiverPowerConfigure(void) {
    NSDictionary *current = RVReceiverPowerCurrent();
    if (!current) return NO;
    if ([current[@"sleep"] integerValue] == 0 && [current[@"disablesleep"] integerValue] == 1) return YES;
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:@"re.voyage.rescue"];
    if (![prefs dictionaryForKey:RVReceiverPowerBackupKey]) {
        [prefs setObject:current forKey:RVReceiverPowerBackupKey];
        if (![prefs synchronize]) return NO;
    }
    if (!RVPowerAuthorize(@"/usr/bin/pmset -c sleep 0 && /usr/bin/pmset -a disablesleep 1")) return NO;
    current = RVReceiverPowerCurrent();
    return current && [current[@"sleep"] integerValue] == 0 && [current[@"disablesleep"] integerValue] == 1;
}
static inline NSString *RVReceiverPowerRestoreCommand(NSDictionary *saved, NSDictionary *current) {
    NSMutableArray *commands = [NSMutableArray new];
    for (NSString *key in @[@"sleep", @"disablesleep"]) {
        id value = saved[key];
        if (![value isKindOfClass:NSNumber.class] || [value integerValue] < 0 ||
            [value integerValue] > ([key isEqualToString:@"sleep"] ? 1440 : 1)) return nil;
        NSInteger applied = [key isEqualToString:@"sleep"] ? 0 : 1;
        if ([current[key] isKindOfClass:NSNumber.class] && [current[key] integerValue] == applied &&
            [value integerValue] != applied)
            [commands addObject:[NSString stringWithFormat:@"/usr/bin/pmset %@ %@ %ld",
                [key isEqualToString:@"sleep"] ? @"-c" : @"-a", key, (long)[value integerValue]]];
    }
    return [commands componentsJoinedByString:@" && "];
}
static inline BOOL RVReceiverPowerRestore(void) {
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:@"re.voyage.rescue"];
    NSDictionary *saved = [prefs dictionaryForKey:RVReceiverPowerBackupKey];
    if (!saved) return YES;
    NSDictionary *current = RVReceiverPowerCurrent();
    if (!current) return NO;
    NSString *command = RVReceiverPowerRestoreCommand(saved, current);
    if (!command || (command.length && !RVPowerAuthorize(command))) return NO;
    if (command.length) {
        NSDictionary *result = RVReceiverPowerCurrent();
        if (!result) return NO;
        for (NSString *key in @[@"sleep", @"disablesleep"]) {
            NSInteger applied = [key isEqualToString:@"sleep"] ? 0 : 1;
            if ([current[key] integerValue] == applied && ![result[key] isEqual:saved[key]]) return NO;
        }
    }
    [prefs removeObjectForKey:RVReceiverPowerBackupKey];
    return [prefs synchronize];
}
