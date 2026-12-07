// Privileged radio configuration only. Audio and Bluetooth APIs run as the GUI user.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <signal.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <libproc.h>
#import <pwd.h>
#import <fcntl.h>
#import <unistd.h>
static volatile sig_atomic_t stopped;
static void stop(int value) { (void)value; stopped = 1; }
static CFStringRef domain = CFSTR("com.apple.MobileBluetooth.debug");
static NSString *backupPath = @"/var/root/glasslink-native-a2dp-probe-backup.plist";
static void emit(const char *event, BOOL success) {
    printf("{\"event\":\"%s\",\"success\":%s,\"time\":%.6f}\n", event,
           success ? "true" : "false", NSDate.date.timeIntervalSince1970); fflush(stdout);
}
static BOOL restartDaemon(void) {
    NSTask *task = [NSTask new]; task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/killall"];
    task.arguments = @[@"-TERM", @"bluetoothd"]; NSError *error = nil;
    if (![task launchAndReturnError:&error]) return NO;
    [task waitUntilExit]; return task.terminationStatus == 0;
}
static BOOL restore(void) {
    NSDictionary *backup = [NSDictionary dictionaryWithContentsOfFile:backupPath];
    NSDictionary *entries = backup[@"entries"];
    if (!entries && [backup[@"had_value"] isKindOfClass:NSNumber.class]) entries = @{@"a2dp": backup};
    if (![entries isKindOfClass:NSDictionary.class] || !entries.count) return NO;
    for (NSString *key in entries) {
        NSDictionary *row = entries[key];
        if (![@[@"a2dp", @"avrcp"] containsObject:key] || ![row[@"had_value"] isKindOfClass:NSNumber.class] || ![row[@"previous"] isKindOfClass:NSDictionary.class]) return NO;
    }
    for (NSString *key in entries) {
        NSDictionary *row = entries[key];
        CFPreferencesSetValue((__bridge CFStringRef)key, [row[@"had_value"] boolValue] ? (__bridge CFDictionaryRef)row[@"previous"] : NULL,
            domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }
    BOOL synced = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL restarted = restartDaemon(); emit("previous_preferences_restored", synced && restarted);
    if (synced && restarted) [NSFileManager.defaultManager removeItemAtPath:backupPath error:nil];
    return synced && restarted;
}
static BOOL prepare(BOOL avrcp) {
    NSMutableDictionary *entries = [NSMutableDictionary new];
    for (NSString *key in avrcp ? @[@"a2dp", @"avrcp"] : @[@"a2dp"]) {
        CFPropertyListRef value = CFPreferencesCopyValue((__bridge CFStringRef)key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (value && CFGetTypeID(value) != CFDictionaryGetTypeID()) { CFRelease(value); return NO; }
        entries[key] = @{@"had_value": @(value != NULL), @"previous": value ? (__bridge id)value : @{}};
        if (value) CFRelease(value);
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"entries": entries} format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    int fd = open(backupPath.fileSystemRepresentation, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    BOOL saved = write(fd, data.bytes, data.length) == (ssize_t)data.length && fsync(fd) == 0;
    close(fd);
    if (!saved) { unlink(backupPath.fileSystemRepresentation); return NO; }
    for (NSString *key in entries) {
        NSMutableDictionary *settings = [entries[key][@"previous"] mutableCopy]; settings[@"ServiceSettings"] = @NO;
        CFPreferencesSetValue((__bridge CFStringRef)key, (__bridge CFDictionaryRef)settings, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }
    BOOL synced = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL restarted = synced && restartDaemon(); emit("temporary_daemon_restart", restarted);
    if (!restarted) restore();
    return restarted;
}
static BOOL parentMatches(pid_t pid, struct proc_bsdinfo initial) {
    struct proc_bsdinfo current = {0};
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &current, sizeof(current)) == sizeof(current)
        && current.pbi_uid == initial.pbi_uid && current.pbi_start_tvsec == initial.pbi_start_tvsec
        && current.pbi_start_tvusec == initial.pbi_start_tvusec;
}
int main(int argc, const char **argv) { @autoreleasepool {
    if (argc < 2 || geteuid() != 0) return 2;
    char model[64] = {0}; size_t n = sizeof(model);
    if (sysctlbyname("hw.model", model, &n, NULL, 0) || strcmp(model, "iMac18,3")) return 2;
    signal(SIGINT, stop); signal(SIGTERM, stop); signal(SIGHUP, stop);
    if (!strcmp(argv[1], "--restore-backup")) return argc == 2 && restore() ? 0 : 4;
    BOOL appSession = !strcmp(argv[1], "--app-session");
    BOOL longer = !strcmp(argv[1], "--speaker-fifteen-minute-test");
    BOOL speaker = appSession || longer || !strcmp(argv[1], "--speaker-five-minute-test");
    if (!speaker && strcmp(argv[1], "--two-minute-test") && strcmp(argv[1], "--five-minute-test")) return 2;
    NSArray *args = NSProcessInfo.processInfo.arguments;
    BOOL avrcpArgument = [args containsObject:@"--avrcp"];
    __block BOOL avrcp = avrcpArgument;
    NSString *source = nil;
    NSUInteger sourceIndex = [args indexOfObject:@"--source"];
    if (sourceIndex != NSNotFound) {
        if (sourceIndex+1 >= args.count) return 2; source = args[sourceIndex+1];
        NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:@"^[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}$" options:0 error:nil];
        if ([pattern numberOfMatchesInString:source options:0 range:NSMakeRange(0, source.length)] != 1) return 2;
    }
    pid_t parent = 0; struct proc_bsdinfo parentInfo = {0};
    NSString *user = nil, *home = nil;
    if (appSession) {
        if (argc < 3) return 2; parent = (pid_t)[args[2] intValue];
        char executable[PROC_PIDPATHINFO_MAXSIZE] = {0};
        if (parent <= 1 || proc_pidinfo(parent, PROC_PIDTBSDINFO, 0, &parentInfo, sizeof(parentInfo)) != sizeof(parentInfo)
            || parentInfo.pbi_uid == 0 || !proc_pidpath(parent, executable, sizeof(executable))
            || ![[NSString stringWithUTF8String:executable] hasSuffix:@"/glassLink.app/Contents/MacOS/glasslink"]) return 2;
        struct passwd *pw = getpwuid(parentInfo.pbi_uid); if (!pw) return 2;
        user = [NSString stringWithUTF8String:pw->pw_name]; home = [NSString stringWithUTF8String:pw->pw_dir];
    } else if (speaker) {
        struct stat console = {0};
        if (stat("/dev/console", &console) || console.st_uid == 0) return 2;
        struct passwd *pw = getpwuid(console.st_uid);
        if (!pw) return 2;
        user = [NSString stringWithUTF8String:pw->pw_name]; home = [NSString stringWithUTF8String:pw->pw_dir];
    }
    NSString *base = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
    NSString *receiverPath = [base stringByAppendingPathComponent:@"glassLink Bluetooth Prototype.app/Contents/MacOS/sink-probe"];
    if (speaker && ![NSFileManager.defaultManager isExecutableFileAtPath:receiverPath]) return 2;
    NSString *statePath = [home stringByAppendingPathComponent:@"Library/Application Support/glassLink/volume-modes.json"];
    NSString *statusPath = [NSString stringWithFormat:@"/var/run/glasslink-bluetooth-%u.json", appSession ? parentInfo.pbi_uid : getuid()];
    // /var/run is root-owned. Atomic writes never follow an existing symlink.
    void (^status)(NSString *) = ^(NSString *phase) {
        if (!appSession) return;
        NSDictionary *row = @{@"pid": @(getpid()), @"app_pid": @(parent), @"phase": phase, @"absolute_volume": @(avrcp)};
        NSData *data = [NSJSONSerialization dataWithJSONObject:row options:0 error:nil];
        [data writeToFile:statusPath options:NSDataWritingAtomic error:nil]; chmod(statusPath.fileSystemRepresentation, 0644);
    };
    if ([NSFileManager.defaultManager fileExistsAtPath:backupPath]) return 3;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:longer ? 900 : speaker || !strcmp(argv[1], "--five-minute-test") ? 300 : 120];
    NSString *requestPath = [home stringByAppendingPathComponent:@"Library/Application Support/glassLink/bluetooth-request.json"];
    BOOL (^enabled)(void) = ^BOOL {
        if (!appSession) return YES;
        NSData *data = [NSData dataWithContentsOfFile:requestPath];
        NSDictionary *row = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        return ![row[@"enabled"] isEqual:@NO];
    };
    // The app may change the volume-sync choice while this helper is resident; it
    // is reread before each Bluetooth preparation. The argument is the default.
    BOOL (^requestedAvrcp)(void) = ^BOOL {
        NSData *data = [NSData dataWithContentsOfFile:requestPath];
        NSDictionary *row = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        id value = [row isKindOfClass:NSDictionary.class] ? row[@"avrcp"] : nil;
        return [value isKindOfClass:NSNumber.class] ? [value boolValue] : avrcpArgument;
    };
    BOOL success = YES;
    do {
        if (appSession && !enabled()) {
            // Disabled from the app: stay resident (idle, Bluetooth restored) so
            // re-enabling is a user-owned request-file write, not a new password prompt.
            status(@"disabled");
            while (!stopped && !enabled() && parentMatches(parent, parentInfo)) usleep(250000);
            if (stopped || !parentMatches(parent, parentInfo)) break;
        }
        if (appSession) {
            status(@"waiting");
            while (!stopped && enabled() && parentMatches(parent, parentInfo)) {
                NSDictionary *state = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:statePath] ?: [NSData data] options:0 error:nil];
                if (![@[@"glasslink", @"casting"] containsObject:state[@"active"]]) break;
                usleep(250000);
            }
            if (stopped || !parentMatches(parent, parentInfo)) break;
            if (!enabled()) continue;
        }
        if (appSession) avrcp = requestedAvrcp();
        if (!prepare(avrcp)) { success = NO; break; }
        for (unsigned i=0; i<20 && !stopped; ++i) usleep(100000);
        NSTask *receiver = nil;
        if (speaker && !stopped) {
            receiver = [NSTask new]; receiver.executableURL = [NSURL fileURLWithPath:@"/usr/bin/sudo"];
            NSMutableArray *arguments = [@[@"-n", @"-H", @"-u", user, receiverPath, @"--publish", @"--receive-audio", @"--speaker-class", @"--seconds", appSession ? @"86400" : longer ? @"870" : @"270"] mutableCopy];
            if (!appSession) [arguments addObject:@"--discoverable"];
            if (source) [arguments addObjectsFromArray:@[@"--prime-source", source]];
            else if (appSession) [arguments addObject:@"--prime-paired"];
            if (avrcp) [arguments addObject:@"--avrcp"];
            receiver.arguments = arguments;
            NSError *error = nil; if (![receiver launchAndReturnError:&error]) { success = NO; stopped = 1; }
        }
        status(@"ready");
        while (!stopped && enabled() && (appSession ? parentMatches(parent, parentInfo) : deadline.timeIntervalSinceNow > 0)
            && (!receiver || receiver.running)) usleep(100000);
        if (receiver.running) [receiver terminate];
        // Give the user process time to close audio and restore desktop volume.
        for (unsigned i=0; receiver.running && i<30; ++i) usleep(100000);
        if (!restore()) { success = NO; break; }
        if (!appSession || stopped || !parentMatches(parent, parentInfo)) break;
        if (!enabled()) continue;
        // Avoid a crash loop when SDP publication or the receiver fails.
        if (receiver.running || receiver.terminationStatus != 0) { success = NO; break; }
    } while (appSession);
    status(success ? @"stopped" : @"error");
    return success ? 0 : 4;
}}
