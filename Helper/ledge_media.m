// libledgemedia: streams now-playing info from the private MediaRemote framework.
// Loaded into /usr/bin/perl by ledge-media.pl (see that file for why).
//
// Output (stdout): one JSON object per line, only when something changed.
//   {"empty":true}  or
//   {"title","artist","album","playing","duration","elapsed","timestamp","rate","pid",
//    "artwork": "<base64 JPEG, max 128 px>" | ""   (present only when the artwork changed)}
// Input (stdin): lines "toggle", "play", "pause", "next", "previous". EOF => exit.
//
// Event-driven: MediaRemote notifications, debounced 150 ms. No polling.

#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include <dlfcn.h>
#include <stdio.h>
#include <unistd.h>

typedef void (*MRGetInfoFn)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef void (*MRRegisterFn)(dispatch_queue_t);
typedef void (*MRIsPlayingFn)(dispatch_queue_t, void (^)(Boolean));
typedef void (*MRGetPIDFn)(dispatch_queue_t, void (^)(int));
typedef Boolean (*MRSendCommandFn)(int, CFDictionaryRef);

static MRGetInfoFn MRGetInfo;
static MRRegisterFn MRRegister;
static MRIsPlayingFn MRIsPlaying;
static MRGetPIDFn MRGetPID;
static MRSendCommandFn MRSendCommand;

static dispatch_queue_t gQueue;
static BOOL gEmitScheduled = NO;
static NSString *gLastLine = nil;
static NSString *gLastArtKey = nil;

static NSString *ThumbnailBase64(NSData *data) {
    if (data.length == 0) return @"";
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return @"";
    NSDictionary *opts = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize: @128,
        (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
    };
    CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    CFRelease(src);
    if (!thumb) return @"";
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    if (!dst) { CGImageRelease(thumb); return @""; }
    CGImageDestinationAddImage(dst, thumb, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.85});
    CGImageDestinationFinalize(dst);
    CFRelease(dst);
    CGImageRelease(thumb);
    return [out base64EncodedStringWithOptions:0];
}

static void WriteLine(NSDictionary *obj) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static void Emit(void) {
    gEmitScheduled = NO;
    MRGetInfo(gQueue, ^(CFDictionaryRef cfInfo) {
        NSDictionary *info = (__bridge NSDictionary *)cfInfo;
        MRIsPlaying(gQueue, ^(Boolean playing) {
            MRGetPID(gQueue, ^(int pid) {
                @autoreleasepool {
                    NSMutableDictionary *o = [NSMutableDictionary dictionary];
                    NSString *title = info[@"kMRMediaRemoteNowPlayingInfoTitle"];
                    if (info.count == 0 || title.length == 0) {
                        o[@"empty"] = @YES;
                        gLastArtKey = nil;
                    } else {
                        o[@"title"] = title;
                        o[@"artist"] = info[@"kMRMediaRemoteNowPlayingInfoArtist"] ?: @"";
                        o[@"album"] = info[@"kMRMediaRemoteNowPlayingInfoAlbum"] ?: @"";
                        o[@"playing"] = @(playing ? YES : NO);
                        o[@"pid"] = @(pid);
                        id duration = info[@"kMRMediaRemoteNowPlayingInfoDuration"];
                        id elapsed = info[@"kMRMediaRemoteNowPlayingInfoElapsedTime"];
                        id rate = info[@"kMRMediaRemoteNowPlayingInfoPlaybackRate"];
                        NSDate *ts = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
                        if (duration) o[@"duration"] = duration;
                        if (elapsed) o[@"elapsed"] = elapsed;
                        if (rate) o[@"rate"] = rate;
                        if ([ts isKindOfClass:[NSDate class]]) o[@"timestamp"] = @(ts.timeIntervalSince1970);
                    }
                    // Dedupe identical states (MediaRemote fires several notifications per change).
                    NSData *keyJSON = [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingSortedKeys error:nil];
                    NSString *line = [[NSString alloc] initWithData:keyJSON encoding:NSUTF8StringEncoding];

                    NSData *art = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
                    NSString *artKey = nil;
                    if (o[@"empty"] == nil) {
                        artKey = [NSString stringWithFormat:@"%@|%@|%lu|%lu",
                                  o[@"title"], o[@"album"], (unsigned long)art.length, (unsigned long)art.hash];
                    }
                    BOOL artChanged = artKey && ![artKey isEqualToString:gLastArtKey ?: @""];
                    if (artChanged) {
                        o[@"artwork"] = ThumbnailBase64(art);
                        gLastArtKey = artKey;
                    }
                    if (!artChanged && [line isEqualToString:gLastLine]) return;
                    gLastLine = line;
                    WriteLine(o);
                }
            });
        });
    });
}

