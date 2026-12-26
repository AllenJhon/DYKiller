// DKBugLog.m — Bug 记录实现：环形上限落盘、脱敏、节流弹窗、异常链式捕获。
#import "DKBugLog.h"
#import "DKKeys.h"
#import "DKPrompt.h"
#import <UIKit/UIKit.h>
#import <stdatomic.h>

static const NSUInteger kDKBugLogMaxEntries = 200;
static const NSUInteger kDKBugLogMaxMessage = 1000;
static const NSUInteger kDKBugLogMaxStack = 2000;
static const NSTimeInterval kDKBugLogSameThrottle = 60;   // 同 module+message 弹窗间隔
static const NSTimeInterval kDKBugLogGlobalThrottle = 20; // 任意 bug 弹窗最小间隔

static dispatch_queue_t DKQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("com.dykiller.buglog", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

static NSString *DKFilePath(void) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [support stringByAppendingPathComponent:@"DYKiller"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    return [dir stringByAppendingPathComponent:@"buglog.json"];
}

// 脱敏：URL 只留 scheme+host；键值类凭据、长串、邮箱、手机号打码。
static NSString *DKSanitize(NSString *text) {
    if (![text isKindOfClass:NSString.class] || !text.length) return @"";
    @try {
        NSMutableString *s = [text mutableCopy];
        NSArray<NSArray<NSString *> *> *rules = @[
            @[ @"(https?://[^/\\s?#]+)[^\\s]*", @"$1/…" ],
            @[ @"(?i)(token|cookie|password|passwd|secret|auth|session|api[_-]?key|access[_-]?key|uid|user[_-]?id|device[_-]?id|openid|unionid)\\s*[:=]\\s*[^\\s,;\"']+", @"$1=***" ],
            @[ @"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}", @"***@***" ],
            @[ @"(?<!\\d)1[3-9]\\d{9}(?!\\d)", @"1**********" ],
            @[ @"[A-Fa-f0-9]{32,}", @"***" ],
            @[ @"[A-Za-z0-9+/=_-]{48,}", @"***" ],
        ];
        for (NSArray<NSString *> *rule in rules) {
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:rule[0] options:0 error:NULL];
            [re replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:rule[1]];
        }
        return s;
    } @catch (__unused NSException *e) {
        return @"(脱敏失败，内容已省略)";
    }
}

static NSString *DKTrim(NSString *text, NSUInteger max) {
    NSString *s = DKSanitize(text ?: @"");
    return s.length > max ? [[s substringToIndex:max] stringByAppendingString:@"…"] : s;
}

static NSMutableArray<NSDictionary *> *DKLoad(void) {
    @try {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:DKFilePath() error:NULL];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 1024 * 1024) return [NSMutableArray array];
        NSData *data = [NSData dataWithContentsOfFile:DKFilePath()];
        if (!data.length) return [NSMutableArray array];
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([obj isKindOfClass:NSArray.class]) return [obj mutableCopy];
    } @catch (__unused NSException *e) {}
    return [NSMutableArray array];
}

static void DKSave(NSArray<NSDictionary *> *entries) {
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:entries options:0 error:NULL];
        if (data) [data writeToFile:DKFilePath() options:NSDataWritingAtomic error:NULL];
    } @catch (__unused NSException *e) {}
}

static NSString *DKStackSummary(void) {
    @try {
        NSArray<NSString *> *symbols = NSThread.callStackSymbols;
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *line in symbols) {
            if ([line containsString:@"DKBugLog"]) continue;
            [lines addObject:line];
            if (lines.count >= 12) break;
        }
        return DKTrim([lines componentsJoinedByString:@"\n"], kDKBugLogMaxStack);
    } @catch (__unused NSException *e) { return @""; }
}

static void DKAppend(NSString *module, NSString *message, NSString *stack, BOOL synchronous) {
    dispatch_block_t work = ^{
        @try {
            NSMutableArray<NSDictionary *> *entries = DKLoad();
            NSDateFormatter *fmt = [NSDateFormatter new];
            fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            [entries addObject:@{
                @"time": [fmt stringFromDate:NSDate.date],
                @"module": DKTrim(module ?: @"未知", 60),
                @"message": DKTrim(message ?: @"", kDKBugLogMaxMessage),
                @"stack": stack ?: @"",
            }];
            while (entries.count > kDKBugLogMaxEntries) [entries removeObjectAtIndex:0];
            DKSave(entries);
        } @catch (__unused NSException *e) {}
    };
    if (synchronous) { // 异常上下文绝不无限等：超时放弃，优先让原 handler 跑
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(DKQueue(), ^{ work(); dispatch_semaphore_signal(sem); });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)));
    }
    else dispatch_async(DKQueue(), work);
}

