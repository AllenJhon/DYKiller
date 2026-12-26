// DKMediaSaveTask.m — 串行执行一次保存：逐项下载、校验、转换、写入相册并汇总结果。
#import "DKMediaSaveTask.h"
#import "DKMediaDownloader.h"
#import "DKMediaFormat.h"
#import "DKMediaLibrary.h"
#import "DKMediaLivePhoto.h"
#import "DKMediaSaveDiagnostics.h"
#import "DKMediaSaveHUD.h"
#import "DKPrompt.h"
#import "DKBugLog.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import <UIKit/UIKit.h>

__attribute__((constructor)) static void DKMediaSaveRegisterHaptic(void) {
    DKSettingsRegister(DKKeyMediaSaveHaptic, ^AWESettingItemModel *{
        return DKMakeSwitch(DKKeyMediaSaveHaptic, @"保存完成震动", @"媒体保存成功完成时轻震一下；失败或取消时不震。");
    });
}

static NSString *const DKImageAccept = @"image/heic,image/heif,image/webp,image/jpeg,image/*;q=0.8,*/*;q=0.5";
// 单文件字节上限。
static const long long DKMaxPhotoBytes = 64LL * 1024 * 1024;
static const long long DKMaxVideoBytes = 1024LL * 1024 * 1024;
static const long long DKMaxPairedBytes = 256LL * 1024 * 1024;
static const long long DKMaxAudioBytes = 128LL * 1024 * 1024;

@interface DKMediaSaveTask : NSObject
@property (nonatomic, copy) NSArray<DKMediaSaveItem *> *items;
@property (nonatomic, copy) NSString *source;
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) DKMediaDownloader *downloader;
@property (nonatomic, strong) NSTimer *timer, *watchdog;
@property (nonatomic, copy) NSString *watchdogStage;
@property (nonatomic, assign) NSUInteger index, saved, failed;
// 已开始下载的单元下标；下载器的进度只在它等于 index 时属于当前单元。
@property (nonatomic, assign) NSInteger fetchingIndex;
@property (nonatomic, copy) NSString *lastError;
@property (atomic, assign) BOOL cancelled, finished, sharePresented;
@property (nonatomic, assign) BOOL audioOnly;
@property (nonatomic, assign) DKMediaHUDScene scene;
@property (nonatomic, weak) UIWindowScene *windowScene;
@property (nonatomic, strong) DKMediaSaveHUD *hud;
@end

static DKMediaSaveTask *gDKActiveTask;

static NSString *DKVideoCheck(NSURL *file) {
    DKMediaFileType type = DKMediaSniff(file);
    if (type != DKMediaFileVideo) return [NSString stringWithFormat:@"不是视频（%@）", DKMediaFileTypeName(type)];
    NSString *codec = nil;
    return DKMediaVideoPlayable(file, &codec) ? nil : [NSString stringWithFormat:@"编码 %@ 无法存入相册或视频参数超限", codec];
}

static NSString *DKImageCheck(NSURL *file) {
    DKMediaFileType type = DKMediaSniff(file);
    if (!DKMediaIsImageType(type)) return [NSString stringWithFormat:@"格式 %@ 无法存入相册", DKMediaFileTypeName(type)];
    return DKMediaImageValid(file) ? nil : @"图片损坏、尺寸/帧数超限或无法解码";
}

static NSString *DKAudioCheck(NSURL *file) {
    return DKMediaAudioValid(file) ? nil : @"不是可用的音频文件";
}

// 单项按类型；多项全是图片为多图，否则为混排。
static DKMediaHUDScene DKMediaHUDSceneForItems(NSArray<DKMediaSaveItem *> *items) {
    if (items.count > 1) {
        for (DKMediaSaveItem *item in items) {
            if (item.kind != DKMediaKindImage) return DKMediaHUDSceneMixed;
        }
        return DKMediaHUDSceneAlbum;
    }
    switch (items.firstObject.kind) {
        case DKMediaKindVideo: return DKMediaHUDSceneVideo;
        case DKMediaKindImage: return DKMediaHUDSceneImage;
        case DKMediaKindLivePhoto: return DKMediaHUDSceneLive;
        case DKMediaKindAnimated: return DKMediaHUDSceneSticker;
        case DKMediaKindAudio: return DKMediaHUDSceneMusic;
    }
    return DKMediaHUDSceneVideo;
}

