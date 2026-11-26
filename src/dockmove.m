#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libgen.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/thread_status.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <ptrauth.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

typedef uint64_t CGSSpaceID;

extern int CGSMainConnectionID(void);
extern CFArrayRef CGSCopyManagedDisplaySpaces(int cid);
extern int CGSSpaceGetType(int cid, CGSSpaceID sid);
extern CFArrayRef SLSCopySpacesForWindows(int cid, int mask, CFArrayRef windowList);
extern CFStringRef SLSCopyManagedDisplayForWindow(int cid, uint32_t wid);
extern CFStringRef SLSCopyBestManagedDisplayForRect(int cid, CGRect rect);
extern CGError SLSGetWindowBounds(int cid, uint32_t wid, CGRect *frame);

static const int kCGSSpaceUser = 0;
static const int kCGSSpaceFullscreen = 4;
static const int kSpacesMaskAll = 0x7;
static const uint64_t kSuccessMarker = 0x79616265;
static const uint64_t kToggleDebounceNanoseconds = 800000000;

static kern_return_t (*g_thread_convert_thread_state)(thread_act_t thread, int direction,
                                                      thread_state_flavor_t flavor,
                                                      thread_state_t in_state,
                                                      mach_msg_type_number_t in_state_count,
                                                      thread_state_t out_state,
                                                      mach_msg_type_number_t *out_state_count);

static NSString *socket_path(void);

static const unsigned char kArm64ShellCodeTemplate[] = {
    0xFF, 0xC3, 0x00, 0xD1, 0xFD, 0x7B, 0x02, 0xA9, 0xFD, 0x83, 0x00, 0x91,
    0xA0, 0xC3, 0x1F, 0xB8, 0xE1, 0x0B, 0x00, 0xF9, 0xE0, 0x23, 0x00, 0x91,
    0x08, 0x00, 0x80, 0xD2, 0xE8, 0x07, 0x00, 0xF9, 0xE1, 0x03, 0x08, 0xAA,
    0xE2, 0x01, 0x00, 0x10, 0xE2, 0x23, 0xC1, 0xDA, 0xE3, 0x03, 0x08, 0xAA,
    0x49, 0x01, 0x00, 0x10, 0x29, 0x01, 0x40, 0xF9, 0x20, 0x01, 0x3F, 0xD6,
    0xA0, 0x4C, 0x8C, 0xD2, 0x20, 0x2C, 0xAF, 0xF2, 0x09, 0x00, 0x00, 0x10,
    0x20, 0x01, 0x1F, 0xD6, 0xFD, 0x7B, 0x42, 0xA9, 0xFF, 0xC3, 0x00, 0x91,
    0xC0, 0x03, 0x5F, 0xD6, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x7F, 0x23, 0x03, 0xD5, 0xFF, 0xC3, 0x00, 0xD1, 0xFD, 0x7B, 0x02, 0xA9,
    0xFD, 0x83, 0x00, 0x91, 0xA0, 0xC3, 0x1F, 0xB8, 0xE1, 0x0B, 0x00, 0xF9,
    0x21, 0x00, 0x80, 0xD2, 0x60, 0x01, 0x00, 0x10, 0x09, 0x01, 0x00, 0x10,
    0x29, 0x01, 0x40, 0xF9, 0x20, 0x01, 0x3F, 0xD6, 0x09, 0x00, 0x80, 0x52,
    0xE0, 0x03, 0x09, 0xAA, 0xFD, 0x7B, 0x42, 0xA9, 0xFF, 0xC3, 0x00, 0x91,
    0xFF, 0x0F, 0x5F, 0xD6,
};

static void fail(NSString *message) {
    fprintf(stderr, "%s\n", message.UTF8String);
    exit(1);
}

static NSString *space_type_label(CGSSpaceID sid) {
    int type = CGSSpaceGetType(CGSMainConnectionID(), sid);
    if (type == kCGSSpaceUser) return @"user";
    if (type == kCGSSpaceFullscreen) return @"fullscreen";
    return [NSString stringWithFormat:@"type-%d", type];
}

static NSArray<NSDictionary *> *managed_display_spaces(void) {
    CFArrayRef raw = CGSCopyManagedDisplaySpaces(CGSMainConnectionID());
    if (!raw) return @[];
    return CFBridgingRelease(raw);
}

static NSString *main_display_uuid(void) {
    CFUUIDRef uuid = CGDisplayCreateUUIDFromDisplayID(CGMainDisplayID());
    if (!uuid) return nil;
    CFStringRef uuid_string = CFUUIDCreateString(NULL, uuid);
    CFRelease(uuid);
    return uuid_string ? CFBridgingRelease(uuid_string) : nil;
}

static BOOL display_identifiers_match(NSString *left, NSString *right) {
    if (!left || !right) return left == right;
    if ([left isEqualToString:right]) return YES;

    NSString *main_uuid = nil;
    if ([left isEqualToString:@"Main"]) {
        main_uuid = main_display_uuid();
        return [main_uuid isEqualToString:right];
    }
    if ([right isEqualToString:@"Main"]) {
        main_uuid = main_display_uuid();
        return [main_uuid isEqualToString:left];
    }
    return NO;
}

static NSString *window_display_uuid(uint32_t wid) {
    CFStringRef display = SLSCopyManagedDisplayForWindow(CGSMainConnectionID(), wid);
    if (display) return CFBridgingRelease(display);

    CGRect frame = CGRectZero;
    if (SLSGetWindowBounds(CGSMainConnectionID(), wid, &frame) != kCGErrorSuccess) {
        return nil;
    }

    display = SLSCopyBestManagedDisplayForRect(CGSMainConnectionID(), frame);
    return display ? CFBridgingRelease(display) : nil;
}

static NSArray<NSNumber *> *space_ids_for_window(uint32_t wid) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt32Type, &wid);
    const void *values[] = {number};
    CFArrayRef window_list = CFArrayCreate(NULL, values, 1, &kCFTypeArrayCallBacks);
    CFRelease(number);

    CFArrayRef raw = SLSCopySpacesForWindows(CGSMainConnectionID(), kSpacesMaskAll, window_list);
    CFRelease(window_list);
    if (!raw) return @[];
    return CFBridgingRelease(raw);
}

