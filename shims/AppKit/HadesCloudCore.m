// See HadesCloudCore.h. Message and field numbers are Steam's, from the SteamDatabase/Protobufs
// definitions (steammessages_base, steammessages_clientserver_login, steammessages_cloud.steamclient).
#import "HadesCloudCore.h"
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>

static NSString *const HadesCloudErrorDomain = @"HadesCloud";
static const uint32_t kProto = 0x80000000u;
enum { kEMsgMulti = 1, kEMsgServiceResponse = 147, kEMsgServiceCall = 151, kEMsgLogonResponse = 751,
       kEMsgLogon = 5514, kEMsgHello = 9805 };
static const uint32_t kProtocolVersion = 65580;

static NSError *CloudError(NSInteger code, NSString *text)
{
    return [NSError errorWithDomain:HadesCloudErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: text}];
}

NSString *HadesSHA1Hex(NSData *data)
{
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:40];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSData *SHA1Raw(NSData *data)
{
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:sizeof digest];
}

#pragma mark - The few protobuf pieces these messages need

@interface PB : NSObject
@property (nonatomic, readonly) NSMutableData *data;
@end

@implementation PB
- (instancetype)init { if ((self = [super init])) _data = [NSMutableData new]; return self; }
- (void)varint:(uint64_t)v
{
    do {
        uint8_t b = v & 0x7F;
        v >>= 7;
        if (v) b |= 0x80;
        [_data appendBytes:&b length:1];
    } while (v);
}
- (PB *)u:(uint32_t)field v:(uint64_t)value { [self varint:(uint64_t)field << 3]; [self varint:value]; return self; }
- (PB *)f64:(uint32_t)field v:(uint64_t)value
{
    [self varint:(uint64_t)field << 3 | 1];
    uint64_t le = NSSwapHostLongLongToLittle(value);
    [_data appendBytes:&le length:8];
    return self;
}
- (PB *)b:(uint32_t)field d:(NSData *)bytes
{
    [self varint:(uint64_t)field << 3 | 2];
    [self varint:bytes.length];
    [_data appendData:bytes];
    return self;
}
- (PB *)s:(uint32_t)field v:(NSString *)text { return [self b:field d:[text dataUsingEncoding:NSUTF8StringEncoding]]; }
@end

/// Field number -> array of values: NSNumber for varint and fixed fields, NSData for length-delimited ones.
static NSDictionary<NSNumber *, NSArray *> *PBParse(NSData *data)
{
    NSMutableDictionary *out = [NSMutableDictionary new];
    const uint8_t *start = data.bytes;
    __block const uint8_t *p = start;
    const uint8_t *end = start + data.length;
    uint64_t (^varint)(void) = ^uint64_t {
        uint64_t v = 0; int shift = 0;
        while (p < end) { uint8_t b = *p++; v |= (uint64_t)(b & 0x7F) << shift; shift += 7; if (!(b & 0x80)) break; }
        return v;
    };
    while (p < end) {
        uint64_t key = varint();
        uint32_t field = (uint32_t)(key >> 3), wire = key & 7;
        id value = nil;
        if (wire == 0) value = @(varint());
        else if (wire == 1 && end - p >= 8) { uint64_t v; memcpy(&v, p, 8); p += 8; value = @(NSSwapLittleLongLongToHost(v)); }
        else if (wire == 5 && end - p >= 4) { uint32_t v; memcpy(&v, p, 4); p += 4; value = @(NSSwapLittleIntToHost(v)); }
        else if (wire == 2) {
            uint64_t n = varint();
            if ((uint64_t)(end - p) < n) break;
            value = [NSData dataWithBytes:p length:n]; p += n;
        } else break;
        NSMutableArray *list = out[@(field)] ?: (out[@(field)] = [NSMutableArray new]);
        [list addObject:value];
    }
    return out;
}

