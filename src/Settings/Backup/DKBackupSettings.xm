// DKBackupSettings.xm — 备份工具设置页：导出、恢复、撤销与恢复默认。

#import "DKBackupDetailPage.h"
#import "DKBackupEntries.h"
#import "DKBackupStore.h"
#import "DKSettingsInternal.h"
#import "DKGlassGuard.h"
#import "DKKeys.h"
#import "DKBugLog.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

static char kDKPickerRelayKey;

// 备份四项动作互斥：导出/读入的后台工作、恢复摘要待确认、提交进行中都不响应其他动作，
// 避免后台导出读到恢复前后的混合状态，或撤销与恢复互相覆盖快照。
static BOOL gDKBackupBusy = NO;

#pragma mark - 存储

static NSString *DKBackupDirectory(void) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [[support stringByAppendingPathComponent:@"DYKiller"] stringByAppendingPathComponent:@"Backups"];
}

static NSString *DKExportDirectory(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:@"DYKillerBackup"];
}

static NSDictionary<NSString *, NSString *> *DKBackupSource(void) {
    id app = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return @{
        @"plugin": DK_VERSION,
        @"app": [app isKindOfClass:NSString.class] ? app : @"",
        @"system": UIDevice.currentDevice.systemVersion ?: @"",
    };
}

static DKBackupStore *DKMakeStore(void) {
    return [[DKBackupStore alloc] initWithDirectory:DKBackupDirectory() store:NSUserDefaults.standardUserDefaults
                                             source:DKBackupSource() glassAvailable:DKGlassOSAvailable()];
}

// 选择器交来的副本在本 App 的临时目录里，读完即删；不在临时目录的文件一律不动。
static void DKRemoveTemporaryCopy(NSURL *url) {
    NSString *path = url.URLByResolvingSymlinksInPath.path;
    NSString *temporary = [NSURL fileURLWithPath:NSTemporaryDirectory()].URLByResolvingSymlinksInPath.path;
    if (path.length && temporary.length && [path hasPrefix:[temporary stringByAppendingString:@"/"]]) {
        [NSFileManager.defaultManager removeItemAtURL:url error:NULL];
    }
}

#pragma mark - 文案

static NSString *DKShortTime(NSDate *date) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"MM-dd HH:mm";
    return [formatter stringFromDate:date];
}

static NSString *DKExportDetail(void) {
    id date = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyBackupLastExportDate];
    return [date isKindOfClass:NSDate.class] ? [@"上次 " stringByAppendingString:DKShortTime(date)] : @"";
}

static NSString *DKUndoDetail(NSDate *snapshot) {
    return snapshot ? DKShortTime(snapshot) : @"";
}

static NSString *DKImagesText(DKBackupPlan *plan) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (plan.replacedImages) [parts addObject:[NSString stringWithFormat:@"替换 %lu 张", (unsigned long)plan.replacedImages]];
    if (plan.clearedImages) [parts addObject:[NSString stringWithFormat:@"清除 %lu 张", (unsigned long)plan.clearedImages]];
    return parts.count ? [@"自定义图片：" stringByAppendingString:[parts componentsJoinedByString:@"、"]] : nil;
}

static NSString *DKSourceLines(DKBackupDocument *document) {
    NSString *text = [@"来自 " stringByAppendingString:DKBackupSourceText(document)];
    if (!document.createdAt) return text;
    return [NSString stringWithFormat:@"%@\n备份时间 %@", text, DKBackupTimeText(document.createdAt)];
}

#pragma mark - 弹窗