typedef AXError (*AXUIElementGetWindowFunction)(AXUIElementRef, uint32_t *);

static AXUIElementGetWindowFunction ax_window_id_function(void) {
    return (AXUIElementGetWindowFunction) dlsym(RTLD_DEFAULT, "_AXUIElementGetWindow");
}

static NSArray<NSNumber *> *space_assigned_window_ids_for_pid(pid_t pid) {
    CFArrayRef raw = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    NSArray<NSDictionary *> *windows = CFBridgingRelease(raw);
    NSMutableOrderedSet<NSNumber *> *ids = [NSMutableOrderedSet orderedSet];

    for (NSDictionary *window in windows) {
        if ([window[(id) kCGWindowOwnerPID] intValue] != pid ||
            [window[(id) kCGWindowLayer] intValue] != 0) {
            continue;
        }

        NSNumber *wid = window[(id) kCGWindowNumber];
        if (wid && space_ids_for_window(wid.unsignedIntValue).count > 0) {
            [ids addObject:wid];
        }
    }

    return ids.array;
}

static NSArray<NSNumber *> *accessibility_window_ids_for_pid(pid_t pid) {
    AXUIElementGetWindowFunction get_window = ax_window_id_function();
    if (!get_window) return @[];

    AXUIElementRef application = AXUIElementCreateApplication(pid);
    CFTypeRef raw_windows = NULL;
    AXError error = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute, &raw_windows);
    CFRelease(application);
    if (error != kAXErrorSuccess || !raw_windows) return @[];
    if (CFGetTypeID(raw_windows) != CFArrayGetTypeID()) {
        CFRelease(raw_windows);
        return @[];
    }

    NSArray *windows = CFBridgingRelease(raw_windows);
    NSMutableOrderedSet<NSNumber *> *ids = [NSMutableOrderedSet orderedSet];
    for (id value in windows) {
        AXUIElementRef window = (__bridge AXUIElementRef) value;
        uint32_t wid = 0;
        if (get_window(window, &wid) == kAXErrorSuccess && wid != 0 &&
            space_ids_for_window(wid).count > 0) {
            [ids addObject:@(wid)];
        }
    }
    return ids.array;
}

static NSArray<NSNumber *> *movable_window_ids_for_application(pid_t pid) {
    NSArray<NSNumber *> *ax_ids = accessibility_window_ids_for_pid(pid);
    return ax_ids.count > 0 ? ax_ids : space_assigned_window_ids_for_pid(pid);
}

// NSRunningApplication's changing properties are updated on main run-loop turns.
// Sleeping without running the loop can leave hidden/active and the workspace's
// application list stale for the entire lifetime of this short-lived process.
static void wait_for_workspace_update(NSTimeInterval seconds) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static uint64_t monotonic_nanoseconds(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) fail(@"could not read the monotonic clock");
    return (uint64_t) now.tv_sec * 1000000000 + (uint64_t) now.tv_nsec;
}

static uint64_t toggle_key_hash(NSString *key) {
    uint64_t hash = 14695981039346656037ULL;
    const unsigned char *bytes = (const unsigned char *) key.UTF8String;
    for (; *bytes; ++bytes) {
        hash = (hash ^ *bytes) * 1099511628211ULL;
    }
    return hash;
}

// A hotkey can start another dockmove while an earlier reveal is still retrying.
// Keep only one toggle in flight for each selector, and coalesce nearby repeats.
static int acquire_toggle_lock(NSString *key) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"dockmove-toggle-%016llx.lock", toggle_key_hash(key)]];
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) fail([NSString stringWithFormat:@"could not open toggle lock: %s", strerror(errno)]);

    struct stat info;
    if (fstat(fd, &info) != 0 || !S_ISREG(info.st_mode) || info.st_uid != getuid()) {
        close(fd);
        fail(@"toggle lock is not a regular file owned by this user");
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int error = errno;
        close(fd);
        if (error == EWOULDBLOCK) return -1;
        fail([NSString stringWithFormat:@"could not lock toggle: %s", strerror(error)]);
    }

    uint64_t previous = 0;
    uint64_t now = monotonic_nanoseconds();
    if (pread(fd, &previous, sizeof(previous), 0) == sizeof(previous) &&
        now >= previous && now - previous < kToggleDebounceNanoseconds) {
        (void) pwrite(fd, &now, sizeof(now), 0);
        close(fd);
        return -1;
    }
    return fd;
}

static void finish_toggle(int fd) {
    uint64_t now = monotonic_nanoseconds();
    if (pwrite(fd, &now, sizeof(now), 0) != sizeof(now)) {
        fprintf(stderr, "could not record toggle time: %s\n", strerror(errno));
    }
    close(fd);
}

typedef NS_ENUM(NSInteger, BridgedMoveResult) {
    BridgedMoveUnavailable,
    BridgedMoveSucceeded,
    BridgedMoveSticky,
    BridgedMoveFailed,
};

static id perform_wm_bridge_operation(id operation) {
    SEL selector = sel_registerName("performWithWMBridgeDelegate");
    if (!operation || ![operation respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL)) objc_msgSend)(operation, selector);
}

static BridgedMoveResult move_window_via_bridge(uint32_t wid, uint64_t sid) {
    Class operation_class = NSClassFromString(@"SLSBridgedMoveWindowsToManagedSpaceOperation");
    SEL initializer = sel_registerName("initWithWindows:spaceID:");
    SEL performer = sel_registerName("performWithWMBridgeDelegate");
    if (!operation_class ||
        ![operation_class instancesRespondToSelector:initializer] ||
        ![operation_class instancesRespondToSelector:performer]) {
        return BridgedMoveUnavailable;
    }

    id allocated = ((id (*)(id, SEL)) objc_msgSend)((id) operation_class, sel_registerName("alloc"));
    id operation = ((id (*)(id, SEL, id, uint64_t)) objc_msgSend)(
        allocated, initializer, @[@(wid)], sid);
    if (!operation || !perform_wm_bridge_operation(operation)) {
        return BridgedMoveFailed;
    }

    for (int attempt = 0; attempt < 50; ++attempt) {
        NSArray<NSNumber *> *spaces = space_ids_for_window(wid);
        if (spaces.count == 1 && [spaces containsObject:@(sid)]) {
            return BridgedMoveSucceeded;
        }
        if (spaces.count > 1 && [spaces containsObject:@(sid)]) {
            return BridgedMoveSticky;
        }
        usleep(20000);
    }

    return BridgedMoveFailed;
}