static uint64_t PBNum(NSDictionary *m, uint32_t field, uint64_t fallback)
{
    NSNumber *n = [m[@(field)] firstObject];
    return [n isKindOfClass:NSNumber.class] ? n.unsignedLongLongValue : fallback;
}

static NSData *PBData(NSDictionary *m, uint32_t field)
{
    NSData *d = [m[@(field)] firstObject];
    return [d isKindOfClass:NSData.class] ? d : nil;
}

static NSString *PBString(NSDictionary *m, uint32_t field)
{
    NSData *d = PBData(m, field);
    return d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
}

static NSDictionary<NSString *, NSString *> *Headers(NSArray *entries)
{
    NSMutableDictionary *headers = [NSMutableDictionary new];
    for (NSData *entry in entries) {
        NSDictionary *h = PBParse(entry);
        NSString *name = PBString(h, 1), *value = PBString(h, 2);
        if (name && value) headers[name] = value;
    }
    return headers;
}

#pragma mark - Inflating Steam's gzip and zip bodies

static NSData *Inflate(const void *bytes, size_t length, int windowBits, size_t expected)
{
    z_stream z = {0};
    if (inflateInit2(&z, windowBits) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:expected ? expected : length * 4 + 1024];
    z.next_in = (Bytef *)bytes;
    z.avail_in = (uInt)length;
    int status;
    do {
        if (z.total_out >= out.length) out.length *= 2;
        z.next_out = (Bytef *)out.mutableBytes + z.total_out;
        z.avail_out = (uInt)(out.length - z.total_out);
        status = inflate(&z, Z_NO_FLUSH);
    } while (status == Z_OK);
    inflateEnd(&z);
    if (status != Z_STREAM_END) return nil;
    out.length = z.total_out;
    return out;
}

/// Steam stores larger cloud files as a zip with one entry; this returns that entry.
static NSData *UnzipSingle(NSData *zip, size_t expected)
{
    const uint8_t *p = zip.bytes;
    if (zip.length < 30 || p[0] != 'P' || p[1] != 'K' || p[2] != 3 || p[3] != 4) return nil;
    uint16_t method = p[8] | p[9] << 8, nameLen = p[26] | p[27] << 8, extraLen = p[28] | p[29] << 8;
    size_t start = 30 + nameLen + extraLen;
    if (start > zip.length) return nil;
    if (method == 0) return [zip subdataWithRange:NSMakeRange(start, MIN(expected, zip.length - start))];
    if (method != 8) return nil;
    return Inflate(p + start, zip.length - start, -MAX_WBITS, expected);
}

#pragma mark - Files and the sync rule

@implementation HadesCloudFile
@end

static NSDictionary<NSString *, NSString *> *Hashes(NSArray<HadesCloudFile *> *files)
{
    NSMutableDictionary *h = [NSMutableDictionary new];
    for (HadesCloudFile *f in files) h[f.name] = f.sha1.lowercaseString;
    return h;
}

HadesCloudAction HadesCloudDecide(NSArray<HadesCloudFile *> *local, NSArray<HadesCloudFile *> *cloud,
                                  NSDictionary<NSString *, NSString *> *recordLocal, NSDictionary<NSString *, NSString *> *recordCloud)
{
    NSDictionary *here = Hashes(local), *there = Hashes(cloud);
    if ([here isEqualToDictionary:there]) return HadesCloudActionNone;
    if (!recordLocal || !recordCloud) {
        if (here.count == 0) return HadesCloudActionDownload;
        if (there.count == 0) return HadesCloudActionUpload;
        return HadesCloudActionConflict;
    }
    BOOL changedHere = ![here isEqualToDictionary:recordLocal];
    BOOL changedThere = ![there isEqualToDictionary:recordCloud];
    if (changedHere && changedThere) return HadesCloudActionConflict;
    if (changedThere) return HadesCloudActionDownload;
    if (changedHere) return HadesCloudActionUpload;
    return HadesCloudActionNone;
}

#pragma mark - The connection

