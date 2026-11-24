// Steam Cloud saves on the phone, the way Steam handles them on a computer:
//  - Before the game starts, the side that changed since the last sync wins. Newer cloud saves are
//    downloaded, newer saves here are uploaded, and a change on both sides asks which to keep.
//  - When the player leaves the app, saves changed here are uploaded in the background time iOS gives.
//  - Offline, the game starts with the saves here; the next start with a connection uploads what
//    changed meanwhile, or asks if the cloud changed too.
// Whatever a sync replaces, on either side, is copied first to Documents/Cloud Save Backups.
//
// Sign-in: the Steam account name and refresh token come from Documents/steam-session.json
// ({"account": ..., "refresh": ...}), made on a Mac by tools/steam_sign_in.py and copied into the app's
// container. The app moves them into its Keychain and deletes the file. Without a sign-in nothing syncs.
// HadesCloudSync=NO (a user default or launch argument) turns all of this off.
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import "HadesCloudCore.h"
#import "../common/shimlog.h"

static const uint32_t kHadesII = 1145350;
static NSString *const kCloudPrefix = @"%WinSavedGames%Hades II/";
static NSString *const kKeychainService = @"HadesCloudSync";

static NSString *SupportPath(NSString *relative)
{
    return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"] stringByAppendingPathComponent:relative];
}

static HadesSaveFolder *Saves(void)
{
    return [[HadesSaveFolder alloc] initWithFolder:SupportPath(@"Supergiant Games/Hades II") cloudPrefix:kCloudPrefix];
}

static NSString *RecordPath(void) { return SupportPath(@"HadesCloudSync/record.txt"); }

static NSString *BackupFolder(NSString *what)
{
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"yyyy-MM-dd HH.mm.ss";
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Cloud Save Backups"];
    return [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"%@ %@", [f stringFromDate:NSDate.date], what]];
}

static BOOL Enabled(void)
{
    id value = [NSUserDefaults.standardUserDefaults objectForKey:@"HadesCloudSync"];
    return value == nil || [value boolValue];
}

#pragma mark - Sign-in kept in the Keychain

static NSDictionary *KeychainQuery(void)
{
    return @{(id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: kKeychainService, (id)kSecAttrAccount: @"steam"};
}

static NSDictionary *LoadSignIn(void)
{
    NSString *file = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/steam-session.json"];
    NSData *imported = [NSData dataWithContentsOfFile:file];
    if (imported) {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:imported options:0 error:NULL];
        if ([json[@"account"] isKindOfClass:NSString.class] && [json[@"refresh"] isKindOfClass:NSString.class]) {
            NSData *keep = [NSJSONSerialization dataWithJSONObject:@{@"account": json[@"account"], @"refresh": json[@"refresh"]} options:0 error:NULL];
            SecItemDelete((CFDictionaryRef)KeychainQuery());
            NSMutableDictionary *add = [KeychainQuery() mutableCopy];
            add[(id)kSecValueData] = keep;
            add[(id)kSecAttrAccessible] = (id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
            OSStatus status = SecItemAdd((CFDictionaryRef)add, NULL);
            SHIM_LOG("cloud: imported the Steam sign-in for %s (Keychain status %d)", [json[@"account"] UTF8String], (int)status);
        }
        [NSFileManager.defaultManager removeItemAtPath:file error:NULL];
    }
    NSMutableDictionary *query = [KeychainQuery() mutableCopy];
    query[(id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((CFDictionaryRef)query, &result) != errSecSuccess) return nil;
    NSData *data = CFBridgingRelease(result);
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
}

#pragma mark - The two directions

static HadesSteamConnection *Connect(NSTimeInterval timeout, NSError **error)
{
    // For testing the offline path without turning off the phone's network: -HadesCloudSimulateOffline YES.
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"HadesCloudSimulateOffline"]) {
        if (error) *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet
                                            userInfo:@{NSLocalizedDescriptionKey: @"offline (simulated)"}];
        return nil;
    }
    NSDictionary *signIn = LoadSignIn();
    if (!signIn) {
        if (error) *error = [NSError errorWithDomain:@"HadesCloud" code:0 userInfo:@{NSLocalizedDescriptionKey: @"not signed in to Steam"}];
        return nil;
    }
    return [HadesSteamConnection connectWithAccount:signIn[@"account"] refreshToken:signIn[@"refresh"] timeout:timeout error:error];
}

static NSArray<HadesCloudFile *> *SyncingCloudFiles(HadesSteamConnection *steam, HadesSaveFolder *saves, NSError **error)
{
    NSArray *all = [steam listFilesForApp:kHadesII error:error];
    if (!all) return nil;
    return [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(HadesCloudFile *f, id _) { return [saves syncs:f.name]; }]];
}

static BOOL Remember(HadesSteamConnection *steam, HadesSaveFolder *saves)
{
    NSArray *cloud = SyncingCloudFiles(steam, saves, NULL);
    if (!cloud) return NO;
    return [[HadesSyncRecord recordWithLocal:[saves list] cloud:cloud] saveTo:RecordPath()];
}