static void ScheduleEmit(void) {
    dispatch_async(gQueue, ^{
        if (gEmitScheduled) return;
        gEmitScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), gQueue, ^{ Emit(); });
    });
}

static void HandleCommand(NSString *cmd) {
    // MRMediaRemoteCommand values.
    int c = -1;
    if ([cmd isEqualToString:@"play"]) c = 0;
    else if ([cmd isEqualToString:@"pause"]) c = 1;
    else if ([cmd isEqualToString:@"toggle"]) c = 2;
    else if ([cmd isEqualToString:@"next"]) c = 4;
    else if ([cmd isEqualToString:@"previous"]) c = 5;
    if (c >= 0 && MRSendCommand) MRSendCommand(c, NULL);
}

__attribute__((visibility("default")))
void ledge_media_stream(void *unusedInterpreter, void *unusedCV) {
    @autoreleasepool {
        void *mr = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
        if (!mr) { WriteLine(@{@"error": @"MediaRemote not found"}); exit(2); }
        MRGetInfo = (MRGetInfoFn)dlsym(mr, "MRMediaRemoteGetNowPlayingInfo");
        MRRegister = (MRRegisterFn)dlsym(mr, "MRMediaRemoteRegisterForNowPlayingNotifications");
        MRIsPlaying = (MRIsPlayingFn)dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
        MRGetPID = (MRGetPIDFn)dlsym(mr, "MRMediaRemoteGetNowPlayingApplicationPID");
        MRSendCommand = (MRSendCommandFn)dlsym(mr, "MRMediaRemoteSendCommand");
        if (!MRGetInfo || !MRRegister || !MRIsPlaying || !MRGetPID) {
            WriteLine(@{@"error": @"MediaRemote symbols missing"});
            exit(2);
        }

        gQueue = dispatch_queue_create("ledge.media", DISPATCH_QUEUE_SERIAL);
        MRRegister(gQueue);

        NSArray *names = @[
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
        ];
        for (NSString *name in names) {
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil
                                                          usingBlock:^(NSNotification *n) { ScheduleEmit(); }];
        }

        // Commands on stdin; EOF means Ledge went away, so exit.
        static NSMutableData *buffer;
        buffer = [NSMutableData data];
        dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, gQueue);
        dispatch_source_set_event_handler(input, ^{
            char chunk[256];
            ssize_t n = read(STDIN_FILENO, chunk, sizeof chunk);
            if (n <= 0) exit(0);
            [buffer appendBytes:chunk length:(NSUInteger)n];
            while (1) {
                const char *bytes = buffer.bytes;
                void *nl = memchr(bytes, '\n', buffer.length);
                if (!nl) break;
                NSUInteger len = (NSUInteger)((const char *)nl - bytes);
                NSString *cmd = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
                [buffer replaceBytesInRange:NSMakeRange(0, len + 1) withBytes:NULL length:0];
                HandleCommand([cmd stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]);
            }
        });
        dispatch_resume(input);
        static dispatch_source_t keep;
        keep = input;

        ScheduleEmit();
        CFRunLoopRun();
    }
    exit(0);
}
