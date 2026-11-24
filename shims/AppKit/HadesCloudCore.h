// Steam Cloud saves for the ported game, without UIKit so it also builds and runs on a Mac for testing.
//
// Steam keeps cloud files behind its connection servers, not its public web API, so this speaks the
// same protocol the Steam client and SteamKit2 use: a WebSocket to a connection server, a logon with
// the account's refresh token, and calls to the Cloud service. Downloads and uploads themselves are
// plain HTTPS requests to the addresses the Cloud service hands out.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// One save file as one side has it: its cloud name ("%WinSavedGames%Hades II/Profile2.sav"),
/// lower-case SHA-1 in hex, size and last change (seconds since 1970).
@interface HadesCloudFile : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *sha1;
@property (nonatomic) uint64_t size;
@property (nonatomic) uint64_t timestamp;
@end

typedef NS_ENUM(NSInteger, HadesCloudAction) {
    HadesCloudActionNone,      // the same saves on both sides, or neither changed since the last sync
    HadesCloudActionDownload,  // only Steam Cloud changed
    HadesCloudActionUpload,    // only this device changed
    HadesCloudActionConflict,  // both changed, or they differ with no sync to go by: the player chooses
};

/// Steam's rule on a computer: the side that changed since the last sync wins; a change on both sides
/// is the player's choice. `recordLocal` and `recordCloud` are each side right after the last sync
/// (name -> SHA-1), or nil with no record.
HadesCloudAction HadesCloudDecide(NSArray<HadesCloudFile *> *local, NSArray<HadesCloudFile *> *cloud,
                                  NSDictionary<NSString *, NSString *> *_Nullable recordLocal,
                                  NSDictionary<NSString *, NSString *> *_Nullable recordCloud);

/// A signed-in connection to Steam. Every method blocks, so call them off the main thread.
@interface HadesSteamConnection : NSObject
/// Connects to a connection server and logs on. Returns nil with `error` set when offline or refused.
+ (nullable instancetype)connectWithAccount:(NSString *)account refreshToken:(NSString *)token
                                    timeout:(NSTimeInterval)timeout error:(NSError **)error;
- (nullable NSArray<HadesCloudFile *> *)listFilesForApp:(uint32_t)appid error:(NSError **)error;
- (nullable NSData *)downloadFile:(NSString *)name app:(uint32_t)appid error:(NSError **)error;
/// Writes the files in one batch, each with its own timestamp, as the Steam client does. A file Steam
/// already has byte for byte counts as written.
- (BOOL)uploadFiles:(NSDictionary<NSString *, NSData *> *)files timestamps:(NSDictionary<NSString *, NSNumber *> *)timestamps
                app:(uint32_t)appid machineName:(NSString *)machine error:(NSError **)error;
- (void)close;
@end

/// The game's saves on this device, where the Mac version keeps them, and the cloud names Steam uses
/// for them. Only Profile*.sav files sync; settings stay per device, as on Steam.
@interface HadesSaveFolder : NSObject
- (instancetype)initWithFolder:(NSString *)folder cloudPrefix:(NSString *)prefix;
@property (nonatomic, readonly) NSString *folder;
- (NSArray<HadesCloudFile *> *)list;
- (BOOL)syncs:(NSString *)cloudName;
- (nullable NSData *)read:(NSString *)cloudName;
/// Writes a file under its cloud name, with the cloud's timestamp as its modification date.
- (BOOL)write:(NSData *)data name:(NSString *)cloudName timestamp:(uint64_t)timestamp error:(NSError **)error;
/// Deletes a save file by its cloud name.
- (BOOL)remove:(NSString *)cloudName error:(NSError **)error;
/// Copies every syncing file here into `backupFolder`. Returns NO when one could not be copied.
- (BOOL)backUpTo:(NSString *)backupFolder error:(NSError **)error;
@end

/// The record of the last sync: each side's files by name and SHA-1, as a small text file written
/// whole and moved into place.
@interface HadesSyncRecord : NSObject
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *local;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *cloud;
@property (nonatomic) uint64_t synced;
+ (nullable instancetype)loadFrom:(NSString *)path;
+ (instancetype)recordWithLocal:(NSArray<HadesCloudFile *> *)local cloud:(NSArray<HadesCloudFile *> *)cloud;
- (BOOL)saveTo:(NSString *)path;
@end

NSString *HadesSHA1Hex(NSData *data);

NS_ASSUME_NONNULL_END