static NSString *DKFileSize(NSURL *file) {
    NSNumber *size = nil;
    [file getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
    return [NSByteCountFormatter stringFromByteCount:size.longLongValue countStyle:NSByteCountFormatterCountStyleFile];
}

// 清扫临时目录里遗留的 UUID 任务目录（单任务串行，任务开始时存在的都是孤儿）；
// 保留的音乐文件在缓存目录，超过 7 天清掉。
static void DKSweepOrphans(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYKillerMediaSave"];
    for (NSString *name in [fm contentsOfDirectoryAtPath:tmp error:nil]) {
        if ([[NSUUID alloc] initWithUUIDString:name]) {
            [fm removeItemAtPath:[tmp stringByAppendingPathComponent:name] error:nil];
        }
    }
    NSString *cache = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"DYKillerMediaSave"];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 3600];
    for (NSString *name in [fm contentsOfDirectoryAtPath:cache error:nil]) {
        if (![name hasPrefix:@"music-"]) continue;
        NSString *path = [cache stringByAppendingPathComponent:name];
        NSDate *modified = [fm attributesOfItemAtPath:path error:nil].fileModificationDate;
        if (modified && [modified compare:cutoff] == NSOrderedAscending) [fm removeItemAtPath:path error:nil];
    }
}

@implementation DKMediaSaveTask

#pragma mark - 看门狗（非下载阶段；下载由 session 超时兜底）

- (void)armWatchdog:(NSTimeInterval)seconds stage:(NSString *)stage {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        [self.watchdog invalidate];
        self.watchdogStage = stage;
        __weak typeof(self) weakSelf = self;
        self.watchdog = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.finished) return;
            if (!self.cancelled) {
                self.failed++;
                self.lastError = [NSString stringWithFormat:@"%@超时", self.watchdogStage ?: @"保存"];
                DKMediaSaveNote([NSString stringWithFormat:@"[%@] %@", self.source, self.lastError]);
            }
            [self finish];
        }];
    });
}

- (void)disarmWatchdog {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.watchdog invalidate];
        self.watchdog = nil;
    });
}

- (void)start {
    DKSweepOrphans();
    self.fetchingIndex = -1;
    self.audioOnly = YES;
    for (DKMediaSaveItem *item in self.items) self.audioOnly = self.audioOnly && item.kind == DKMediaKindAudio;
    self.scene = DKMediaHUDSceneForItems(self.items);

    __weak typeof(self) weakSelf = self;
    self.hud = [[DKMediaSaveHUD alloc] initWithScene:self.scene windowScene:self.windowScene onCancel:^{ [weakSelf cancel]; }];
    [self.hud showProgress:[self progressTitle] fraction:[self progressFraction]];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
        [weakSelf.hud updateProgress:[weakSelf progressTitle] fraction:[weakSelf progressFraction]];
    }];

    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"DYKillerMediaSave" stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    self.directory = [NSURL fileURLWithPath:path isDirectory:YES];
    NSError *dirError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:self.directory withIntermediateDirectories:YES attributes:nil error:&dirError]) {
        self.lastError = [NSString stringWithFormat:@"无法创建临时目录：%@", dirError.localizedDescription ?: @"未知错误"];
        self.failed = self.items.count;
        [self finish];
        return;
    }
    self.downloader = [[DKMediaDownloader alloc] initWithDirectory:self.directory];
    if (self.audioOnly) { [self next]; return; }
    [self armWatchdog:120 stage:@"等待相册授权"];
    DKMediaLibraryAuthorize(^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakSelf.finished) return;
            [weakSelf disarmWatchdog];
            if (weakSelf.cancelled) { [weakSelf finish]; return; }
            if (granted) [weakSelf next];
            else { weakSelf.lastError = @"需要允许抖音添加照片"; weakSelf.failed = weakSelf.items.count; [weakSelf finish]; }
        });
    });
}

- (NSString *)progressTitle {
    if (self.audioOnly) return @"正在下载音乐";
    NSUInteger total = self.items.count;
    if (total <= 1) return @"正在保存";
    return [NSString stringWithFormat:@"正在保存 %lu/%lu", (unsigned long)MIN(self.index + 1, total), (unsigned long)total];
}

