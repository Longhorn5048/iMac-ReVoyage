#import <AppKit/AppKit.h>
#include "../src/tb_gesture_bridge.h"
#include <assert.h>
#include <stdio.h>

const char *tb_i18n_get(const char *key) { return key; }
int main(void) { @autoreleasepool {
    tb_receiver_install_lifecycle_menu(); // No NSApplication/menu/window is created.
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    assert(!tb_receiver_host_is_sleeping());
    [workspace postNotificationName:NSWorkspaceScreensDidSleepNotification object:nil];
    assert(!tb_receiver_host_is_sleeping()); // Display sleep cannot suspend the host.
    [workspace postNotificationName:NSWorkspaceWillSleepNotification object:nil];
    assert(tb_receiver_host_is_sleeping());
    [workspace postNotificationName:NSWorkspaceScreensDidWakeNotification object:nil];
    assert(tb_receiver_host_is_sleeping());
    [workspace postNotificationName:NSWorkspaceDidWakeNotification object:nil];
    assert(!tb_receiver_host_is_sleeping());
    puts("Receiver host power notification isolation passed (no physical sleep)");
} return 0; }