@interface HadesSteamConnection ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionWebSocketTask *socket;
@property (nonatomic, strong) NSMutableArray<NSData *> *pending;
@property (nonatomic) uint64_t steamid;
@property (nonatomic) uint64_t clientSession;
@property (nonatomic) uint64_t job;
@property (nonatomic) NSTimeInterval timeout;
@end

@implementation HadesSteamConnection

+ (NSArray<NSString *> *)serversWithTimeout:(NSTimeInterval)timeout error:(NSError **)error
{
    NSURL *url = [NSURL URLWithString:@"https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cellid=0&cmtype=websockets"];
    NSData *body = [self fetch:[NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout]
                       status:NULL error:error];
    if (!body) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    NSMutableArray *out = [NSMutableArray new];
    for (NSDictionary *server in json[@"response"][@"serverlist"])
        if ([server[@"type"] isEqual:@"websockets"] && [server[@"endpoint"] isKindOfClass:NSString.class]) [out addObject:server[@"endpoint"]];
    if (!out.count && error) *error = CloudError(1, @"Steam listed no connection servers.");
    return out.count ? out : nil;
}

/// A blocking HTTPS request. `status` gets the HTTP status.
+ (NSData *)fetch:(NSURLRequest *)request status:(NSInteger *)status error:(NSError **)error
{
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *result = nil;
    __block NSError *failure = nil;
    __block NSInteger code = 0;
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        result = data; failure = err; code = [(NSHTTPURLResponse *)response statusCode];
        dispatch_semaphore_signal(done);
    }] resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status) *status = code;
    if (failure) { if (error) *error = failure; return nil; }
    if (code < 200 || code >= 300) {
        if (error) *error = CloudError(code, [NSString stringWithFormat:@"%@ answered HTTP %ld.", request.URL.host, (long)code]);
        return nil;
    }
    return result ?: [NSData data];
}

+ (instancetype)connectWithAccount:(NSString *)account refreshToken:(NSString *)token timeout:(NSTimeInterval)timeout error:(NSError **)error
{
    NSArray *servers = [self serversWithTimeout:timeout error:error];
    if (!servers) return nil;
    NSError *last = nil;
    for (NSString *endpoint in [servers subarrayWithRange:NSMakeRange(0, MIN(3u, servers.count))]) {
        HadesSteamConnection *c = [self new];
        c.timeout = timeout;
        c.pending = [NSMutableArray new];
        c.steamid = 76561197960265728ull;  // an individual account with no account number yet, as SteamKit2 logs on
        c.job = arc4random();
        NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForRequest = timeout;
        c.session = [NSURLSession sessionWithConfiguration:config];
        c.socket = [c.session webSocketTaskWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"wss://%@/cmsocket/", endpoint]]];
        c.socket.maximumMessageSize = 16 * 1024 * 1024;
        [c.socket resume];
        if ([c logOn:account token:token error:&last]) return c;
        [c close];
        // A refused logon is final; only a connection problem is worth another server.
        if ([last.domain isEqual:HadesCloudErrorDomain] && last.code == 5) break;
    }
    if (error) *error = last;
    return nil;
}

- (void)close
{
    [self.socket cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
    [self.session invalidateAndCancel];
}

- (BOOL)send:(uint32_t)emsg body:(NSData *)body jobName:(NSString *)jobName job:(uint64_t)job error:(NSError **)error
{
    PB *header = [[[PB new] f64:1 v:self.steamid] u:2 v:self.clientSession];
    if (jobName) { [header f64:10 v:job]; [header s:12 v:jobName]; }
    NSMutableData *frame = [NSMutableData new];
    uint32_t e = NSSwapHostIntToLittle(emsg | kProto), hlen = NSSwapHostIntToLittle((uint32_t)header.data.length);
    [frame appendBytes:&e length:4];
    [frame appendBytes:&hlen length:4];
    [frame appendData:header.data];
    [frame appendData:body];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSError *failure = nil;
    [self.socket sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithData:frame] completionHandler:^(NSError *err) {
        failure = err;
        dispatch_semaphore_signal(done);
    }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(self.timeout * NSEC_PER_SEC)))) failure = CloudError(2, @"Steam did not take the message in time.");
    if (failure && error) *error = failure;
    return failure == nil;
}