- (double)progressFraction {
    NSUInteger total = self.items.count;
    if (!total) return 0;
    double current = self.fetchingIndex == (NSInteger)self.index ? self.downloader.fraction : 0;
    return MIN(1.0, (MIN(self.index, total) + current) / total);
}

- (NSString *)successTitle {
    if (self.saved > 1) return [NSString stringWithFormat:@"已保存 %lu 项", (unsigned long)self.saved];
    switch (self.scene) {
        case DKMediaHUDSceneImage: return @"图片已保存";
        case DKMediaHUDSceneLive: return @"实况已保存到相册";
        case DKMediaHUDSceneSticker: return @"表情包已保存";
        case DKMediaHUDSceneMusic: return @"音乐已保存";
        default: return @"已保存到相册";
    }
}

- (void)cancel {
    if (self.finished || self.cancelled) return;
    self.cancelled = YES;
    [self.downloader cancel];
    // 非下载阶段靠各回调查 cancelled 收尾；分享面板已弹出时等用户操作完，其余阶段看门狗兜底。
    if (!self.sharePresented) [self armWatchdog:60 stage:@"取消后收尾"];
}

- (void)next {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        if (self.cancelled || self.index >= self.items.count) { [self finish]; return; }
        [self disarmWatchdog];
        [self.hud updateProgress:[self progressTitle] fraction:[self progressFraction]];
        DKMediaSaveItem *item = self.items[self.index];
        __block BOOL called = NO;
        void (^done)(NSString *, NSString *) = ^(NSString *error, NSString *detail) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (called || self.finished) return;
                called = YES;
                [self disarmWatchdog];
                BOOL wasCancelled = self.cancelled || [error isEqualToString:@"已取消"];
                if (wasCancelled) {
                    if (!error) self.saved++; // 取消前已实际写入的如实计数
                    DKMediaSaveNote([NSString stringWithFormat:@"[%@] %@ 已取消 %@", self.source, DKMediaKindName(item.kind), detail ?: @""]);
                    self.index++;
                    [self finish];
                    return;
                }
                if (error) { self.failed++; self.lastError = error; }
                else self.saved++;
                DKMediaSaveNote([NSString stringWithFormat:@"[%@] %@ %@ %@", self.source, DKMediaKindName(item.kind),
                                 error ? @"失败" : @"成功", error ?: (detail ?: @"")]);
                self.index++;
                [self next];
            });
        };
        self.fetchingIndex = (NSInteger)self.index;
        switch (item.kind) {
            case DKMediaKindVideo: [self saveVideo:item done:done]; break;
            case DKMediaKindLivePhoto: [self saveLivePhoto:item done:done]; break;
            case DKMediaKindAudio: [self shareAudio:item done:done]; break;
            case DKMediaKindImage:
            case DKMediaKindAnimated: [self savePhoto:item done:done]; break;
        }
    });
}

- (void)savePhoto:(DKMediaSaveItem *)item done:(void (^)(NSString *, NSString *))done {
    [self downloadPhoto:item preferGIF:item.kind == DKMediaKindAnimated done:done];
}

