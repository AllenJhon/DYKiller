// DKMediaLibrary.m — 相册写入、音频合成与系统分享面板。
#import "DKMediaLibrary.h"
#import "DKPrompt.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <math.h>

void DKMediaLibraryAuthorize(void (^done)(BOOL granted)) {
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) { done(YES); return; }
    if (status != PHAuthorizationStatusNotDetermined) { done(NO); return; }
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus result) {
        done(result == PHAuthorizationStatusAuthorized || result == PHAuthorizationStatusLimited);
    }];
}

static void DKPerform(void (^changes)(void), DKMediaLibraryDone done) {
    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:changes completionHandler:^(BOOL success, NSError *error) {
        done(success ? nil : (error.localizedDescription ?: @"写入相册失败"));
    }];
}

void DKMediaLibrarySaveVideo(NSURL *file, DKMediaLibraryDone done) {
    if (!file || ![NSFileManager.defaultManager fileExistsAtPath:file.path]) { done(@"视频文件不存在"); return; }
    DKPerform(^{
        [[PHAssetCreationRequest creationRequestForAsset] addResourceWithType:PHAssetResourceTypeVideo fileURL:file options:nil];
    }, done);
}

void DKMediaLibrarySavePhotoData(NSData *data, NSString *uti, DKMediaLibraryDone done) {
    if (!data.length) { done(@"图片数据为空"); return; }
    DKPerform(^{
        PHAssetResourceCreationOptions *options = [PHAssetResourceCreationOptions new];
        if (uti.length) options.uniformTypeIdentifier = uti;
        [[PHAssetCreationRequest creationRequestForAsset] addResourceWithType:PHAssetResourceTypePhoto data:data options:options];
    }, done);
}

void DKMediaLibrarySaveLivePhoto(NSURL *photo, NSURL *movie, DKMediaLibraryDone done) {
    if (!photo || !movie || ![NSFileManager.defaultManager fileExistsAtPath:photo.path]
        || ![NSFileManager.defaultManager fileExistsAtPath:movie.path]) { done(@"实况文件不存在"); return; }
    if (![PHAssetCreationRequest supportsAssetResourceTypes:@[@(PHAssetResourceTypePhoto), @(PHAssetResourceTypePairedVideo)]]) {
        done(@"系统不支持写入实况");
        return;
    }
    DKPerform(^{
        PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
        [request addResourceWithType:PHAssetResourceTypePhoto fileURL:photo options:nil];
        [request addResourceWithType:PHAssetResourceTypePairedVideo fileURL:movie options:nil];
    }, done);
}

static void DKExportComposition(AVMutableComposition *composition, NSURL *output, NSString *preset,
                                void (^done)(NSURL *result, NSString *error)) {
    [NSFileManager.defaultManager removeItemAtURL:output error:nil];
    AVAssetExportSession *session = [AVAssetExportSession exportSessionWithAsset:composition presetName:preset];
    if (!session) { done(nil, @"无法创建合成会话"); return; }
    session.outputURL = output;
    session.outputFileType = AVFileTypeQuickTimeMovie;
    session.shouldOptimizeForNetworkUse = NO;
    [session exportAsynchronouslyWithCompletionHandler:^{
        BOOL ok = session.status == AVAssetExportSessionStatusCompleted
            && [NSFileManager.defaultManager fileExistsAtPath:output.path];
        if (!ok) [NSFileManager.defaultManager removeItemAtURL:output error:nil];
        done(ok ? output : nil, ok ? nil : (session.error.localizedDescription ?: @"合成失败"));
    }];
}