/// Splits one frame into its messages (a Multi holds several, sometimes gzipped) and queues them.
- (void)unpack:(NSData *)frame
{
    if (frame.length < 8) return;
    const uint8_t *p = frame.bytes;
    uint32_t raw = p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
    if (!(raw & kProto)) return;  // older non-protobuf messages; none matter here
    uint32_t hlen = p[4] | p[5] << 8 | p[6] << 16 | (uint32_t)p[7] << 24;
    if (8 + (uint64_t)hlen > frame.length) return;
    if ((raw & ~kProto) != kEMsgMulti) { [self.pending addObject:frame]; return; }
    NSDictionary *multi = PBParse([frame subdataWithRange:NSMakeRange(8 + hlen, frame.length - 8 - hlen)]);
    NSData *payload = PBData(multi, 2);
    if (PBNum(multi, 1, 0)) payload = Inflate(payload.bytes, payload.length, 16 + MAX_WBITS, (size_t)PBNum(multi, 1, 0));
    const uint8_t *q = payload.bytes;
    size_t i = 0;
    while (i + 4 <= payload.length) {
        uint32_t size = q[i] | q[i + 1] << 8 | q[i + 2] << 16 | (uint32_t)q[i + 3] << 24;
        if (i + 4 + size > payload.length) break;
        [self unpack:[payload subdataWithRange:NSMakeRange(i + 4, size)]];
        i += 4 + size;
    }
}

/// Waits for a message `emsg` (for job `job` when non-zero). Returns its header and body.
- (BOOL)waitFor:(uint32_t)emsg job:(uint64_t)job header:(NSDictionary **)header body:(NSData **)body error:(NSError **)error
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:self.timeout];
    while (deadline.timeIntervalSinceNow > 0) {
        for (NSUInteger i = 0; i < self.pending.count; i++) {
            NSData *frame = self.pending[i];
            const uint8_t *p = frame.bytes;
            uint32_t e = (p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24) & ~kProto;
            uint32_t hlen = p[4] | p[5] << 8 | p[6] << 16 | (uint32_t)p[7] << 24;
            NSDictionary *h = PBParse([frame subdataWithRange:NSMakeRange(8, hlen)]);
            if (e != emsg || (job && PBNum(h, 11, 0) != job)) continue;
            [self.pending removeObjectAtIndex:i];
            *header = h;
            *body = [frame subdataWithRange:NSMakeRange(8 + hlen, frame.length - 8 - hlen)];
            return YES;
        }
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSURLSessionWebSocketMessage *message = nil;
        __block NSError *failure = nil;
        [self.socket receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *err) {
            message = m; failure = err;
            dispatch_semaphore_signal(done);
        }];
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(deadline.timeIntervalSinceNow * NSEC_PER_SEC)))) break;
        if (failure) { if (error) *error = failure; return NO; }
        if (message.type == NSURLSessionWebSocketMessageTypeData) [self unpack:message.data];
    }
    if (error) *error = CloudError(3, @"Steam did not answer in time.");
    return NO;
}

- (BOOL)logOn:(NSString *)account token:(NSString *)token error:(NSError **)error
{
    if (![self send:kEMsgHello body:[[PB new] u:1 v:kProtocolVersion].data jobName:nil job:0 error:error]) return NO;
    PB *logon = [[[[[PB new] u:1 v:kProtocolVersion] s:6 v:@"english"] u:7 v:16] u:8 v:1];
    [[[logon s:50 v:account] s:108 v:token] s:96 v:@"Hades II on iPhone"];
    if (![self send:kEMsgLogon body:logon.data jobName:nil job:0 error:error]) return NO;
    NSDictionary *header; NSData *body;
    if (![self waitFor:kEMsgLogonResponse job:0 header:&header body:&body error:error]) return NO;
    uint64_t result = PBNum(PBParse(body), 1, 2);
    if (result != 1) {
        if (error) *error = CloudError(5, [NSString stringWithFormat:@"Steam refused the sign-in (EResult %llu). Sign in again.", result]);
        return NO;
    }
    self.steamid = PBNum(header, 1, self.steamid);
    self.clientSession = PBNum(header, 2, 0);
    return YES;
}