static void DKPromptBug(NSString *module, NSString *message) {
    static NSMutableDictionary<NSString *, NSDate *> *lastByKey;
    static NSDate *lastAny;
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (!lastByKey) lastByKey = [NSMutableDictionary dictionary];
            NSDate *now = NSDate.date;
            NSString *key = [NSString stringWithFormat:@"%@|%@", module ?: @"", message ?: @""];
            if (lastAny && [now timeIntervalSinceDate:lastAny] < kDKBugLogGlobalThrottle) return;
            NSDate *last = lastByKey[key];
            if (last && [now timeIntervalSinceDate:last] < kDKBugLogSameThrottle) return;
            lastAny = now;
            lastByKey[key] = now;
            if (lastByKey.count > 50) [lastByKey removeAllObjects], lastByKey[key] = now;
            DKPromptContent *content = [DKPromptContent new];
            content.tone = DKPromptToneFailure;
            content.title = @"已记录 bug";
            content.subtitle = DKTrim([NSString stringWithFormat:@"%@：%@", module ?: @"", message ?: @""], 120);
            content.actions = @[ [DKPromptAction actionWithIdentifier:@"copy_bug_log" title:@"复制日志" handler:^{
                @try { UIPasteboard.generalPasteboard.string = DKBugLogExportText(); }
                @catch (__unused NSException *e) {}
            }] ];
            DKPromptPostResult(content, nil, @"bug_log");
        } @catch (__unused NSException *e) {}
    });
}

void DKBugLogRecordQuiet(NSString *module, NSString *message) {
    @try { DKAppend(module, message, DKStackSummary(), NO); } @catch (__unused NSException *e) {}
}

void DKBugLogRecord(NSString *module, NSString *message) {
    DKBugLogRecordQuiet(module, message);
    DKPromptBug(module, message);
}

void DKBugLogRecordError(NSString *module, NSError *error, NSString *context, BOOL prompt) {
    @try {
        NSString *message = error
            ? [NSString stringWithFormat:@"%@ %@ (%@ %ld)", context ?: @"", error.localizedDescription ?: @"",
               error.domain ?: @"", (long)error.code]
            : (context ?: @"未知错误");
        if (prompt) DKBugLogRecord(module, message);
        else DKBugLogRecordQuiet(module, message);
    } @catch (__unused NSException *e) {}
}

static NSUncaughtExceptionHandler *gDKPreviousHandler;

static _Atomic int gDKInExceptionHandler;
static void DKExceptionHandler(NSException *exception) {
    if (atomic_exchange(&gDKInExceptionHandler, 1)) { if (gDKPreviousHandler) gDKPreviousHandler(exception); return; }
    @try {
        NSString *stack = DKTrim([exception.callStackSymbols componentsJoinedByString:@"\n"] ?: @"", kDKBugLogMaxStack);
        DKAppend(@"未捕获异常",
                 [NSString stringWithFormat:@"%@：%@", exception.name ?: @"", exception.reason ?: @""],
                 stack, YES);
    } @catch (__unused NSException *e) {}
    if (gDKPreviousHandler) gDKPreviousHandler(exception);
}

void DKBugLogInstallExceptionHandler(void) {
    // 延后到 didFinishLaunching 后安装：ctor 期装会被抖音崩溃上报覆盖，
    // 且避免在 dyld 初始化期与宿主 handler 竞争。链在宿主 handler 之上。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void (^install)(void) = ^{
            @try {
                NSUncaughtExceptionHandler *cur = NSGetUncaughtExceptionHandler();
                if (cur == DKExceptionHandler) return;
                gDKPreviousHandler = cur;
                if (gDKPreviousHandler != DKExceptionHandler)
                    NSSetUncaughtExceptionHandler(DKExceptionHandler);
            } @catch (__unused NSException *e) {}
        };
        __block id token = nil;
        token = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil
            queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
                install();
                if (token) [NSNotificationCenter.defaultCenter removeObserver:token];
            }];
        // 若通知已发过（迟到注入），5 秒后兜底安装
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), install);
    });
}

NSUInteger DKBugLogCount(void) {
    __block NSUInteger count = 0;
    @try { dispatch_sync(DKQueue(), ^{ count = DKLoad().count; }); }
    @catch (__unused NSException *e) {}
    return count;
}

NSString *DKBugLogExportText(void) {
    __block NSString *text = @"暂无 bug 记录";
    @try {
        dispatch_sync(DKQueue(), ^{
            NSArray<NSDictionary *> *entries = DKLoad();
            if (!entries.count) return;
            id app = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            NSMutableString *out = [NSMutableString stringWithFormat:
                @"DYKiller bug 记录（%lu 条）\n插件 %@ / iOS %@ / 抖音 %@\n",
                (unsigned long)entries.count, DK_VERSION,
                UIDevice.currentDevice.systemVersion ?: @"?",
                [app isKindOfClass:NSString.class] ? app : @"?"];
            for (NSDictionary *e in entries) {
                [out appendFormat:@"\n[%@] %@\n%@\n", e[@"time"] ?: @"", e[@"module"] ?: @"", e[@"message"] ?: @""];
                NSString *stack = e[@"stack"];
                if ([stack isKindOfClass:NSString.class] && stack.length) [out appendFormat:@"%@\n", stack];
            }
            text = out;
        });
    } @catch (__unused NSException *e) {}
    return text;
}

void DKBugLogClear(void) {
    @try {
        dispatch_sync(DKQueue(), ^{
            [NSFileManager.defaultManager removeItemAtPath:DKFilePath() error:NULL];
        });
    } @catch (__unused NSException *e) {}
}
