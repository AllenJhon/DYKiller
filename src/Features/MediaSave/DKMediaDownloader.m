// DKMediaDownloader.m — 顺序下载与重试：https 白名单、重定向限制、字节上限、busy/generation 守卫。
#import "DKMediaDownloader.h"
#import "DKMediaFormat.h"

static const long long DKDefaultMaxBytes = 1024LL * 1024 * 1024;
static const NSUInteger DKMaxRedirects = 5;

// 仅 https、须有 host、拒绝内嵌凭据（user/password）。
static BOOL DKURLAllowed(NSURL *url) {
    return url && [url.scheme.lowercaseString isEqualToString:@"https"] && url.host.length
        && !url.user.length && !url.password.length;
}

@interface DKFetchState : NSObject
@property (nonatomic, copy) NSArray<DKMediaCandidate *> *candidates;
@property (nonatomic, copy) NSString *accept;
@property (nonatomic, assign) long long maxBytes;
@property (nonatomic, copy) DKMediaValidator validate;
@property (nonatomic, copy) DKMediaFetchCompletion completion;
@property (nonatomic, assign) NSUInteger generation, candidateIndex, urlIndex, redirects;
@property (nonatomic, copy) NSString *lastError;
@property (nonatomic, strong) NSURLSessionDownloadTask *task;
@property (nonatomic, strong) NSURL *destination, *downloaded;
@property (nonatomic, copy) NSString *failure; // 重定向拒绝 / 超上限等先行记录的失败原因
@property (nonatomic, assign) BOOL finished;
@end
@implementation DKFetchState
@end

@interface DKMediaDownloader () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) NSURLSession *session;
@property (atomic, strong) NSURLSessionTask *task;
@property (atomic, assign) BOOL cancelled;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) DKFetchState *state;
@property (nonatomic, assign) NSUInteger generation;
@end

@implementation DKMediaDownloader

