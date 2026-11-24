// Checks shims/AppKit/HadesCloudCore.m on a Mac.
//
//   tools/cloud_core_check.sh                       the sync rule and the record file, offline
//   tools/cloud_core_check.sh SESSION.json SAVES    also signs in, lists Hades II's cloud files and
//                                                   downloads each, comparing with a folder of saves
//                                                   Steam for Mac synced (read only)
// SESSION.json holds {"account": ..., "refresh": ...}. Nothing is uploaded.
#import "../shims/AppKit/HadesCloudCore.h"

static int failures;
#define CHECK(cond, what) do { if (cond) printf("  ok    %s\n", what); else { printf("  FAIL  %s\n", what); failures++; } } while (0)

static HadesCloudFile *F(NSString *name, NSString *sha)
{
    HadesCloudFile *f = [HadesCloudFile new];
    f.name = name; f.sha1 = sha; f.size = 1; f.timestamp = 1;
    return f;
}

static void CheckRule(void)
{
    printf("Sync rule\n");
    NSArray *a = @[F(@"p", @"aa")], *b = @[F(@"p", @"bb")], *c = @[F(@"p", @"cc")];
    NSDictionary *ra = @{@"p": @"aa"};
    CHECK(HadesCloudDecide(a, a, nil, nil) == HadesCloudActionNone, "same saves need nothing");
    CHECK(HadesCloudDecide(@[], a, nil, nil) == HadesCloudActionDownload, "first sync with no saves here downloads");
    CHECK(HadesCloudDecide(a, @[], nil, nil) == HadesCloudActionUpload, "first sync with an empty cloud uploads");
    CHECK(HadesCloudDecide(a, b, nil, nil) == HadesCloudActionConflict, "first sync with different saves asks");
    CHECK(HadesCloudDecide(a, b, ra, ra) == HadesCloudActionDownload, "only the cloud changed: download");
    CHECK(HadesCloudDecide(b, a, ra, ra) == HadesCloudActionUpload, "only this device changed: upload");
    CHECK(HadesCloudDecide(b, c, ra, ra) == HadesCloudActionConflict, "both changed: ask");
    CHECK(HadesCloudDecide(@[F(@"p", @"AA")], a, ra, ra) == HadesCloudActionNone, "hashes compare without case");
    NSArray *withHistory = @[F(@"p", @"aa"), F(@"q", @"qq")];
    CHECK(HadesCloudDecide(a, withHistory, ra, @{@"p": @"aa", @"q": @"qq"}) == HadesCloudActionNone,
          "files only the cloud kept at the last sync are no change");
}

static void CheckRecord(void)
{
    printf("Record file\n");
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    HadesSyncRecord *r = [HadesSyncRecord recordWithLocal:@[F(@"%WinSavedGames%Hades II/Profile2.sav", @"aa")] cloud:@[F(@"x", @"bb")]];
    CHECK([r saveTo:path], "writes");
    HadesSyncRecord *back = [HadesSyncRecord loadFrom:path];
    CHECK([back.local isEqual:r.local] && [back.cloud isEqual:r.cloud] && back.synced == r.synced, "reads back the same");
    [@"{ not a record" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    CHECK([HadesSyncRecord loadFrom:path] == nil, "a damaged record reads as none");
    CHECK([HadesSyncRecord loadFrom:[path stringByAppendingString:@"-missing"]] == nil, "a missing record reads as none");
    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
}

static void CheckLive(NSString *sessionPath, NSString *saves)
{
    printf("Steam Cloud (live, read only)\n");
    NSDictionary *session = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:sessionPath] options:0 error:NULL];
    NSError *error = nil;
    HadesSteamConnection *steam = [HadesSteamConnection connectWithAccount:session[@"account"] refreshToken:session[@"refresh"] timeout:20 error:&error];
    CHECK(steam != nil, "signs in");
    if (!steam) { printf("        %s\n", error.localizedDescription.UTF8String); return; }
    NSArray<HadesCloudFile *> *files = [steam listFilesForApp:1145350 error:&error];
    CHECK(files.count > 0, "lists Hades II's cloud files");
    HadesSaveFolder *folder = [[HadesSaveFolder alloc] initWithFolder:saves cloudPrefix:@"%WinSavedGames%Hades II/"];
    NSDictionary *local = [NSDictionary dictionaryWithObjects:[folder list] forKeys:[[folder list] valueForKey:@"name"]];
    for (HadesCloudFile *f in files) {
        NSData *data = [steam downloadFile:f.name app:1145350 error:&error];
        printf("        %-40s %7llu B  cloud %.12s  here %.12s\n", f.name.UTF8String, f.size, f.sha1.UTF8String,
               [local[f.name] sha1].UTF8String ?: "-");
        CHECK(data && [HadesSHA1Hex(data) isEqual:f.sha1], "downloads whole, matching the cloud's SHA-1");
        CHECK([folder syncs:f.name], "is a file this device syncs");
    }
    CHECK(HadesCloudDecide([folder list], files, nil, nil) == HadesCloudActionNone, "Steam for Mac's copy is the same as the cloud's");
    [steam close];
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        CheckRule();
        CheckRecord();
        if (argc == 3) CheckLive(@(argv[1]), @(argv[2]));
        printf(failures ? "%d failed\n" : "all passed\n", failures);
    }
    return failures ? 1 : 0;
}