static void DKShowAlert(UIViewController *presenter, NSString *title, NSString *message) {
    if (!presenter) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static void DKShowConfirmCancellable(UIViewController *presenter, NSString *title, NSString *message, NSString *confirm,
                                     BOOL destructive, dispatch_block_t handler, dispatch_block_t onCancel);

// 确认后的动作退一拍执行：接下来的弹窗不能压在这个弹窗的消失动画上。
static void DKShowConfirmCancellable(UIViewController *presenter, NSString *title, NSString *message, NSString *confirm,
                                     BOOL destructive, dispatch_block_t handler, dispatch_block_t onCancel) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel
                                            handler:^(__unused UIAlertAction *action) { if (onCancel) onCancel(); }]];
    UIAlertActionStyle style = destructive ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault;
    [alert addAction:[UIAlertAction actionWithTitle:confirm style:style handler:^(__unused UIAlertAction *action) {
        dispatch_async(dispatch_get_main_queue(), handler);
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

#pragma mark - 文件选择器

@interface DKBackupPickerRelay : NSObject <UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate>
@property (nonatomic, copy) void (^onFinish)(NSArray<NSURL *> *urls);   // 取消时 urls 为空
@end

@implementation DKBackupPickerRelay {
    BOOL _finished;
}

- (void)finishWithURLs:(NSArray<NSURL *> *)urls {
    if (_finished) return;
    _finished = YES;
    if (self.onFinish) self.onFinish(urls ?: @[]);
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    [self finishWithURLs:urls];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    [self finishWithURLs:nil];
}

- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController {
    [self finishWithURLs:nil];
}

@end

static void DKPresentPicker(UIViewController *presenter, UIDocumentPickerViewController *picker,
                            void (^onFinish)(NSArray<NSURL *> *urls)) {
    DKBackupPickerRelay *relay = [[DKBackupPickerRelay alloc] init];
    relay.onFinish = onFinish;
    picker.delegate = relay;
    picker.presentationController.delegate = relay;
    // delegate 是弱引用，relay 跟着 picker 一起活着。
    objc_setAssociatedObject(picker, &kDKPickerRelayKey, relay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [presenter presentViewController:picker animated:YES completion:nil];
}

#pragma mark - 备份页的行

static void DKRefreshRows(void) {
    UIViewController *page = DKSettingsCurrentPage();
    DKSettingsFindItem(page, DKKeyBackupExport).detail = DKExportDetail();
    AWESettingItemModel *undo = DKSettingsFindItem(page, DKKeyBackupUndo);
    if (undo) {
        NSDate *snapshot = [DKMakeStore() snapshotDate];
        undo.detail = DKUndoDetail(snapshot);
        DKSettingsSetItemEnabled(undo, snapshot != nil);
    }
    DKSettingsReloadCurrentPage();
}

#pragma mark - 提交与结果

static NSString *DKModeName(DKBackupMode mode) {
    switch (mode) {
        case DKBackupModeRestore: return @"restore";
        case DKBackupModeUndo: return @"undo";
        case DKBackupModeReset: return @"reset";
    }
    return @"";
}

static void DKShowResult(UIViewController *presenter, DKBackupMode mode, DKBackupPlan *plan) {
    NSUInteger count = plan.visibleChanges.count;
    if (plan.changes.count == 0 && plan.unwrittenTitles.count == 0 && plan.skips.count == 0) {
        NSString *title = mode == DKBackupModeRestore ? @"备份与当前设置一致"
                        : mode == DKBackupModeUndo ? @"当前设置与快照一致" : @"当前已是默认设置";
        DKShowAlert(presenter, title, nil);
        return;
    }

    NSString *title = plan.partialFailure ? @"部分完成"
                    : mode == DKBackupModeRestore ? @"已恢复备份"
                    : mode == DKBackupModeUndo ? @"已撤销上次恢复" : @"已恢复默认设置";
    NSMutableString *message = [NSMutableString string];
    if (count > 0) {
        [message appendFormat:@"已修改 %lu 项。建议彻底退出并重新打开抖音，让所有设置完整生效", (unsigned long)count];
        if (plan.restartTitles.count) {
            [message appendFormat:@"；「%@」需重启后才会生效。", [plan.restartTitles componentsJoinedByString:@"」「"]];
        } else {
            [message appendString:@"。"];
        }
    } else if (plan.changes.count > 0) {
        [message appendFormat:@"已写入 %lu 项存值，显示无变化。", (unsigned long)plan.changes.count];
    }
    if (plan.skips.count) {
        NSMutableArray<NSString *> *titles = [NSMutableArray array];
        for (DKBackupSkip *skip in plan.skips) [titles addObject:skip.title];
        [message appendFormat:@"\n跳过 %lu 项：「%@」。", (unsigned long)plan.skips.count,
         [titles componentsJoinedByString:@"」「"]];
    }
    if (plan.unwrittenTitles.count) {
        [message appendFormat:@"\n「%@」未能写入。", [plan.unwrittenTitles componentsJoinedByString:@"」「"]];
    }
    if (plan.partialFailure) {
        [message appendString:@"\n部分写入失败且未能完全回滚，撤销快照已保留，可用「撤销上次恢复」回到操作前状态。"];
    } else if (mode == DKBackupModeUndo && (plan.skips.count || plan.unwrittenTitles.count)) {
        [message appendString:@"\n有跳过或未能写入的项，快照已保留，可再次撤销。"];
    }
    DKShowAlert(presenter, title, message.length ? message : nil);
}

static void DKCommit(DKBackupDocument *document, DKBackupMode mode) {
    if (gDKBackupBusy) {
        DKShowAlert(DKSettingsCurrentPage(), @"正在处理", @"已有备份操作进行中，请稍后再试。");
        return;
    }
    gDKBackupBusy = YES;
    NSError *error = nil;
    DKBackupPlan *plan = [DKMakeStore() commitDocument:document entries:DKBackupCollectEntries() mode:mode error:&error];
    DKRefreshRows();
    UIViewController *presenter = DKSettingsCurrentPage();
    if (!plan) {
        gDKBackupBusy = NO;
        DKBackupRecordOperation(DKModeName(mode), error.localizedDescription);
        DKBugLogRecordError(@"备份工具", error, DKModeName(mode), NO);
        NSString *title = mode == DKBackupModeRestore ? @"恢复失败" : mode == DKBackupModeUndo ? @"撤销失败" : @"重置失败";
        DKShowAlert(presenter, title, error.localizedDescription);
        return;
    }
    DKBackupRecordOperation(DKModeName(mode), [NSString stringWithFormat:@"修改 %lu 项，跳过 %lu 项，未写入 %lu 项",
        (unsigned long)plan.visibleChanges.count, (unsigned long)plan.skips.count, (unsigned long)plan.unwrittenTitles.count]);
    gDKBackupBusy = NO;
    DKShowResult(presenter, mode, plan);
}

// 明细页确认：先回到备份页，转场结束后再提交，结果提示与行刷新都落在备份页上。
static void DKCommitFromDetail(DKBackupDocument *document) {
    UINavigationController *navigation = DKSettingsCurrentPage().navigationController;
    [navigation popViewControllerAnimated:YES];
    id<UIViewControllerTransitionCoordinator> coordinator = navigation.transitionCoordinator;
    if (!coordinator) {
        DKCommit(document, DKBackupModeRestore);
        return;
    }
    [coordinator animateAlongsideTransition:nil completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> context) {
        DKCommit(document, DKBackupModeRestore);
    }];
}

#pragma mark - 四个动作

static void DKExport(UIViewController *presenter) {
    if (gDKBackupBusy) return;
    gDKBackupBusy = YES;
    NSArray<DKBackupEntry *> *entries = DKBackupCollectEntries();
    NSDictionary<NSString *, NSString *> *source = DKBackupSource();
    BOOL glassAvailable = DKGlassOSAvailable();
    NSDate *now = NSDate.date;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSString *path = nil;
        NSData *data = DKBackupEncode(entries, NSUserDefaults.standardUserDefaults, source, now, glassAvailable, &error);
        if (data) {
            NSFileManager *fm = NSFileManager.defaultManager;
            [fm removeItemAtPath:DKExportDirectory() error:NULL];
            NSString *directory = [DKExportDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            path = [directory stringByAppendingPathComponent:DKBackupFileName(now)];
            if (![fm createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL]
                || ![data writeToFile:path options:NSDataWritingAtomic error:NULL]) {
                path = nil;
                error = DKBackupMakeError(DKBackupErrorWriteFailed, @"无法写入临时文件");
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (!path) {
                gDKBackupBusy = NO;
                DKBackupRecordOperation(@"export", error.localizedDescription);
                DKBugLogRecordError(@"备份工具", error, @"导出备份", NO);
                DKShowAlert(presenter, @"备份失败", error.localizedDescription);
                return;
            }
            UIDocumentPickerViewController *picker =
                [[UIDocumentPickerViewController alloc] initForExportingURLs:@[ [NSURL fileURLWithPath:path] ] asCopy:YES];
            DKPresentPicker(presenter, picker, ^(NSArray<NSURL *> *urls) {
                [NSFileManager.defaultManager removeItemAtPath:DKExportDirectory() error:NULL];
                gDKBackupBusy = NO;
                if (!urls.count) return;
                [NSUserDefaults.standardUserDefaults setObject:NSDate.date forKey:DKKeyBackupLastExportDate];
                DKBackupRecordOperation(@"export", urls.firstObject.lastPathComponent);
                DKRefreshRows();
            });
        });
    });
}

static void DKPresentSummary(UIViewController *presenter, DKBackupDocument *document, DKBackupPlan *plan) {
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithObject:DKSourceLines(document)];
    NSUInteger changes = plan.visibleChanges.count, skips = plan.skips.count;
    // 只有存值不同、显示相同（如扩展范围数值）也算可恢复，不能误判一致。
    BOOL hasChanges = plan.changes.count > 0;
    if (hasChanges) {
        [lines addObject:@""];
        if (changes > 0) {
            [lines addObject:skips ? [NSString stringWithFormat:@"将修改 %lu 项，跳过 %lu 项", (unsigned long)changes, (unsigned long)skips]
                                   : [NSString stringWithFormat:@"将修改 %lu 项", (unsigned long)changes]];
        } else {
            [lines addObject:[NSString stringWithFormat:@"将写入 %lu 项存值，显示无变化%@",
                              (unsigned long)plan.changes.count,
                              skips ? [NSString stringWithFormat:@"，跳过 %lu 项", (unsigned long)skips] : @""]];
        }
        NSString *images = DKImagesText(plan);
        if (images) [lines addObject:images];
        [lines addObject:@"恢复前会自动保存当前配置快照，可以撤销。"];
    } else if (skips) {
        [lines addObject:[NSString stringWithFormat:@"\n跳过 %lu 项", (unsigned long)skips]];
    }

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:hasChanges ? @"恢复备份配置？" : @"备份与当前设置一致"
                                                                   message:[lines componentsJoinedByString:@"\n"]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    if (hasChanges) {
        [alert addAction:[UIAlertAction actionWithTitle:@"恢复" style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            // 摘要待确认期间互斥一直保持，确认时先释放再提交（提交内部重新占用）。
            gDKBackupBusy = NO;
            dispatch_async(dispatch_get_main_queue(), ^{ DKCommit(document, DKBackupModeRestore); });
        }]];
    }
    if (hasChanges || skips) {
        [alert addAction:[UIAlertAction actionWithTitle:@"查看明细" style:UIAlertActionStyleDefault
                                                handler:^(__unused UIAlertAction *action) {
            // 明细页返回即放弃本次恢复，互斥在此释放；明细里确认时提交内部重新占用。
            gDKBackupBusy = NO;
            dispatch_block_t confirm = nil;
            if (hasChanges) confirm = ^{ DKCommitFromDetail(document); };
            DKBackupShowDetail(presenter, document, plan, confirm);
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:hasChanges ? @"取消" : @"好" style:UIAlertActionStyleCancel
                                            handler:^(__unused UIAlertAction *action) { gDKBackupBusy = NO; }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

static void DKRestore(UIViewController *presenter) {
    if (gDKBackupBusy) return;
    gDKBackupBusy = YES;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeData ] asCopy:YES];
    picker.allowsMultipleSelection = NO;
    DKPresentPicker(presenter, picker, ^(NSArray<NSURL *> *urls) {
        NSURL *url = urls.firstObject;
        if (!url) {
            gDKBackupBusy = NO;
            return;
        }
        // 读文件与解析在后台；算计划会调各项的文案 block，回主线程再算。
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSError *error = nil;
            NSData *data = DKBackupReadFile(url.path, &error);
            DKRemoveTemporaryCopy(url);
            DKBackupDocument *document = data ? DKBackupDecode(data, &error) : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!document) {
                    gDKBackupBusy = NO;
                    DKBackupRecordOperation(@"read", error.localizedDescription);
                    DKShowAlert(presenter, @"无法恢复", error.localizedDescription);
                    return;
                }
                DKBackupPlan *plan = DKBackupMakePlan(document, DKBackupCollectEntries(),
                                                      NSUserDefaults.standardUserDefaults, DKGlassOSAvailable());
                DKPresentSummary(presenter, document, plan);
            });
        });
    });
}