- (instancetype)initWithDirectory:(NSURL *)directory {
    if ((self = [super init])) {
        _directory = directory;
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.timeoutIntervalForRequest = 30;
        config.timeoutIntervalForResource = 300;
        config.HTTPMaximumConnectionsPerHost = 4;
        NSOperationQueue *delegateQueue = [NSOperationQueue new];
        delegateQueue.maxConcurrentOperationCount = 1;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:delegateQueue];
        _queue = dispatch_queue_create("com.dykiller.mediasave.download", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (double)fraction {
    NSURLSessionTask *task = self.task;
    if (!task || task.countOfBytesExpectedToReceive <= 0) return 0;
    return MIN(1.0, (double)task.countOfBytesReceived / (double)task.countOfBytesExpectedToReceive);
}

- (void)cancel {
    self.cancelled = YES;
    DKFetchState *state = self.state;
    [self.task cancel];
    [self.session invalidateAndCancel];
    // generation 失效后旧回调全部忽略，completion 由这里幂等补发一次。
    if (state && !state.finished) {
        dispatch_async(self.queue, ^{ [self finishState:state file:nil candidate:nil url:nil error:@"已取消"]; });
    }
}

- (void)fetch:(NSArray<DKMediaCandidate *> *)candidates accept:(NSString *)accept
     maxBytes:(long long)maxBytes validate:(DKMediaValidator)validate completion:(DKMediaFetchCompletion)completion {
    dispatch_async(self.queue, ^{
        if (self.cancelled) { completion(nil, nil, nil, @"已取消"); return; }
        if (self.state && !self.state.finished) { completion(nil, nil, nil, @"已有下载进行中"); return; }
        DKFetchState *state = [DKFetchState new];
        state.candidates = candidates ?: @[];
        state.accept = accept;
        state.maxBytes = maxBytes > 0 ? maxBytes : DKDefaultMaxBytes;
        state.validate = validate;
        state.completion = completion;
        state.generation = ++self.generation;
        self.state = state;
        self.task = nil;
        [self attempt:state];
    });
}

// 幂等收尾：清 busy 后再回调，回调里可立即发起下一次 fetch。
- (void)finishState:(DKFetchState *)state file:(NSURL *)file candidate:(DKMediaCandidate *)candidate
                url:(NSString *)url error:(NSString *)error {
    if (state.finished) return;
    state.finished = YES;
    if (self.state == state) self.state = nil;
    if (self.task == state.task) self.task = nil;
    DKMediaFetchCompletion completion = state.completion;
    state.completion = nil;
    if (completion) completion(file, candidate, url, error);
}

- (BOOL)stateLive:(DKFetchState *)state {
    return state && !state.finished && self.state == state && state.generation == self.generation;
}

- (void)attempt:(DKFetchState *)state {
    if (![self stateLive:state]) return;
    if (self.cancelled) { [self finishState:state file:nil candidate:nil url:nil error:@"已取消"]; return; }
    if (state.candidateIndex >= state.candidates.count) {
        [self finishState:state file:nil candidate:nil url:nil error:state.lastError ?: @"没有可用地址"];
        return;
    }
    DKMediaCandidate *candidate = state.candidates[state.candidateIndex];
    if (state.urlIndex >= candidate.urls.count) {
        state.candidateIndex++;
        state.urlIndex = 0;
        [self attempt:state];
        return;
    }
    NSString *urlString = candidate.urls[state.urlIndex];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!DKURLAllowed(url)) {
        state.lastError = @"地址不是安全的 https 链接";
        state.urlIndex++;
        [self attempt:state];
        return;
    }
    NSError *dirError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:self.directory withIntermediateDirectories:YES attributes:nil error:&dirError]) {
        [self finishState:state file:nil candidate:nil url:nil
                    error:[NSString stringWithFormat:@"无法创建临时目录：%@", dirError.localizedDescription ?: @"未知错误"]];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    if (state.accept.length) [request setValue:state.accept forHTTPHeaderField:@"Accept"];
    state.redirects = 0;
    state.failure = nil;
    state.downloaded = nil;
    state.destination = [self.directory URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
    NSURLSessionDownloadTask *task = [self.session downloadTaskWithRequest:request];
    state.task = task;
    self.task = task;
    [task resume];
}

- (void)nextURL:(DKFetchState *)state reason:(NSString *)reason {
    if (state.downloaded) [NSFileManager.defaultManager removeItemAtURL:state.downloaded error:nil];
    if (state.destination) [NSFileManager.defaultManager removeItemAtURL:state.destination error:nil];
    state.downloaded = nil;
    state.lastError = reason;
    state.urlIndex++;
    [self attempt:state];
}

#pragma mark - NSURLSessionDownloadDelegate（串行 delegate 队列）

- (DKFetchState *)stateForTask:(NSURLSessionTask *)task {
    DKFetchState *state = self.state;
    return [self stateLive:state] && state.task == task ? state : nil;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    DKFetchState *state = [self stateForTask:task];
    if (!state) { completionHandler(nil); return; }
    // 拒绝降级到 http、内嵌凭据与超量重定向；初始地址已是 https，此即防降级。
    if (++state.redirects > DKMaxRedirects || !DKURLAllowed(request.URL)) {
        state.failure = state.redirects > DKMaxRedirects ? @"重定向次数过多" : @"重定向地址不安全";
        completionHandler(nil);
        return;
    }
    completionHandler(request);
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
    didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    DKFetchState *state = [self stateForTask:downloadTask];
    if (!state || state.failure) return;
    if (totalBytesWritten > state.maxBytes || totalBytesExpectedToWrite > state.maxBytes) {
        state.failure = [NSString stringWithFormat:@"文件超过大小上限（%lld MB）", state.maxBytes / 1024 / 1024];
        [downloadTask cancel];
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask
    didFinishDownloadingToURL:(NSURL *)location {
    DKFetchState *state = [self stateForTask:downloadTask];
    if (!state || self.cancelled) return; // 临时文件由系统回收
    NSInteger status = [downloadTask.response isKindOfClass:NSHTTPURLResponse.class]
        ? ((NSHTTPURLResponse *)downloadTask.response).statusCode : 0;
    if (state.failure) return;
    if (status < 200 || status >= 300) { state.failure = [NSString stringWithFormat:@"HTTP %ld", (long)status]; return; }
    NSError *moveError = nil;
    if ([NSFileManager.defaultManager moveItemAtURL:location toURL:state.destination error:&moveError]) {
        state.downloaded = state.destination;
    } else {
        state.failure = [NSString stringWithFormat:@"无法写入临时文件：%@", moveError.localizedDescription ?: @"未知错误"];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    dispatch_async(self.queue, ^{
        DKFetchState *state = [self stateForTask:task];
        if (!state) return; // 已取消 / 失效 session 的旧回调
        if (self.cancelled) { [self finishState:state file:nil candidate:nil url:nil error:@"已取消"]; return; }
        NSString *reason = state.failure;
        NSURL *file = state.downloaded;
        if (!reason && error) reason = error.localizedDescription ?: @"下载失败";
        if (!reason && !file) reason = @"下载失败";
        if (!reason) {
            NSNumber *size = nil;
            NSError *sizeError = nil;
            [file getResourceValue:&size forKey:NSURLFileSizeKey error:&sizeError];
            if (sizeError || !size) reason = [NSString stringWithFormat:@"无法读取下载文件：%@", sizeError.localizedDescription ?: @"未知错误"];
            else if (size.longLongValue <= 0) reason = @"文件为空";
            else if (size.longLongValue > state.maxBytes) reason = @"文件超过大小上限";
            else {
                // 文件名补上按文件头判定的扩展名，AVFoundation 与相册才能识别容器。
                NSString *extension = DKMediaFileExtension(file);
                if (extension) {
                    NSURL *named = [file URLByAppendingPathExtension:extension];
                    NSError *renameError = nil;
                    if ([NSFileManager.defaultManager moveItemAtURL:file toURL:named error:&renameError]) {
                        file = named;
                        state.downloaded = named;
                    } else {
                        reason = [NSString stringWithFormat:@"无法写入临时文件：%@", renameError.localizedDescription ?: @"未知错误"];
                    }
                }
            }
            if (!reason && state.validate) {
                @try { reason = state.validate(file); }
                @catch (NSException *exception) { reason = [NSString stringWithFormat:@"文件校验异常：%@", exception.reason ?: exception.name]; }
            }
        }
        if (reason) { [self nextURL:state reason:reason]; return; }
        DKMediaCandidate *candidate = state.candidates[state.candidateIndex];
        [self finishState:state file:file candidate:candidate url:candidate.urls[state.urlIndex] error:nil];
    });
}

@end