- (void)downloadPhoto:(DKMediaSaveItem *)item preferGIF:(BOOL)preferGIF done:(void (^)(NSString *, NSString *))done {
    if (self.cancelled) { done(@"已取消", nil); return; }
    [self disarmWatchdog];
    [self.downloader fetch:item.primary accept:preferGIF ? @"image/gif" : DKImageAccept maxBytes:DKMaxPhotoBytes
                  validate:^NSString *(NSURL *file) {
        return preferGIF ? (DKMediaGIFValid(file) ? nil : @"响应不是完整 GIF") : DKImageCheck(file);
    } completion:^(NSURL *file, DKMediaCandidate *candidate, NSString *url, NSString *error) {
        if (self.finished) return;
        if (self.cancelled) { done(@"已取消", nil); return; }
        if (error && preferGIF) {
            DKMediaSaveNote([NSString stringWithFormat:@"[%@] 网络 GIF 未取得，进入本地转换：%@", self.source, error]);
            [self downloadPhoto:item preferGIF:NO done:done];
            return;
        }
        if (error) { done(error, nil); return; }
        [self armWatchdog:120 stage:@"图片转换/写入相册"];
        DKMediaFileType type = DKMediaSniff(file);
        NSString *uti = nil;
        NSData *data = DKMediaPhotoData(file, type, &uti);
        if (self.finished) return;
        if (self.cancelled) { done(@"已取消", nil); return; }
        if (!data.length) { done([NSString stringWithFormat:@"本地转换失败（%@ 解码或图片编码失败）", DKMediaFileTypeName(type)], nil); return; }
        NSString *path = type == DKMediaFileGIF ? @"网络 GIF 原样保存"
            : ((type == DKMediaFileWebP || [uti isEqualToString:@"com.compuserve.gif"]) ? @"本地转换" : @"原图写入");
        NSString *detail = [NSString stringWithFormat:@"%@ %@ → %@ %@ 输入%@ 输出%@", path, candidate.tag, DKMediaFileTypeName(type), uti ?: @"", DKFileSize(file),
                            [NSByteCountFormatter stringFromByteCount:data.length countStyle:NSByteCountFormatterCountStyleFile]];
        DKMediaLibrarySavePhotoData(data, uti, ^(NSString *saveError) {
            done(saveError ? [NSString stringWithFormat:@"相册写入失败（%@）：%@", path, saveError] : nil, detail);
        });
    }];
}

// 下载作品音乐并合并进无声/静音轨视频；done(merged, nil) 或 done(nil, 原因)，取消时原因=已取消。
- (void)mergeMusic:(DKMediaSaveItem *)item intoVideo:(NSURL *)video done:(void (^)(NSURL *, NSString *))done {
    [self disarmWatchdog];
    [self.downloader fetch:item.music accept:nil maxBytes:DKMaxAudioBytes
                  validate:^NSString *(NSURL *file) { return DKAudioCheck(file); }
                completion:^(NSURL *audio, DKMediaCandidate *c, NSString *u, NSString *audioError) {
        if (self.finished) return;
        if (self.cancelled) { done(nil, @"已取消"); return; }
        if (audioError) { done(nil, [NSString stringWithFormat:@"音乐下载失败：%@", audioError]); return; }
        NSURL *output = [self.directory URLByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"mov"]];
        [self armWatchdog:300 stage:@"音乐合成"];
        DKMediaComposeAudio(video, audio, output, ^(NSURL *merged, NSString *mergeError) {
            if (self.finished) return;
            if (self.cancelled) { done(nil, @"已取消"); return; }
            done(merged, merged ? nil : [NSString stringWithFormat:@"音乐合成失败：%@", mergeError ?: @"未知原因"]);
        });
    }];
}

- (void)saveVideo:(DKMediaSaveItem *)item done:(void (^)(NSString *, NSString *))done {
    [self.downloader fetch:item.primary accept:nil maxBytes:DKMaxVideoBytes
                  validate:^NSString *(NSURL *file) { return DKVideoCheck(file); }
                completion:^(NSURL *file, DKMediaCandidate *candidate, NSString *url, NSString *error) {
        if (self.finished) return;
        if (self.cancelled) { done(@"已取消", nil); return; }
        if (error) { done(error, nil); return; }
        NSString *detail = [NSString stringWithFormat:@"%@ %@", candidate.tag, DKFileSize(file)];
        // 无音乐地址，或视频自带可听音轨时直接保存；无音轨/静音轨则合并作品音乐。
        if (!item.music.count || DKMediaVideoAudioAudible(file)) {
            [self armWatchdog:120 stage:@"写入相册"];
            DKMediaLibrarySaveVideo(file, ^(NSString *saveError) { done(saveError, detail); });
            return;
        }
        [self mergeMusic:item intoVideo:file done:^(NSURL *merged, NSString *mergeError) {
            if ([mergeError isEqualToString:@"已取消"]) { done(@"已取消", nil); return; }
            [self armWatchdog:120 stage:@"写入相册"];
            // 合并失败仍保存原视频，但按部分失败报告，不再谎报成功。
            DKMediaLibrarySaveVideo(merged ?: file, ^(NSString *saveError) {
                if (saveError) done(saveError, detail);
                else if (merged) done(nil, [detail stringByAppendingString:@" 已合并音乐"]);
                else done([NSString stringWithFormat:@"视频已保存，音乐未合并（%@）", mergeError], detail);
            });
        }];
    }];
}