static void DKUndo(UIViewController *presenter) {
    if (gDKBackupBusy) return;
    gDKBackupBusy = YES;
    DKShowConfirmCancellable(presenter, @"撤销上次恢复？",
        @"将还原到上次恢复或重置前的设置和自定义图片。撤销完成后快照将被清除；若有跳过或未能写入的项，快照会保留，可再次撤销。",
        @"撤销恢复", NO, ^{
        NSError *error = nil;
        DKBackupDocument *snapshot = [DKMakeStore() loadSnapshot:&error];
        gDKBackupBusy = NO;
        if (!snapshot) {
            DKRefreshRows();
            DKBugLogRecordError(@"备份工具", error, @"撤销恢复", NO);
            DKShowAlert(DKSettingsCurrentPage(), @"撤销失败", error.localizedDescription);
            return;
        }
        DKCommit(snapshot, DKBackupModeUndo);
    }, ^{ gDKBackupBusy = NO; });
}

static void DKReset(UIViewController *presenter) {
    if (gDKBackupBusy) return;
    gDKBackupBusy = YES;
    DKShowConfirmCancellable(presenter, @"恢复默认设置？",
        @"备份范围内的设置将回到默认，自定义图片一起清除。GeoNames 账号等不进备份的设置不会被重置；"
        @"低于 iOS 26 时液态玻璃相关设置也不会被重置。重置前会自动保存当前配置快照，可以撤销。",
        @"恢复默认", YES, ^{
        gDKBackupBusy = NO;
        DKCommit(DKBackupDefaultsDocument(DKBackupCollectEntries()), DKBackupModeReset);
    }, ^{ gDKBackupBusy = NO; });
}