static NSArray<NSDictionary *> *space_records_for_display(NSString *display_uuid) {
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (NSDictionary *display_info in managed_display_spaces()) {
        NSString *candidate = display_info[@"Display Identifier"];
        if (display_uuid && !display_identifiers_match(candidate, display_uuid)) continue;

        NSDictionary *current_space = display_info[@"Current Space"];
        uint64_t current_sid = [current_space[@"ManagedSpaceID"] unsignedLongLongValue];
        NSInteger user_index = 0;
        NSInteger all_index = 0;

        for (NSDictionary *space_info in display_info[@"Spaces"]) {
            all_index += 1;
            uint64_t sid = [space_info[@"ManagedSpaceID"] unsignedLongLongValue];
            NSString *type = space_type_label(sid);
            NSNumber *user_value = nil;
            if ([type isEqualToString:@"user"]) {
                user_index += 1;
                user_value = @(user_index);
            }

            [records addObject:@{
                @"display_uuid": candidate ?: @"",
                @"space_id": @(sid),
                @"current": @(sid == current_sid),
                @"type": type,
                @"all_index": @(all_index),
                @"user_index": user_value ?: [NSNull null],
            }];
        }
    }
    return records;
}

static NSArray<NSDictionary *> *space_records_for_window(uint32_t wid,
                                                          NSString *display_uuid,
                                                          BOOL explicit_display) {
    NSArray<NSDictionary *> *records = space_records_for_display(display_uuid);
    if (records.count > 0 || explicit_display) return records;

    // SkyLight can name a managed display "Main" while identifying its windows
    // by UUID. A window's assigned Space identifies the display in that case.
    NSSet<NSNumber *> *window_spaces = [NSSet setWithArray:space_ids_for_window(wid)];
    NSString *matched_display = nil;
    for (NSDictionary *record in space_records_for_display(nil)) {
        if (![window_spaces containsObject:record[@"space_id"]]) continue;
        NSString *candidate = record[@"display_uuid"];
        if (matched_display && ![matched_display isEqualToString:candidate]) {
            return @[];
        }
        matched_display = candidate;
    }
    return matched_display ? space_records_for_display(matched_display) : records;
}

static void command_list_spaces(void) {
    for (NSDictionary *record in space_records_for_display(nil)) {
        NSString *user_index = record[@"user_index"] == [NSNull null]
            ? @"-"
            : [record[@"user_index"] stringValue];
        printf("display=%s space_id=%llu type=%s current=%s all_index=%s user_index=%s\n",
               [record[@"display_uuid"] UTF8String],
               [record[@"space_id"] unsignedLongLongValue],
               [record[@"type"] UTF8String],
               [record[@"current"] boolValue] ? "yes" : "no",
               [[record[@"all_index"] stringValue] UTF8String],
               user_index.UTF8String);
    }
}

static void command_list_windows(void) {
    CFArrayRef raw = CGWindowListCopyWindowInfo(kCGWindowListOptionAll, kCGNullWindowID);
    NSArray *windows = CFBridgingRelease(raw);
    for (NSDictionary *window in windows) {
        int layer = [window[(id) kCGWindowLayer] intValue];
        if (layer != 0) continue;

        NSNumber *wid = window[(id) kCGWindowNumber];
        pid_t pid = [window[(id) kCGWindowOwnerPID] intValue];
        NSString *owner = window[(id) kCGWindowOwnerName] ?: @"";
        NSString *title = window[(id) kCGWindowName] ?: @"";
        NSRunningApplication *application =
            [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bundle_id = application.bundleIdentifier ?: @"";
        NSDictionary *bounds = window[(id) kCGWindowBounds] ?: @{};

        printf("window_id=%u pid=%d bundle_id=%s owner=%s title=%s bounds=%s\n",
               wid.unsignedIntValue,
               pid,
               bundle_id.UTF8String,
               owner.UTF8String,
               title.UTF8String,
               [[bounds description] UTF8String]);
    }
}

static void command_list_apps(void) {
    NSArray<NSRunningApplication *> *applications =
        [[NSWorkspace sharedWorkspace].runningApplications
            sortedArrayUsingComparator:^NSComparisonResult(NSRunningApplication *left,
                                                            NSRunningApplication *right) {
                return [(left.localizedName ?: @"")
                    localizedCaseInsensitiveCompare:(right.localizedName ?: @"")];
            }];

    for (NSRunningApplication *application in applications) {
        if (application.activationPolicy != NSApplicationActivationPolicyRegular ||
            application.terminated) {
            continue;
        }

        NSArray<NSNumber *> *window_ids =
            space_assigned_window_ids_for_pid(application.processIdentifier);
        NSMutableArray<NSString *> *id_strings = [NSMutableArray arrayWithCapacity:window_ids.count];
        for (NSNumber *wid in window_ids) {
            [id_strings addObject:wid.stringValue];
        }

        printf("pid=%d name=%s bundle_id=%s active=%s hidden=%s windows=%s\n",
               application.processIdentifier,
               (application.localizedName ?: @"").UTF8String,
               (application.bundleIdentifier ?: @"").UTF8String,
               application.active ? "yes" : "no",
               application.hidden ? "yes" : "no",
               [[id_strings componentsJoinedByString:@","] UTF8String]);
    }
}

static uint32_t frontmost_window_id(void) {
    NSRunningApplication *frontmost = [NSWorkspace sharedWorkspace].frontmostApplication;
    if (!frontmost) return 0;

    AXUIElementRef application = AXUIElementCreateApplication(frontmost.processIdentifier);
    CFTypeRef focused_value = NULL;
    AXError error = AXUIElementCopyAttributeValue(
        application, kAXFocusedWindowAttribute, &focused_value);
    CFRelease(application);

    if (error == kAXErrorSuccess && focused_value) {
        AXUIElementGetWindowFunction get_window = ax_window_id_function();
        uint32_t wid = 0;
        if (get_window &&
            get_window((AXUIElementRef) focused_value, &wid) == kAXErrorSuccess &&
            wid != 0) {
            CFRelease(focused_value);
            return wid;
        }
        CFRelease(focused_value);
    }

    CGWindowListOption options =
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements;
    CFArrayRef raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID);
    NSArray<NSDictionary *> *windows = CFBridgingRelease(raw);
    uint32_t first_layer_zero_window = 0;
    uint32_t largest_window = 0;
    CGFloat largest_area = 0.0;

    for (NSDictionary *window in windows) {
        if ([window[(id) kCGWindowOwnerPID] intValue] != frontmost.processIdentifier ||
            [window[(id) kCGWindowLayer] intValue] != 0) {
            continue;
        }

        uint32_t wid = [window[(id) kCGWindowNumber] unsignedIntValue];
        if (!first_layer_zero_window) first_layer_zero_window = wid;

        CGRect bounds = CGRectZero;
        if (!CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef) window[(id) kCGWindowBounds], &bounds)) {
            continue;
        }

        CGFloat area = bounds.size.width * bounds.size.height;
        if (area > largest_area) {
            largest_area = area;
            largest_window = wid;
        }

        // CGWindowList includes tiny helper surfaces owned by otherwise normal
        // applications. Preserve z-order, but skip those when AX permission is
        // unavailable and we have to infer the focused window.
        if (bounds.size.width >= 100.0 && bounds.size.height >= 100.0) {
            return wid;
        }
    }

    return largest_window ?: first_layer_zero_window;
}