- (void)saveLivePhoto:(DKMediaSaveItem *)item done:(void (^)(NSString *, NSString *))done {
    [self.downloader fetch:item.primary accept:DKImageAccept maxBytes:DKMaxPhotoBytes
                  validate:^NSString *(NSURL *file) { return DKImageCheck(file); }
                completion:^(NSURL *image, DKMediaCandidate *imageCandidate, NSString *u1, NSString *imageError) {
        if (self.finished) return;
        if (self.cancelled) { done(@"已取消", nil); return; }
        if (imageError) { done(imageError, nil); return; }
        [self.downloader fetch:item.paired accept:nil maxBytes:DKMaxPairedBytes
                      validate:^NSString *(NSURL *file) { return DKVideoCheck(file); }
                    completion:^(NSURL *video, DKMediaCandidate *videoCandidate, NSString *u2, NSString *videoError) {
            if (self.finished) return;
            if (self.cancelled) { done(@"已取消", nil); return; }
            if (videoError) { done(videoError, nil); return; }
            NSString *detail = [NSString stringWithFormat:@"%@ + %@", imageCandidate.tag, videoCandidate.tag];
            void (^pair)(NSURL *, NSString *) = ^(NSURL *movie, NSString *partialError) {
                if (self.finished) return;
                if (self.cancelled) { done(@"已取消", nil); return; }
                [self armWatchdog:300 stage:@"实况合成"];
                DKMediaMakeLivePhoto(image, movie, self.directory, ^(NSURL *photo, NSURL *paired, NSString *pairError) {
                    if (self.finished) return;
                    if (self.cancelled) { done(@"已取消", nil); return; }
                    if (pairError) { done(pairError, detail); return; }
                    [self armWatchdog:120 stage:@"写入相册"];
                    DKMediaLibrarySaveLivePhoto(photo, paired, ^(NSString *saveError) {
                        if (saveError) done(saveError, detail);
                        else done(partialError ? [NSString stringWithFormat:@"实况已保存，音乐未合并（%@）", partialError] : nil, detail);
                    });
                });
            };
            if (!item.music.count || DKMediaVideoAudioAudible(video)) { pair(video, nil); return; }
            [self mergeMusic:item intoVideo:video done:^(NSURL *merged, NSString *mergeError) {
                if ([mergeError isEqualToString:@"已取消"]) { done(@"已取消", nil); return; }
                pair(merged ?: video, merged ? nil : mergeError);
            }];
        }];
    }];
}

- (void)shareAudio:(DKMediaSaveItem *)item done:(void (^)(NSString *, NSString *))done {
    [self.downloader fetch:item.primary accept:nil maxBytes:DKMaxAudioBytes
                  validate:^NSString *(NSURL *file) { return DKAudioCheck(file); }
                completion:^(NSURL *file, DKMediaCandidate *candidate, NSString *url, NSString *error) {
        if (self.finished) return;
        if (self.cancelled) { done(@"已取消", nil); return; }
        if (error) { done(error, nil); return; }
        NSString *ext = file.pathExtension.lowercaseString;
        if (![@[@"m4a", @"mp3", @"aac", @"flac", @"wav", @"ogg"] containsObject:ext]) {
            ext = ([url containsString:@"audio_mp4"] || [url containsString:@".m4a"]) ? @"m4a" : @"mp3";
        }
        // UUID 文件名避免多首/重试时同名覆盖，move 结果必须检查。
        NSString *name = [[NSString stringWithFormat:@"music-%@", NSUUID.UUID.UUIDString] stringByAppendingPathExtension:ext];
        NSURL *named = [self.directory URLByAppendingPathComponent:name];
        NSError *moveError = nil;
        if (![NSFileManager.defaultManager moveItemAtURL:file toURL:named error:&moveError]) {
            done([NSString stringWithFormat:@"音乐文件写入失败：%@", moveError.localizedDescription ?: @"未知错误"], nil);
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.finished) return;
            if (self.cancelled) { done(@"已取消", nil); return; }
            [self.hud updateProgress:@"音乐已下载，请选择保存位置" fraction:1];
            [self armWatchdog:30 stage:@"弹出分享面板"];
            DKMediaShareFile(named, self.windowScene, ^{
                self.sharePresented = YES;
                [self disarmWatchdog]; // 用户在面板里的停留不算超时
            }, ^(BOOL completed, NSString *shareError) {
                self.sharePresented = NO;
                if (completed && !shareError) { done(nil, candidate.tag); return; }
                // 未保存：把文件保留到缓存并明确提示，不计成功。
                NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                    stringByAppendingPathComponent:@"DYKillerMediaSave"];
                [NSFileManager.defaultManager createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
                NSURL *kept = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:name]];
                NSError *keepError = nil;
                BOOL keptOK = [NSFileManager.defaultManager moveItemAtURL:named toURL:kept error:&keepError];
                NSString *message = keptOK
                    ? [NSString stringWithFormat:@"%@，文件已保留在缓存（%@）", shareError ?: @"未保存", name]
                    : [NSString stringWithFormat:@"%@，且保留文件失败：%@", shareError ?: @"未保存",
                       keepError.localizedDescription ?: @"未知错误"];
                done(message, keptOK ? kept.path : candidate.tag);
            });
        });
    }];
}