#pragma mark - 设置项注册

%ctor {
    DKSettingsRegister(DKKeyBackupExport, ^AWESettingItemModel *{
        return DKSettingsWithoutBackup(DKMakeAction(DKKeyBackupExport, @"备份到文件", DKExportDetail(),
            ^(__unused AWESettingItemModel *item, UIViewController *presenter) { DKExport(presenter); }));
    });
    DKSettingsRegister(DKKeyBackupRestore, ^AWESettingItemModel *{
        return DKSettingsWithoutBackup(DKMakeAction(DKKeyBackupRestore, @"从文件恢复", @"",
            ^(__unused AWESettingItemModel *item, UIViewController *presenter) { DKRestore(presenter); }));
    });
    DKSettingsRegister(DKKeyBackupUndo, ^AWESettingItemModel *{
        NSDate *snapshot = [DKMakeStore() snapshotDate];
        AWESettingItemModel *item = DKMakeAction(DKKeyBackupUndo, @"撤销上次恢复", DKUndoDetail(snapshot),
            ^(__unused AWESettingItemModel *it, UIViewController *presenter) { DKUndo(presenter); });
        item.isEnable = snapshot != nil;
        return DKSettingsWithoutBackup(item);
    });
    DKSettingsRegister(DKKeyBackupReset, ^AWESettingItemModel *{
        return DKSettingsWithoutBackup(DKSettingsMarkDestructive(DKMakeAction(DKKeyBackupReset, @"恢复默认设置", @"",
            ^(__unused AWESettingItemModel *item, UIViewController *presenter) { DKReset(presenter); })));
    });
}