static NSRunningApplication *running_application_for_selector(NSString *bundle_id,
                                                               pid_t pid,
                                                               NSString *name) {
    NSMutableArray<NSRunningApplication *> *matches = [NSMutableArray array];
    for (NSRunningApplication *application in [NSWorkspace sharedWorkspace].runningApplications) {
        if (application.terminated) continue;

        BOOL match = NO;
        if (bundle_id) {
            match = [application.bundleIdentifier isEqualToString:bundle_id];
        } else if (pid) {
            match = application.processIdentifier == pid;
        } else if (name) {
            match = [application.localizedName caseInsensitiveCompare:name] == NSOrderedSame;
        }
        if (match) [matches addObject:application];
    }

    if (matches.count > 1) {
        fail([NSString stringWithFormat:
            @"application selector matched %lu processes; use --pid to select one",
            (unsigned long) matches.count]);
    }
    return matches.firstObject;
}

static BOOL open_application_without_activation(NSString *bundle_id) {
    NSURL *url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bundle_id];
    if (!url) return NO;

    NSWorkspaceOpenConfiguration *configuration = [NSWorkspaceOpenConfiguration configuration];
    configuration.activates = NO;
    configuration.addsToRecentItems = NO;
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                          configuration:configuration
                                      completionHandler:nil];
    return YES;
}

static NSArray<NSNumber *> *wait_for_movable_windows(pid_t pid) {
    for (int attempt = 0; attempt < 300; ++attempt) {
        NSArray<NSNumber *> *window_ids = movable_window_ids_for_application(pid);
        if (window_ids.count > 0) return window_ids;
        wait_for_workspace_update(0.1);
    }
    return @[];
}

static NSRunningApplication *application_for_pid(pid_t pid) {
    return [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
}

// Hiding and unhiding are asynchronous. In particular, Chrome-hosted apps can
// report an unhidden process before their windows are usable again, so callers
// must refresh their window list after this succeeds.
static BOOL unhide_application_and_wait(pid_t pid) {
    NSRunningApplication *application = application_for_pid(pid);
    if (!application || application.terminated || ![application unhide]) return NO;

    for (int attempt = 0; attempt < 50; ++attempt) {
        NSRunningApplication *current = application_for_pid(pid);
        if (!current || current.terminated) return NO;
        if (!current.hidden) return YES;
        wait_for_workspace_update(0.04);
    }
    return NO;
}

static BOOL hide_application_and_wait(pid_t pid) {
    NSRunningApplication *application = application_for_pid(pid);
    if (!application || application.terminated || ![application hide]) return NO;

    for (int attempt = 0; attempt < 50; ++attempt) {
        NSRunningApplication *current = application_for_pid(pid);
        if (!current || current.terminated) return NO;
        if (current.hidden) return YES;
        wait_for_workspace_update(0.04);
    }
    return NO;
}

static void command_window_space(uint32_t wid) {
    NSString *display_uuid = window_display_uuid(wid) ?: @"";
    NSArray<NSNumber *> *spaces = space_ids_for_window(wid);
    printf("window_id=%u display=%s spaces=", wid, display_uuid.UTF8String);
    for (NSUInteger i = 0; i < spaces.count; ++i) {
        printf("%s%llu", i == 0 ? "" : ",", spaces[i].unsignedLongLongValue);
    }
    printf("\n");
}

static uint64_t resolve_space_id_from_index(uint32_t wid, NSInteger requested_index, NSString *display_override) {
    NSString *display_uuid = display_override ?: window_display_uuid(wid);
    if (!display_uuid) {
        fail(@"unable to determine the window's display");
    }

    for (NSDictionary *record in space_records_for_window(wid, display_uuid,
                                                           display_override != nil)) {
        NSNumber *user_index = record[@"user_index"];
        if (user_index != (id) [NSNull null] && user_index.integerValue == requested_index) {
            return [record[@"space_id"] unsignedLongLongValue];
        }
    }

    fail([NSString stringWithFormat:@"no user space %ld found on display %@", (long) requested_index, display_uuid]);
    return 0;
}

static uint64_t resolve_current_space_id(uint32_t wid, NSString *display_override) {
    NSString *display_uuid = display_override ?: window_display_uuid(wid);
    if (!display_uuid) {
        fail(@"unable to determine the window's display");
    }

    for (NSDictionary *record in space_records_for_window(wid, display_uuid,
                                                           display_override != nil)) {
        if (![record[@"current"] boolValue]) continue;
        if (![record[@"type"] isEqualToString:@"user"]) {
            fail(@"the current Space is not a regular desktop Space");
        }
        return [record[@"space_id"] unsignedLongLongValue];
    }

    fail([NSString stringWithFormat:@"no current Space found on display %@", display_uuid]);
    return 0;
}

static pid_t window_owner_pid(uint32_t wid) {
    CFArrayRef raw = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, wid);
    NSArray<NSDictionary *> *windows = CFBridgingRelease(raw);
    NSDictionary *window = windows.firstObject;
    return [window[(id) kCGWindowOwnerPID] intValue];
}