/// Calls a Cloud service method. Returns the reply, or nil with `error` (code = Steam's EResult).
- (NSDictionary *)call:(NSString *)method body:(PB *)body error:(NSError **)error
{
    uint64_t job = ++self.job;
    if (![self send:kEMsgServiceCall body:body.data jobName:method job:job error:error]) return nil;
    NSDictionary *header; NSData *reply;
    if (![self waitFor:kEMsgServiceResponse job:job header:&header body:&reply error:error]) return nil;
    uint64_t result = PBNum(header, 13, 1);
    if (result != 1) {
        if (error) *error = CloudError((NSInteger)result, [NSString stringWithFormat:@"%@ answered EResult %llu.", method, result]);
        return nil;
    }
    return PBParse(reply);
}

- (NSArray<HadesCloudFile *> *)listFilesForApp:(uint32_t)appid error:(NSError **)error
{
    NSMutableArray *files = [NSMutableArray new];
    for (;;) {
        PB *request = [[[[[PB new] u:1 v:appid] u:2 v:1] u:3 v:100] u:4 v:files.count];
        NSDictionary *reply = [self call:@"Cloud.EnumerateUserFiles#1" body:request error:error];
        if (!reply) return nil;
        NSArray *page = reply[@1] ?: @[];
        for (NSData *entry in page) {
            NSDictionary *f = PBParse(entry);
            HadesCloudFile *file = [HadesCloudFile new];
            file.name = PBString(f, 3) ?: @"";
            file.timestamp = PBNum(f, 4, 0);
            file.size = PBNum(f, 5, 0);
            file.sha1 = (PBString(f, 10) ?: @"").lowercaseString;
            [files addObject:file];
        }
        if (page.count == 0 || files.count >= PBNum(reply, 2, 0)) return files;
    }
}

- (NSData *)downloadFile:(NSString *)name app:(uint32_t)appid error:(NSError **)error
{
    NSDictionary *r = [self call:@"Cloud.ClientFileDownload#1" body:[[[PB new] u:1 v:appid] s:2 v:name] error:error];
    if (!r) return nil;
    NSString *url = [NSString stringWithFormat:@"%@://%@%@", PBNum(r, 9, 1) ? @"https" : @"http", PBString(r, 7), PBString(r, 8)];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    request.timeoutInterval = 60;
    [Headers(r[@10]) enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [request setValue:v forHTTPHeaderField:k]; }];
    NSData *data = [HadesSteamConnection fetch:request status:NULL error:error];
    if (!data) return nil;
    uint64_t raw = PBNum(r, 3, data.length);
    if (raw != data.length) data = UnzipSingle(data, (size_t)raw);
    NSData *sha = PBData(r, 4);
    if (!data || (sha.length && ![SHA1Raw(data) isEqualToData:sha])) {
        if (error) *error = CloudError(4, [NSString stringWithFormat:@"%@ did not download whole.", name]);
        return nil;
    }
    return data;
}