- (void)finish {
    if (self.finished) return;
    self.finished = YES;
    [self.watchdog invalidate];
    self.watchdog = nil;
    [self.timer invalidate];
    self.timer = nil;
    [self.downloader cancel];
    if (self.directory) [NSFileManager.defaultManager removeItemAtURL:self.directory error:nil];
    if (self.cancelled) {
        NSString *saved = self.saved ? [NSString stringWithFormat:@"已保存 %lu 项", (unsigned long)self.saved] : nil;
        [self.hud showResult:DKMediaHUDStateCancelled title:self.audioOnly ? @"已取消下载" : @"已取消保存" subtitle:saved];
    } else if (!self.failed) {
        [self.hud showResult:DKMediaHUDStateSuccess title:[self successTitle] subtitle:nil];
        if (self.saved && DKPrefBool(DKKeyMediaSaveHaptic)) {
            UINotificationFeedbackGenerator *haptic = [UINotificationFeedbackGenerator new];
            [haptic notificationOccurred:UINotificationFeedbackTypeSuccess];
        }
    } else if (self.saved) {
        DKBugLogRecord(@"媒体保存", [NSString stringWithFormat:@"部分失败（成功 %lu，失败 %lu）：%@",
            (unsigned long)self.saved, (unsigned long)self.failed, self.lastError ?: @"未知原因"]);
        NSString *title = [NSString stringWithFormat:@"已保存 %lu 项，失败 %lu 项", (unsigned long)self.saved, (unsigned long)self.failed];
        [self.hud showResult:DKMediaHUDStateFailure title:title subtitle:self.lastError];
    } else {
        DKBugLogRecord(@"媒体保存", [NSString stringWithFormat:@"%@失败：%@",
            self.audioOnly ? @"音乐下载" : @"保存", self.lastError ?: @"未知原因"]);
        [self.hud showResult:DKMediaHUDStateFailure title:self.audioOnly ? @"下载失败" : @"保存失败" subtitle:self.lastError ?: @"未知原因"];
    }
    if (gDKActiveTask == self) gDKActiveTask = nil;
}

@end

void DKMediaSaveRun(NSArray<DKMediaSaveItem *> *items, NSString *source, UIWindowScene *scene) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ DKMediaSaveRun(items, source, scene); });
        return;
    }
    if (gDKActiveTask) { [gDKActiveTask.hud nudge]; return; }
    if (!items.count) {
        DKMediaSaveNote([NSString stringWithFormat:@"[%@] 没有可保存的内容", source ?: @""]);
        DKMediaSaveHUD *hud = [[DKMediaSaveHUD alloc] initWithScene:DKMediaHUDSceneVideo windowScene:scene onCancel:nil];
        [hud showResult:DKMediaHUDStateFailure title:@"保存失败" subtitle:@"没有可保存的内容"];
        return;
    }
    DKMediaSaveTask *task = [DKMediaSaveTask new];
    task.items = items;
    task.source = source ?: @"";
    task.windowScene = scene ?: DKPromptSceneForResponder(nil);
    gDKActiveTask = task;
    [task start];
}