static BOOL focus_window(uint32_t wid) {
    pid_t pid = window_owner_pid(wid);
    NSRunningApplication *application =
        [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    if (!application) return NO;

    // Activation is asynchronous; toggle-app verifies the frontmost app below.
    BOOL activated = [application activateWithOptions:0];
    AXUIElementGetWindowFunction get_window = ax_window_id_function();
    if (!get_window) return activated;

    AXUIElementRef ax_application = AXUIElementCreateApplication(pid);
    CFTypeRef raw_windows = NULL;
    AXError error = AXUIElementCopyAttributeValue(
        ax_application, kAXWindowsAttribute, &raw_windows);
    CFRelease(ax_application);
    if (error != kAXErrorSuccess || !raw_windows) return activated;
    if (CFGetTypeID(raw_windows) != CFArrayGetTypeID()) {
        CFRelease(raw_windows);
        return activated;
    }

    NSArray *windows = CFBridgingRelease(raw_windows);
    for (id value in windows) {
        AXUIElementRef window = (__bridge AXUIElementRef) value;
        uint32_t candidate = 0;
        if (get_window(window, &candidate) != kAXErrorSuccess || candidate != wid) {
            continue;
        }
        return AXUIElementPerformAction(window, kAXRaiseAction) == kAXErrorSuccess || activated;
    }

    return activated;
}

static BOOL focus_application_window_with_retries(pid_t pid, uint32_t preferred_wid) {
    for (int attempt = 0; attempt < 40; ++attempt) {
        NSRunningApplication *application = application_for_pid(pid);
        if (!application || application.terminated) return NO;
        if (application.hidden) return NO;
        if (attempt > 0 &&
            [NSWorkspace sharedWorkspace].frontmostApplication.processIdentifier == pid) {
            return YES;
        }

        NSArray<NSNumber *> *window_ids = movable_window_ids_for_application(pid);
        uint32_t wid = [window_ids containsObject:@(preferred_wid)]
            ? preferred_wid
            : window_ids.firstObject.unsignedIntValue;
        if (wid) focus_window(wid);

        NSRunningApplication *frontmost = [NSWorkspace sharedWorkspace].frontmostApplication;
        if (frontmost.processIdentifier == pid) return YES;
        wait_for_workspace_update(0.05);
    }
    return NO;
}

static int connect_payload_socket(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd == -1) return -1;

    struct sockaddr_un address = {0};
    address.sun_family = AF_UNIX;
    strlcpy(address.sun_path, socket_path().fileSystemRepresentation, sizeof(address.sun_path));

    if (connect(fd, (struct sockaddr *) &address, sizeof(address)) == -1) {
        close(fd);
        return -1;
    }

    return fd;
}