- (BOOL)uploadFiles:(NSDictionary<NSString *, NSData *> *)files timestamps:(NSDictionary<NSString *, NSNumber *> *)timestamps
                app:(uint32_t)appid machineName:(NSString *)machine error:(NSError **)error
{
    PB *begin = [[[PB new] u:1 v:appid] s:2 v:machine];
    for (NSString *name in files) [begin s:3 v:name];
    NSDictionary *batch = [self call:@"Cloud.BeginAppUploadBatch#1" body:begin error:error];
    if (!batch) return NO;
    uint64_t batchId = PBNum(batch, 1, 0);
    BOOL ok = YES;
    for (NSString *name in files) {
        NSData *data = files[name];
        NSData *sha = SHA1Raw(data);
        PB *request = [[[[[[[[PB new] u:1 v:appid] u:2 v:data.length] u:3 v:data.length] b:4 d:sha]
                         u:5 v:timestamps[name].unsignedLongLongValue] s:6 v:name] u:13 v:batchId];
        NSError *beginError = nil;
        NSDictionary *blocks = [self call:@"Cloud.ClientBeginFileUpload#1" body:request error:&beginError];
        if (!blocks) {
            if (beginError.code == 29) continue;  // DuplicateRequest: Steam already has these exact bytes
            if (error) *error = beginError;
            ok = NO;
            break;
        }
        BOOL sent = YES;
        for (NSData *entry in blocks[@2]) {
            NSDictionary *b = PBParse(entry);
            NSString *url = [NSString stringWithFormat:@"%@://%@%@", PBNum(b, 3, 1) ? @"https" : @"http", PBString(b, 1), PBString(b, 2)];
            NSMutableURLRequest *put = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
            put.HTTPMethod = @"PUT";
            put.timeoutInterval = 60;
            [Headers(b[@5]) enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [put setValue:v forHTTPHeaderField:k]; }];
            uint64_t offset = PBNum(b, 6, 0), length = PBNum(b, 7, data.length);
            put.HTTPBody = PBData(b, 8) ?: [data subdataWithRange:NSMakeRange((NSUInteger)offset, (NSUInteger)MIN(length, data.length - offset))];
            if (![HadesSteamConnection fetch:put status:NULL error:error]) { sent = NO; break; }
        }
        NSDictionary *commit = [self call:@"Cloud.ClientCommitFileUpload#1"
                                     body:[[[[[PB new] u:1 v:sent] u:2 v:appid] b:3 d:sha] s:4 v:name] error:sent ? error : NULL];
        if (!sent || !commit || !PBNum(commit, 1, 0)) {
            if (sent && commit && error) *error = CloudError(6, [NSString stringWithFormat:@"Steam did not keep %@.", name]);
            ok = NO;
            break;
        }
    }
    [self call:@"Cloud.CompleteAppUploadBatchBlocking#1" body:[[[[PB new] u:1 v:appid] u:2 v:batchId] u:3 v:ok ? 1 : 2] error:NULL];
    return ok;
}
@end

#pragma mark - The save folder

@implementation HadesSaveFolder {
    NSString *_prefix;
}

- (instancetype)initWithFolder:(NSString *)folder cloudPrefix:(NSString *)prefix
{
    if ((self = [super init])) { _folder = folder; _prefix = prefix; }
    return self;
}

- (NSString *)fileName:(NSString *)cloudName
{
    return [cloudName hasPrefix:_prefix] ? [cloudName substringFromIndex:_prefix.length] : nil;
}

- (BOOL)syncs:(NSString *)cloudName
{
    NSString *file = [self fileName:cloudName];
    return file && ![file containsString:@"/"] && [file hasPrefix:@"Profile"] && [file hasSuffix:@".sav"];
}

- (NSArray<HadesCloudFile *> *)list
{
    NSMutableArray *out = [NSMutableArray new];
    for (NSString *file in [NSFileManager.defaultManager contentsOfDirectoryAtPath:self.folder error:NULL]) {
        NSString *name = [_prefix stringByAppendingString:file];
        if (![self syncs:name]) continue;
        NSString *path = [self.folder stringByAppendingPathComponent:file];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        NSDate *changed = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL].fileModificationDate;
        HadesCloudFile *f = [HadesCloudFile new];
        f.name = name;
        f.sha1 = HadesSHA1Hex(data);
        f.size = data.length;
        f.timestamp = (uint64_t)changed.timeIntervalSince1970;
        [out addObject:f];
    }
    return out;
}