/// Steam Cloud's saves replace the ones here, which are copied to a backup first.
static BOOL Download(HadesSteamConnection *steam, HadesSaveFolder *saves, NSArray<HadesCloudFile *> *cloud, NSError **error)
{
    if ([saves list].count && ![saves backUpTo:BackupFolder(@"this iPhone") error:error]) return NO;
    // Everything is fetched before anything is written, so a failure leaves the saves here whole.
    NSMutableDictionary<NSString *, NSData *> *fetched = [NSMutableDictionary new];
    for (HadesCloudFile *f in cloud) {
        NSData *data = [steam downloadFile:f.name app:kHadesII error:error];
        if (!data) return NO;
        fetched[f.name] = data;
    }
    for (HadesCloudFile *f in cloud)
        if (![saves write:fetched[f.name] name:f.name timestamp:f.timestamp error:error]) return NO;
    // As Steam does: a save Steam Cloud no longer has (a slot deleted elsewhere) goes here too. It is in the backup above.
    NSSet *keep = [NSSet setWithArray:[cloud valueForKey:@"name"]];
    NSUInteger removed = 0;
    for (HadesCloudFile *f in [saves list])
        if (![keep containsObject:f.name] && [saves remove:f.name error:error]) removed++;
    SHIM_LOG("cloud: downloaded %lu saves, removed %lu the cloud no longer has", (unsigned long)cloud.count, (unsigned long)removed);
    return Remember(steam, saves);
}

/// The saves here that differ from Steam Cloud's go up; Steam Cloud's copies of them are kept in a backup first.
static BOOL Upload(HadesSteamConnection *steam, HadesSaveFolder *saves, NSArray<HadesCloudFile *> *local, NSArray<HadesCloudFile *> *cloud, NSError **error)
{
    NSMutableDictionary *cloudByName = [NSMutableDictionary new];
    for (HadesCloudFile *f in cloud) cloudByName[f.name] = f;
    NSMutableDictionary<NSString *, NSData *> *files = [NSMutableDictionary new];
    NSMutableDictionary<NSString *, NSNumber *> *stamps = [NSMutableDictionary new];
    NSString *backup = nil;
    for (HadesCloudFile *f in local) {
        HadesCloudFile *there = cloudByName[f.name];
        if ([there.sha1 isEqual:f.sha1]) continue;
        NSData *data = [saves read:f.name];
        // The game may have written the file since it was listed; send what was compared.
        if (!data || ![HadesSHA1Hex(data) isEqual:f.sha1]) continue;
        if (there) {
            NSData *old = [steam downloadFile:there.name app:kHadesII error:error];
            if (!old) return NO;
            backup = backup ?: BackupFolder(@"Steam Cloud");
            [NSFileManager.defaultManager createDirectoryAtPath:backup withIntermediateDirectories:YES attributes:nil error:NULL];
            if (![old writeToFile:[backup stringByAppendingPathComponent:there.name.lastPathComponent] options:NSDataWritingAtomic error:error]) return NO;
        }
        files[f.name] = data;
        stamps[f.name] = @(f.timestamp);
    }
    if (files.count && ![steam uploadFiles:files timestamps:stamps app:kHadesII machineName:UIDevice.currentDevice.name error:error]) return NO;
    SHIM_LOG("cloud: uploaded %lu saves", (unsigned long)files.count);
    return Remember(steam, saves);
}

#pragma mark - Before the game, and on leaving

static UIView *ShowStatus(UIViewController *root, NSString *text)
{
    UILabel *label = [UILabel new];
    label.text = text;
    label.textColor = UIColor.whiteColor;
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 0;
    label.frame = root.view.bounds;
    label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [root.view addSubview:label];
    return label;
}

static NSString *When(NSArray<HadesCloudFile *> *files)
{
    uint64_t newest = 0;
    for (HadesCloudFile *f in files) newest = MAX(newest, f.timestamp);
    if (!newest) return @"never";
    return [NSDateFormatter localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:newest]
                                          dateStyle:NSDateFormatterMediumStyle timeStyle:NSDateFormatterShortStyle];
}