static NSString *send_payload_command(NSString *command) {
    int fd = connect_payload_socket();
    if (fd == -1) return nil;

    NSData *data = [[command stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (write(fd, data.bytes, data.length) != (ssize_t) data.length) {
        close(fd);
        return nil;
    }

    char buffer[256] = {0};
    ssize_t bytes = read(fd, buffer, sizeof(buffer) - 1);
    close(fd);
    if (bytes <= 0) return nil;
    return [[NSString alloc] initWithBytes:buffer length:(NSUInteger) bytes encoding:NSUTF8StringEncoding];
}

static BOOL payload_is_alive(void) {
    NSString *reply = send_payload_command(@"ping");
    return reply && [reply hasPrefix:@"pong"];
}

static pid_t dock_pid(void) {
    NSArray<NSRunningApplication *> *apps = [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.apple.dock"];
    for (NSRunningApplication *app in apps) {
        if (app.finishedLaunching) return app.processIdentifier;
    }
    return 0;
}

static uid_t dock_uid(void) {
    pid_t pid = dock_pid();
    if (!pid) return getuid();

    struct proc_bsdinfo info = {0};
    int bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, PROC_PIDTBSDINFO_SIZE);
    if (bytes != PROC_PIDTBSDINFO_SIZE) return getuid();
    return info.pbi_uid;
}

static NSString *socket_path(void) {
    return [NSString stringWithFormat:@"/tmp/dockmove.%u.sock", dock_uid()];
}

static NSString *payload_path_for_executable(const char *argv0) {
    char resolved[PATH_MAX] = {0};
    if (!realpath(argv0, resolved)) return nil;

    char directory[PATH_MAX] = {0};
    strlcpy(directory, resolved, sizeof(directory));
    char *dir = dirname(directory);

    return [NSString stringWithFormat:@"%s/dockmove-payload.dylib", dir];
}

static int inject_payload(NSString *payload_path) {
    if (![[NSFileManager defaultManager] fileExistsAtPath:payload_path]) {
        fprintf(stderr, "payload not found at %s\n", payload_path.UTF8String);
        return 1;
    }

    pid_t pid = dock_pid();
    if (!pid) {
        fprintf(stderr, "could not locate Dock.app\n");
        return 1;
    }

    mach_port_t task = MACH_PORT_NULL;
    kern_return_t error = task_for_pid(mach_task_self(), pid, &task);
    if (error != KERN_SUCCESS) {
        fprintf(stderr, "task_for_pid(Dock) failed: %s\n", mach_error_string(error));
        fprintf(stderr, "This usually means SIP/debug restrictions or insufficient privileges.\n");
        return 1;
    }

    mach_vm_address_t stack = 0;
    mach_vm_address_t code = 0;
    const vm_size_t stack_size = 16 * 1024;
    uint64_t stack_marker = 0xCAFEBABE;

    if (mach_vm_allocate(task, &stack, stack_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        fprintf(stderr, "failed to allocate remote stack\n");
        return 1;
    }

    if (mach_vm_write(task, stack, (vm_offset_t) &stack_marker, (mach_msg_type_number_t) sizeof(stack_marker)) != KERN_SUCCESS) {
        fprintf(stderr, "failed to write remote stack\n");
        return 1;
    }

    if (vm_protect(task, stack, stack_size, true, VM_PROT_READ | VM_PROT_WRITE) != KERN_SUCCESS) {
        fprintf(stderr, "failed to protect remote stack\n");
        return 1;
    }

    const size_t code_size = sizeof(kArm64ShellCodeTemplate) + 16 + PATH_MAX;
    uint8_t *shellcode = calloc(1, code_size);
    memcpy(shellcode, kArm64ShellCodeTemplate, sizeof(kArm64ShellCodeTemplate));

    uint64_t pthread_address =
        (uint64_t) ptrauth_strip(dlsym(RTLD_DEFAULT, "pthread_create_from_mach_thread"), ptrauth_key_function_pointer);
    uint64_t dlopen_address =
        (uint64_t) ptrauth_strip(dlsym(RTLD_DEFAULT, "dlopen"), ptrauth_key_function_pointer);
    memcpy(shellcode + 88, &pthread_address, sizeof(uint64_t));
    memcpy(shellcode + 160, &dlopen_address, sizeof(uint64_t));
    strlcpy((char *) shellcode + 168, payload_path.fileSystemRepresentation, PATH_MAX);

    if (mach_vm_allocate(task, &code, code_size, VM_FLAGS_ANYWHERE) != KERN_SUCCESS) {
        fprintf(stderr, "failed to allocate remote code segment\n");
        free(shellcode);
        return 1;
    }

    if (mach_vm_write(task, code, (vm_offset_t) shellcode, (mach_msg_type_number_t) code_size) != KERN_SUCCESS) {
        fprintf(stderr, "failed to write remote code segment\n");
        free(shellcode);
        return 1;
    }
    free(shellcode);

    if (vm_protect(task, code, code_size, false, VM_PROT_EXECUTE | VM_PROT_READ) != KERN_SUCCESS) {
        fprintf(stderr, "failed to make remote code executable\n");
        return 1;
    }

    void *kernel = dlopen("/usr/lib/system/libsystem_kernel.dylib", RTLD_GLOBAL | RTLD_LAZY);
    if (!kernel) {
        fprintf(stderr, "failed to open libsystem_kernel.dylib\n");
        return 1;
    }
    g_thread_convert_thread_state = dlsym(kernel, "thread_convert_thread_state");
    dlclose(kernel);
    if (!g_thread_convert_thread_state) {
        fprintf(stderr, "failed to resolve thread_convert_thread_state\n");
        return 1;
    }

    thread_act_t thread = MACH_PORT_NULL;
    error = thread_create(task, &thread);
    if (error != KERN_SUCCESS) {
        fprintf(stderr, "failed to create remote thread: %s\n", mach_error_string(error));
        return 1;
    }

    arm_thread_state64_t thread_state = {};
    arm_thread_state64_t machine_thread_state = {};
    mach_msg_type_number_t thread_count = ARM_THREAD_STATE64_COUNT;
    mach_msg_type_number_t machine_thread_count = ARM_THREAD_STATE64_COUNT;

    __darwin_arm_thread_state64_set_pc_fptr(thread_state, ptrauth_sign_unauthenticated((void *) code, ptrauth_key_asia, 0));
    __darwin_arm_thread_state64_set_sp(thread_state, stack + (stack_size / 2));

    error = g_thread_convert_thread_state(thread, 2, ARM_THREAD_STATE64,
                                          (thread_state_t) &thread_state, thread_count,
                                          (thread_state_t) &machine_thread_state, &machine_thread_count);
    if (error != KERN_SUCCESS) {
        fprintf(stderr, "failed to convert thread state: %s\n", mach_error_string(error));
        return 1;
    }

    error = thread_terminate(thread);
    if (error != KERN_SUCCESS) {
        fprintf(stderr, "failed to terminate staging thread: %s\n", mach_error_string(error));
        return 1;
    }

    error = thread_create_running(task, ARM_THREAD_STATE64, (thread_state_t) &machine_thread_state, machine_thread_count, &thread);
    if (error != KERN_SUCCESS) {
        fprintf(stderr, "failed to start remote thread: %s\n", mach_error_string(error));
        return 1;
    }

    usleep(15000);

    for (int i = 0; i < 10; ++i) {
        mach_msg_type_number_t current_count = ARM_THREAD_STATE64_COUNT;
        error = thread_get_state(thread, ARM_THREAD_STATE64, (thread_state_t) &thread_state, &current_count);
        if (error == KERN_SUCCESS && thread_state.__x[0] == kSuccessMarker) {
            thread_terminate(thread);
            return 0;
        }
        usleep(20000);
    }

    thread_terminate(thread);
    fprintf(stderr, "injection timed out before the loader thread reported success\n");
    return 1;
}

static void ensure_payload_loaded(NSString *payload_path) {
    if (payload_is_alive()) return;
    if (inject_payload(payload_path) != 0) exit(1);

    for (int i = 0; i < 20; ++i) {
        if (payload_is_alive()) return;
        usleep(50000);
    }

    fail(@"payload injection completed but the Dock payload socket never came up");
}

static void command_move_window(uint32_t wid, uint64_t sid, NSString *payload_path) {
    NSArray<NSNumber *> *spaces = space_ids_for_window(wid);
    if (spaces.count == 1 && [spaces containsObject:@(sid)]) {
        printf("window %u is already on space %llu\n", wid, sid);
        return;
    }

    BridgedMoveResult bridged_result = move_window_via_bridge(wid, sid);
    if (bridged_result == BridgedMoveSucceeded) {
        printf("moved window %u to space %llu using the WindowServer bridge\n", wid, sid);
        return;
    }

    if (bridged_result == BridgedMoveSticky) {
        fail([NSString stringWithFormat:
            @"window %u remains assigned to multiple Spaces after the move request; it is sticky and cannot be restricted to one Space without changing its WindowServer tags",
            wid]);
    }

    if (bridged_result == BridgedMoveFailed) {
        fail([NSString stringWithFormat:
            @"the WindowServer bridge accepted the move but window %u was not observed on space %llu",
            wid, sid]);
    }

    ensure_payload_loaded(payload_path);
    NSString *reply = send_payload_command(
        [NSString stringWithFormat:@"move %u %llu", wid, sid]);
    if (!reply || ![reply hasPrefix:@"ok"]) {
        fail([NSString stringWithFormat:
            @"move failed through the legacy Dock payload, reply: %@", reply ?: @"<none>"]);
    }
    printf("moved window %u to space %llu using the legacy Dock payload\n", wid, sid);
}

static uint32_t parse_u32(const char *value, const char *flag) {
    char *end = NULL;
    unsigned long parsed = strtoul(value, &end, 10);
    if (!value[0] || (end && *end)) {
        fail([NSString stringWithFormat:@"invalid value for %s: %s", flag, value]);
    }
    return (uint32_t) parsed;
}

static uint64_t parse_u64(const char *value, const char *flag) {
    char *end = NULL;
    unsigned long long parsed = strtoull(value, &end, 10);
    if (!value[0] || (end && *end)) {
        fail([NSString stringWithFormat:@"invalid value for %s: %s", flag, value]);
    }
    return (uint64_t) parsed;
}

static void usage(void) {
    puts("dockmove commands:");
    puts("  list-spaces");
    puts("  list-apps");
    puts("  list-windows");
    puts("  window-space --window-id <id>");
    puts("  inject");
    puts("  move-window --window-id <id> (--space-id <sid|current> | --space-index <n|current> | --space current) [--display-uuid <uuid>] [--focus]");
    puts("  move-frontmost (--space-id <sid|current> | --space-index <n|current> | --space current) [--display-uuid <uuid>] [--focus]");
    puts("  move-app (--bundle-id <id> | --pid <pid> | --name <name>) (--space-id <sid|current> | --space-index <n|current> | --space current) [--display-uuid <uuid>] [--open] [--focus]");
    puts("  toggle-app (--bundle-id <id> | --pid <pid> | --name <name>) [--display-uuid <uuid>]");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            usage();
            return 1;
        }

        NSString *command = [NSString stringWithUTF8String:argv[1]];
        NSString *payload_path = payload_path_for_executable(argv[0]);

        if ([command isEqualToString:@"list-spaces"]) {
            command_list_spaces();
            return 0;
        }

        if ([command isEqualToString:@"list-windows"]) {
            command_list_windows();
            return 0;
        }

        if ([command isEqualToString:@"list-apps"]) {
            command_list_apps();
            return 0;
        }

        if ([command isEqualToString:@"window-space"]) {
            uint32_t wid = 0;
            for (int i = 2; i < argc; i += 2) {
                if (i + 1 >= argc) fail(@"missing value for window-space flag");
                if (strcmp(argv[i], "--window-id") == 0) {
                    wid = parse_u32(argv[i + 1], "--window-id");
                } else {
                    fail([NSString stringWithFormat:@"unknown flag: %s", argv[i]]);
                }
            }
            if (!wid) fail(@"--window-id is required");
            command_window_space(wid);
            return 0;
        }

        if ([command isEqualToString:@"inject"]) {
            return inject_payload(payload_path);
        }

        if ([command isEqualToString:@"move-window"] ||
            [command isEqualToString:@"move-frontmost"] ||
            [command isEqualToString:@"move-app"] ||
            [command isEqualToString:@"toggle-app"]) {
            BOOL frontmost = [command isEqualToString:@"move-frontmost"];
            BOOL toggle_app_command = [command isEqualToString:@"toggle-app"];
            BOOL move_app = [command isEqualToString:@"move-app"] || toggle_app_command;
            uint32_t wid = frontmost ? frontmost_window_id() : 0;
            uint64_t sid = 0;
            NSInteger space_index = 0;
            BOOL current_space = toggle_app_command;
            BOOL focus_after_move = toggle_app_command;
            BOOL open_application = toggle_app_command;
            BOOL toggle_application = toggle_app_command;
            NSString *display_uuid = nil;
            NSString *bundle_id = nil;
            NSString *application_name = nil;
            pid_t application_pid = 0;
            int toggle_lock_fd = -1;

            for (int i = 2; i < argc;) {
                if (strcmp(argv[i], "--focus") == 0) {
                    focus_after_move = YES;
                    i += 1;
                    continue;
                }
                if (strcmp(argv[i], "--open") == 0) {
                    if (!move_app) fail(@"--open is valid only for move-app");
                    open_application = YES;
                    i += 1;
                    continue;
                }
                if (i + 1 >= argc) {
                    fail([NSString stringWithFormat:@"missing value for %@ flag", command]);
                }

                NSString *value = [NSString stringWithUTF8String:argv[i + 1]];
                if (strcmp(argv[i], "--window-id") == 0) {
                    if (frontmost || move_app) {
                        fail(@"--window-id is valid only for move-window");
                    }
                    wid = parse_u32(argv[i + 1], "--window-id");
                } else if (strcmp(argv[i], "--bundle-id") == 0) {
                    if (!move_app) fail(@"--bundle-id is valid only for move-app");
                    bundle_id = value;
                } else if (strcmp(argv[i], "--pid") == 0) {
                    if (!move_app) fail(@"--pid is valid only for move-app");
                    application_pid = (pid_t) parse_u32(argv[i + 1], "--pid");
                } else if (strcmp(argv[i], "--name") == 0) {
                    if (!move_app) fail(@"--name is valid only for move-app");
                    application_name = value;
                } else if (strcmp(argv[i], "--space-id") == 0) {
                    if ([value isEqualToString:@"current"]) {
                        current_space = YES;
                    } else {
                        sid = parse_u64(argv[i + 1], "--space-id");
                    }
                } else if (strcmp(argv[i], "--space-index") == 0) {
                    if ([value isEqualToString:@"current"]) {
                        current_space = YES;
                    } else {
                        space_index = (NSInteger) parse_u64(argv[i + 1], "--space-index");
                    }
                } else if (strcmp(argv[i], "--space") == 0) {
                    if ([value isEqualToString:@"current"]) {
                        current_space = YES;
                    } else {
                        space_index = (NSInteger) parse_u64(argv[i + 1], "--space");
                    }
                } else if (strcmp(argv[i], "--display-uuid") == 0) {
                    display_uuid = value;
                } else {
                    fail([NSString stringWithFormat:@"unknown flag: %s", argv[i]]);
                }
                i += 2;
            }

            NSArray<NSNumber *> *application_window_ids = nil;
            NSRunningApplication *application = nil;
            BOOL app_was_active = NO;
            BOOL app_was_hidden = NO;
            if (move_app) {
                NSInteger selector_count = (bundle_id ? 1 : 0) +
                    (application_pid ? 1 : 0) + (application_name ? 1 : 0);
                if (selector_count != 1) {
                    fail(@"move-app requires exactly one of --bundle-id, --pid, or --name");
                }

                if (toggle_application) {
                    NSString *lock_bundle_id = bundle_id ?:
                        running_application_for_selector(nil, application_pid,
                                                         application_name).bundleIdentifier;
                    NSString *key = lock_bundle_id
                        ? [@"bundle:" stringByAppendingString:lock_bundle_id]
                        : (application_name
                            ? [@"name:" stringByAppendingString:application_name.lowercaseString]
                            : [NSString stringWithFormat:@"pid:%d", application_pid]);
                    toggle_lock_fd = acquire_toggle_lock(key);
                    if (toggle_lock_fd < 0) {
                        puts("coalesced repeated toggle");
                        return 0;
                    }
                    wait_for_workspace_update(0.02);
                }

                application = running_application_for_selector(
                    bundle_id, application_pid, application_name);
                app_was_active = application && application.active;
                app_was_hidden = application && application.hidden;
                if (!application && open_application) {
                    if (!bundle_id) {
                        fail(@"--open currently requires --bundle-id");
                    }
                    if (!open_application_without_activation(bundle_id)) {
                        fail([NSString stringWithFormat:
                            @"could not locate an application with bundle identifier %@", bundle_id]);
                    }
                    for (int attempt = 0; attempt < 300 && !application; ++attempt) {
                        wait_for_workspace_update(0.1);
                        application = running_application_for_selector(bundle_id, 0, nil);
                    }
                }
                if (!application) {
                    fail([NSString stringWithFormat:@"no running application matches %@",
                          bundle_id ?: (application_name ?:
                              [NSString stringWithFormat:@"pid %d", application_pid])]);
                }
                if (toggle_application && app_was_hidden) {
                    if (!unhide_application_and_wait(application.processIdentifier)) {
                        fail([NSString stringWithFormat:@"could not unhide %@",
                              application.localizedName ?: @"the application"]);
                    }
                    application = application_for_pid(application.processIdentifier);
                    if (!application || application.terminated) {
                        fail(@"application terminated while being unhidden");
                    }
                }
                application_window_ids = open_application
                    ? wait_for_movable_windows(application.processIdentifier)
                    : movable_window_ids_for_application(application.processIdentifier);
                if (application_window_ids.count == 0) {
                    fail([NSString stringWithFormat:
                        @"no movable windows found for %@; grant Accessibility permission to dockmove if the application has windows",
                        application.localizedName ?: @"the application"]);
                }
                wid = application_window_ids.firstObject.unsignedIntValue;
            }

            if (!wid) {
                fail(frontmost
                    ? @"unable to determine the frontmost window"
                    : @"--window-id is required");
            }
            NSInteger space_selector_count = (sid ? 1 : 0) + (space_index ? 1 : 0) +
                (current_space ? 1 : 0);
            if (space_selector_count != 1) {
                fail(@"specify exactly one of --space-id, --space-index, or --space current");
            }
            if (current_space) {
                sid = resolve_current_space_id(wid, display_uuid);
            } else if (space_index > 0) {
                sid = resolve_space_id_from_index(wid, space_index, display_uuid);
            }

            if (move_app) {
                if (toggle_application) {
                    BOOL app_on_target_space = NO;
                    for (NSNumber *window_id in application_window_ids) {
                        if ([space_ids_for_window(window_id.unsignedIntValue) containsObject:@(sid)]) {
                            app_on_target_space = YES;
                            break;
                        }
                    }
                    if (app_was_active && !app_was_hidden &&
                        application.active && app_on_target_space) {
                        if (!hide_application_and_wait(application.processIdentifier)) {
                            fail([NSString stringWithFormat:@"could not hide %@",
                                  application.localizedName ?: @"the application"]);
                        }
                        printf("hid app pid=%d bundle_id=%s\n",
                               application.processIdentifier,
                               (application.bundleIdentifier ?: @"").UTF8String);
                        finish_toggle(toggle_lock_fd);
                        return 0;
                    }
                    focus_after_move = YES;
                }

                for (NSNumber *window_id in application_window_ids) {
                    command_move_window(window_id.unsignedIntValue, sid, payload_path);
                }
                printf("moved app pid=%d bundle_id=%s windows=%lu to space %llu\n",
                       application.processIdentifier,
                       (application.bundleIdentifier ?: @"").UTF8String,
                       (unsigned long) application_window_ids.count,
                       sid);
            } else {
                command_move_window(wid, sid, payload_path);
            }
            BOOL focused = !focus_after_move ||
                (toggle_application
                    ? focus_application_window_with_retries(application.processIdentifier, wid)
                    : focus_window(wid));
            if (!focused) {
                fail([NSString stringWithFormat:@"moved window %u but could not focus it", wid]);
            }
            if (toggle_application) finish_toggle(toggle_lock_fd);
            return 0;
        }

        usage();
        return 1;
    }
}