- (NSData *)read:(NSString *)cloudName
{
    NSString *file = [self fileName:cloudName];
    return file ? [NSData dataWithContentsOfFile:[self.folder stringByAppendingPathComponent:file]] : nil;
}

- (BOOL)write:(NSData *)data name:(NSString *)cloudName timestamp:(uint64_t)timestamp error:(NSError **)error
{
    NSString *file = [self fileName:cloudName];
    if (!file || ![self syncs:cloudName]) { if (error) *error = CloudError(7, @"Not a save file."); return NO; }
    [NSFileManager.defaultManager createDirectoryAtPath:self.folder withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *path = [self.folder stringByAppendingPathComponent:file];
    if (![data writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate: [NSDate dateWithTimeIntervalSince1970:timestamp]} ofItemAtPath:path error:NULL];
    return YES;
}

- (BOOL)remove:(NSString *)cloudName error:(NSError **)error
{
    NSString *file = [self fileName:cloudName];
    if (!file || ![self syncs:cloudName]) { if (error) *error = CloudError(7, @"Not a save file."); return NO; }
    return [NSFileManager.defaultManager removeItemAtPath:[self.folder stringByAppendingPathComponent:file] error:error];
}

- (BOOL)backUpTo:(NSString *)backupFolder error:(NSError **)error
{
    if (![NSFileManager.defaultManager createDirectoryAtPath:backupFolder withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    for (HadesCloudFile *f in [self list]) {
        NSString *file = [self fileName:f.name];
        if (![NSFileManager.defaultManager copyItemAtPath:[self.folder stringByAppendingPathComponent:file]
                                                   toPath:[backupFolder stringByAppendingPathComponent:file] error:error]) return NO;
    }
    return YES;
}
@end

#pragma mark - The record of the last sync

@implementation HadesSyncRecord
static NSString *const kRecordHeader = @"hades2-cloud-sync 1";

+ (instancetype)recordWithLocal:(NSArray<HadesCloudFile *> *)local cloud:(NSArray<HadesCloudFile *> *)cloud
{
    HadesSyncRecord *r = [self new];
    r.local = Hashes(local);
    r.cloud = Hashes(cloud);
    r.synced = (uint64_t)NSDate.date.timeIntervalSince1970;
    return r;
}

+ (instancetype)loadFrom:(NSString *)path
{
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL];
    NSArray *lines = [text componentsSeparatedByString:@"\n"];
    if (lines.count < 2 || ![lines[0] isEqual:kRecordHeader] || ![lines[1] hasPrefix:@"synced "]) return nil;
    HadesSyncRecord *r = [self new];
    r.synced = (uint64_t)[[lines[1] substringFromIndex:7] longLongValue];
    NSMutableDictionary *local = [NSMutableDictionary new], *cloud = [NSMutableDictionary new];
    for (NSString *line in [lines subarrayWithRange:NSMakeRange(2, lines.count - 2)]) {
        if (!line.length) continue;
        NSArray *parts = [line componentsSeparatedByString:@"\t"];
        if (parts.count != 3) return nil;
        if ([parts[0] isEqual:@"L"]) local[parts[2]] = parts[1];
        else if ([parts[0] isEqual:@"C"]) cloud[parts[2]] = parts[1];
        else return nil;
    }
    r.local = local;
    r.cloud = cloud;
    return r;
}

- (BOOL)saveTo:(NSString *)path
{
    NSMutableString *text = [NSMutableString stringWithFormat:@"%@\nsynced %llu\n", kRecordHeader, self.synced];
    for (NSString *side in @[@"L", @"C"]) {
        NSDictionary *files = [side isEqual:@"L"] ? self.local : self.cloud;
        for (NSString *name in [files.allKeys sortedArrayUsingSelector:@selector(compare:)])
            [text appendFormat:@"%@\t%@\t%@\n", side, files[name], name];
    }
    [NSFileManager.defaultManager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    return [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}
@end