void DKMediaComposeAudio(NSURL *video, NSURL *audio, NSURL *output, void (^done)(NSURL *result, NSString *error)) {
    AVURLAsset *videoAsset = [AVURLAsset URLAssetWithURL:video options:nil];
    AVURLAsset *audioAsset = [AVURLAsset URLAssetWithURL:audio options:nil];
    AVAssetTrack *videoTrack = [videoAsset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    AVAssetTrack *audioTrack = [audioAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!videoTrack || !audioTrack) { done(nil, @"缺少可合成的轨道"); return; }
    double videoSeconds = CMTimeGetSeconds(videoAsset.duration);
    double audioSeconds = CMTimeGetSeconds(audioAsset.duration);
    if (!isfinite(videoSeconds) || videoSeconds <= 0 || !isfinite(audioSeconds) || audioSeconds <= 0) {
        done(nil, @"视频或音乐时长无效");
        return;
    }
    AVMutableComposition *composition = [AVMutableComposition composition];
    AVMutableCompositionTrack *v = [composition addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    AVMutableCompositionTrack *a = [composition addMutableTrackWithMediaType:AVMediaTypeAudio preferredTrackID:kCMPersistentTrackID_Invalid];
    if (!v || !a) { done(nil, @"无法创建合成轨道"); return; }
    NSError *error = nil;
    if (![v insertTimeRange:CMTimeRangeMake(kCMTimeZero, videoAsset.duration) ofTrack:videoTrack atTime:kCMTimeZero error:&error]) {
        done(nil, error.localizedDescription ?: @"视频轨插入失败");
        return;
    }
    // 音乐短于视频时循环铺满，长于视频时截断。
    CMTime cursor = kCMTimeZero;
    for (NSUInteger i = 0; i < 200 && CMTimeCompare(cursor, videoAsset.duration) < 0; i++) {
        CMTime remaining = CMTimeSubtract(videoAsset.duration, cursor);
        CMTime piece = CMTimeMinimum(remaining, audioAsset.duration);
        if (CMTimeCompare(piece, kCMTimeZero) <= 0) break;
        if (![a insertTimeRange:CMTimeRangeMake(kCMTimeZero, piece) ofTrack:audioTrack atTime:cursor error:&error]) {
            done(nil, error.localizedDescription ?: @"音乐轨插入失败");
            return;
        }
        cursor = CMTimeAdd(cursor, piece);
    }
    if (CMTimeCompare(cursor, kCMTimeZero) <= 0) { done(nil, @"音乐轨为空"); return; }
    v.preferredTransform = videoTrack.preferredTransform;
    // MP3 等非 AAC 音频 passthrough 进 MOV 必然失败，直接转码；AAC 先 passthrough，失败再转码兜底。
    id description = audioTrack.formatDescriptions.firstObject;
    FourCharCode subtype = description ? CMFormatDescriptionGetMediaSubType((__bridge CMFormatDescriptionRef)description) : 0;
    BOOL aac = subtype == kAudioFormatMPEG4AAC || subtype == kAudioFormatMPEG4AAC_HE || subtype == kAudioFormatMPEG4AAC_HE_V2;
    NSArray<NSString *> *compatible = [AVAssetExportSession exportPresetsCompatibleWithAsset:composition];
    if (!aac || ![compatible containsObject:AVAssetExportPresetPassthrough]) {
        DKExportComposition(composition, output, AVAssetExportPresetHighestQuality, done);
        return;
    }
    DKExportComposition(composition, output, AVAssetExportPresetPassthrough, ^(NSURL *result, NSString *exportError) {
        if (result) { done(result, nil); return; }
        DKExportComposition(composition, output, AVAssetExportPresetHighestQuality, ^(NSURL *retry, NSString *retryError) {
            done(retry, retry ? nil : (retryError ?: exportError));
        });
    });
}

UIWindow *DKMediaForegroundWindow(void) {
    return DKPromptWindowForScene(nil);
}

static UIViewController *DKTopController(UIWindowScene *scene) {
    UIViewController *top = DKPromptWindowForScene(scene).rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    return top;
}

void DKMediaShareFile(NSURL *file, UIWindowScene *scene, dispatch_block_t presented,
                      void (^completion)(BOOL completed, NSString *error)) {
    void (^finish)(BOOL, NSString *) = ^(BOOL completed, NSString *error) {
        if (completion) completion(completed, error);
    };
    if (!file || ![NSFileManager.defaultManager fileExistsAtPath:file.path]) { finish(NO, @"音乐文件不存在"); return; }
    // 原场景消失或不在前台时不转移到其他窗口，也不谎报已保存。
    if (!scene || scene.activationState != UISceneActivationStateForegroundActive
        || ![UIApplication.sharedApplication.connectedScenes containsObject:scene]) {
        finish(NO, @"无法弹出分享面板");
        return;
    }
    UIViewController *top = DKTopController(scene);
    if (!top || top.isBeingDismissed) { finish(NO, @"无法弹出分享面板"); return; }
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
    __block BOOL finished = NO;
    share.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *error) {
        if (finished) return;
        finished = YES;
        if (error) finish(NO, error.localizedDescription ?: @"保存失败");
        else finish(completed, completed ? nil : @"未保存（已取消分享）");
    };
    share.popoverPresentationController.sourceView = top.view;
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1, 1);
    [top presentViewController:share animated:YES completion:^{ if (presented) presented(); }];
}