void HadesCloudSyncBeforeGame(UIViewController *root, void (^start)(void))
{
    if (!Enabled()) { start(); return; }
    UIView *status = ShowStatus(root, @"Checking Steam Cloud for newer saves…");
    void (^finish)(NSString *) = ^(NSString *outcome) {
        SHIM_LOG("cloud: before play: %s", outcome.UTF8String);
        dispatch_async(dispatch_get_main_queue(), ^{ [status removeFromSuperview]; start(); });
    };
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HadesSaveFolder *saves = Saves();
        NSError *error = nil;
        HadesSteamConnection *steam = Connect(15, &error);
        if (!steam) { finish([@"skipped, playing with the saves here: " stringByAppendingString:error.localizedDescription]); return; }
        NSArray *local = [saves list];
        NSArray *cloud = SyncingCloudFiles(steam, saves, &error);
        if (!cloud) { [steam close]; finish([@"skipped: " stringByAppendingString:error.localizedDescription]); return; }
        HadesSyncRecord *record = [HadesSyncRecord loadFrom:RecordPath()];
        HadesCloudAction action = HadesCloudDecide(local, cloud, record.local, record.cloud);
        void (^act)(HadesCloudAction) = ^(HadesCloudAction chosen) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *failure = nil;
                BOOL ok = YES;
                NSString *what = @"in sync";
                if (chosen == HadesCloudActionDownload) { what = @"downloaded"; ok = Download(steam, saves, cloud, &failure); }
                else if (chosen == HadesCloudActionUpload) { what = @"uploaded"; ok = Upload(steam, saves, local, cloud, &failure); }
                else { ok = [[HadesSyncRecord recordWithLocal:local cloud:cloud] saveTo:RecordPath()]; }
                [steam close];
                finish(ok ? what : [NSString stringWithFormat:@"%@ failed, saves here unchanged: %@", what, failure.localizedDescription]);
            });
        };
        if (action != HadesCloudActionConflict) { act(action); return; }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *message = [NSString stringWithFormat:
                @"The saves on this iPhone and on Steam Cloud have both changed since they last synced.\n\n"
                @"This iPhone: last changed %@\nSteam Cloud: last changed %@\n\n"
                @"The other side's saves are kept in a backup.", When(local), When(cloud)];
            UIAlertController *ask = [UIAlertController alertControllerWithTitle:@"Which saves do you want to keep?"
                                                                         message:message preferredStyle:UIAlertControllerStyleAlert];
            [ask addAction:[UIAlertAction actionWithTitle:@"Use Steam Cloud's saves" style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *a) { act(HadesCloudActionDownload); }]];
            [ask addAction:[UIAlertAction actionWithTitle:@"Use this iPhone's saves" style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *a) { act(HadesCloudActionUpload); }]];
            [root presentViewController:ask animated:YES completion:nil];
        });
    });
}

/// Uploads the saves here if only they changed since the last sync. Anything else (offline, Steam Cloud changed too) waits for the
/// next start, which downloads or asks. Returns what happened, for the log. Blocks; call it off the main thread.
static NSString *UploadIfOnlyHereChanged(NSTimeInterval timeout)
{
    HadesSaveFolder *saves = Saves();
    NSError *error = nil;
    HadesSteamConnection *steam = Connect(timeout, &error);
    if (!steam) return [@"offline, uploads at the next start: " stringByAppendingString:error.localizedDescription];
    NSString *outcome = @"nothing changed here";
    NSArray *local = [saves list];
    NSArray *cloud = SyncingCloudFiles(steam, saves, &error);
    HadesSyncRecord *record = [HadesSyncRecord loadFrom:RecordPath()];
    if (!cloud) outcome = [@"skipped: " stringByAppendingString:error.localizedDescription];
    else if (HadesCloudDecide(local, cloud, record.local, record.cloud) == HadesCloudActionUpload)
        outcome = Upload(steam, saves, local, cloud, &error) ? @"uploaded" : [@"upload failed: " stringByAppendingString:error.localizedDescription];
    [steam close];
    return outcome;
}

extern UIViewController *HadesRootViewController;

void HadesCloudSyncBeforeExit(void)
{
    if (!Enabled() || !LoadSignIn()) return;
    // Over the game's own view, which covers the root view's subviews.
    UIView *status = ShowStatus(HadesRootViewController, @"Sending your saves to Steam Cloud…");
    UIWindow *window = HadesRootViewController.view.window;
    if (window) { status.frame = window.bounds; [window addSubview:status]; }
    status.backgroundColor = UIColor.blackColor;
    __block _Atomic BOOL done = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SHIM_LOG("cloud: on quit: %s", UploadIfOnlyHereChanged(15).UTF8String);
        done = YES;
    });
    // The game calls this on the main thread; running the loop keeps the status drawn while the upload works.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (!done && deadline.timeIntervalSinceNow > 0) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
}

void HadesCloudSyncOnBackground(void)
{
    if (!Enabled() || !LoadSignIn()) return;
    static _Atomic BOOL running;
    if (running) return;
    running = YES;
    __block UIBackgroundTaskIdentifier task = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"Upload saves to Steam Cloud"
                                                                                       expirationHandler:^{
        [UIApplication.sharedApplication endBackgroundTask:task];
        task = UIBackgroundTaskInvalid;
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *outcome = UploadIfOnlyHereChanged(10);
        // Going to the background can drop the first connection ("Socket is not connected"); one more try
        // fits in the time iOS gives. Anything still pending goes up at quit or the next start.
        if ([outcome hasPrefix:@"offline"] || [outcome hasPrefix:@"upload failed"] || [outcome hasPrefix:@"skipped"]) {
            SHIM_LOG("cloud: on leaving: %s; trying once more", outcome.UTF8String);
            [NSThread sleepForTimeInterval:2];
            outcome = UploadIfOnlyHereChanged(10);
        }
        SHIM_LOG("cloud: on leaving: %s", outcome.UTF8String);
        running = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (task != UIBackgroundTaskInvalid) [UIApplication.sharedApplication endBackgroundTask:task];
            task = UIBackgroundTaskInvalid;
        });
    });
}
