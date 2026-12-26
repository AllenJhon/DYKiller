// DKBackupStore.m — 恢复、撤销与恢复默认的提交实现，含撤销快照的读取与清理。

#import "DKBackupStore.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

static NSString *const kDKSnapshotName = @"undo.dykbackup";
static NSString *const kDKPendingName = @"undo.pending";

@interface DKBackupImageWrite : NSObject
@property (nonatomic, strong) DKSettingsValue *setting;
@property (nonatomic, strong) id previousData;   // NSData / NSNull
@property (nonatomic, strong) id targetData;   // NSData / NSNull
@property (nonatomic, copy) NSString *stagingPath;
@end

@implementation DKBackupImageWrite
@end

static BOOL DKRename(NSString *from, NSString *to) {
    return rename(from.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
}

static BOOL DKRemoveIfExists(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    return ![fm fileExistsAtPath:path] || [fm removeItemAtPath:path error:NULL];
}

// 把数据写到同目录随机命名的 staging 文件：O_EXCL|O_NOFOLLOW 保证不跟随预置的符号链接、
// 不覆盖已有文件；随后 rename 原子换上目标（目标是符号链接时替换链接本身）。
static NSString *DKStagingPath(NSString *path) {
    return [NSString stringWithFormat:@"%@.restore-%@", path, NSUUID.UUID.UUIDString];
}

static BOOL DKWriteStagingFile(NSString *stagingPath, NSData *data) {
    int fd = open(stagingPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    const uint8_t *bytes = data.bytes;
    NSUInteger remaining = data.length;
    BOOL ok = YES;
    while (remaining > 0) {
        ssize_t written = write(fd, bytes, remaining);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) {
            ok = NO;
            break;
        }
        bytes += written;
        remaining -= (NSUInteger)written;
    }
    if (ok && fsync(fd) != 0) ok = NO;
    if (close(fd) != 0) ok = NO;
    if (!ok) unlink(stagingPath.fileSystemRepresentation);
    return ok;
}

// 把一张图片恢复成 data 表示的状态；NSNull 表示删除。
static BOOL DKWriteImageState(NSString *path, id data) {
    if (![data isKindOfClass:NSData.class]) return DKRemoveIfExists(path);
    NSString *directory = path.stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *staging = DKStagingPath(path);
    if (!DKWriteStagingFile(staging, data)) return NO;
    if (DKRename(staging, path)) return YES;
    DKRemoveIfExists(staging);
    return NO;
}

@implementation DKBackupStore {
    NSString *_directory;
    id<DKSettingsStore> _store;
    NSDictionary<NSString *, NSString *> *_source;
    BOOL _glassAvailable;
}

- (instancetype)initWithDirectory:(NSString *)directory store:(id<DKSettingsStore>)store
                           source:(NSDictionary<NSString *, NSString *> *)source glassAvailable:(BOOL)glassAvailable {
    if ((self = [super init])) {
        _directory = [directory copy];
        _store = store;
        _source = [source copy];
        _glassAvailable = glassAvailable;
    }
    return self;
}

- (NSString *)snapshotPath {
    return [_directory stringByAppendingPathComponent:kDKSnapshotName];
}

- (NSString *)pendingPath {
    return [_directory stringByAppendingPathComponent:kDKPendingName];
}

// 上次提交中断留下的待定快照比快照新，两者都在时以它为准（读取时先验证，见 loadSnapshot）。
- (NSDate *)snapshotDate {
    NSFileManager *fm = NSFileManager.defaultManager;
    return [fm attributesOfItemAtPath:self.pendingPath error:NULL].fileModificationDate
        ?: [fm attributesOfItemAtPath:self.snapshotPath error:NULL].fileModificationDate;
}

- (DKBackupDocument *)decodeFileAtPath:(NSString *)path error:(NSError **)error {
    NSData *data = DKBackupReadFile(path, error);
    return data ? DKBackupDecode(data, error) : nil;
}

- (DKBackupDocument *)loadSnapshot:(NSError **)error {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:self.pendingPath]) {
        // 先验证待定快照再让它覆盖正式快照：损坏的 pending 不能毁掉还能用的正式快照。
        NSError *pendingError = nil;
        DKBackupDocument *pending = [self decodeFileAtPath:self.pendingPath error:&pendingError];
        if (pending) {
            DKRename(self.pendingPath, self.snapshotPath);
            return pending;
        }
        DKRemoveIfExists(self.pendingPath);
        if (![fm fileExistsAtPath:self.snapshotPath]) {
            if (error) *error = pendingError;
            return nil;
        }
    }
    return [self decodeFileAtPath:self.snapshotPath error:error];
}

#pragma mark - 提交

- (DKBackupPlan *)commitDocument:(DKBackupDocument *)document entries:(NSArray<DKBackupEntry *> *)entries
                            mode:(DKBackupMode)mode error:(NSError **)error {
    DKBackupPlan *plan = DKBackupMakePlan(document, entries, _store, _glassAvailable);
    if (plan.changes.count == 0) {
        // 撤销时有跳过项说明快照还没完全用上，保留快照供再次撤销。
        if (mode == DKBackupModeUndo && plan.skips.count == 0) DKRemoveIfExists(self.snapshotPath);
        return plan;
    }

    // 只要实际写入存值就拍快照，包括文案相同、只有存值不同的变化。
    BOOL snapshot = mode != DKBackupModeUndo;
    if (snapshot && ![self writePendingSnapshot:entries error:error]) return nil;

    NSArray<DKBackupImageWrite *> *images = [self imageWritesInPlan:plan];
    BOOL imageRollbackFailed = NO;
    if (![self applyImages:images rollbackFailed:&imageRollbackFailed]) {
        DKRemoveIfExists(self.pendingPath);
        if (error) {
            *error = DKBackupMakeError(DKBackupErrorWriteFailed, imageRollbackFailed
                ? @"无法写入自定义图片，且已换上的图片未能完全还原，请检查自定义图片"
                : @"无法写入自定义图片，设置未改动");
        }
        return nil;
    }

    [self writeValuesInPlan:plan];
    plan.unwrittenTitles = [self unwrittenTitlesInPlan:plan];

    if (plan.unwrittenTitles.count > 0) {
        // 部分写入失败：先尝试整体回滚到提交前状态。
        BOOL rolledBack = [self rollbackPlan:plan images:images];
        for (DKBackupChange *change in plan.changes) [change.entry runOnChange];
        if (rolledBack) {
            DKRemoveIfExists(self.pendingPath);
            if (error) {
                *error = DKBackupMakeError(DKBackupErrorWriteFailed,
                    [NSString stringWithFormat:@"「%@」未能写入，已回滚，设置未改动",
                     [plan.unwrittenTitles componentsJoinedByString:@"」「"]]);
            }
            return nil;
        }
        // 回滚也未完全成功：明确标记部分成功，并保留撤销快照供恢复。
        plan.partialFailure = YES;
        if (snapshot) DKRename(self.pendingPath, self.snapshotPath);
        return plan;
    }

    if (mode == DKBackupModeUndo) {
        if (plan.skips.count == 0) DKRemoveIfExists(self.snapshotPath);
    } else if (snapshot) {
        DKRename(self.pendingPath, self.snapshotPath);
    }

    for (DKBackupChange *change in plan.changes) [change.entry runOnChange];
    return plan;
}

- (BOOL)writePendingSnapshot:(NSArray<DKBackupEntry *> *)entries error:(NSError **)error {
    // 上次中断留下的 pending 先处理：有效则升为正式快照，损坏则清掉，不被新快照无声覆盖。
    if ([NSFileManager.defaultManager fileExistsAtPath:self.pendingPath]) {
        NSError *pendingError = nil;
        if ([self decodeFileAtPath:self.pendingPath error:&pendingError]) {
            DKRename(self.pendingPath, self.snapshotPath);
        } else {
            DKRemoveIfExists(self.pendingPath);
        }
    }
    NSData *snapshot = DKBackupEncode(entries, _store, _source, NSDate.date, _glassAvailable, error);
    if (!snapshot) return NO;
    [NSFileManager.defaultManager createDirectoryAtPath:_directory withIntermediateDirectories:YES attributes:nil error:NULL];
    if ([snapshot writeToFile:self.pendingPath options:NSDataWritingAtomic error:NULL]) return YES;
    if (error) *error = DKBackupMakeError(DKBackupErrorWriteFailed, @"无法保存恢复前的快照，设置未改动");
    return NO;
}

- (NSArray<DKBackupImageWrite *> *)imageWritesInPlan:(DKBackupPlan *)plan {
    NSMutableArray<DKBackupImageWrite *> *writes = [NSMutableArray array];
    for (DKBackupChange *change in plan.changes) {
        [change.entry.values enumerateObjectsUsingBlock:^(DKSettingsValue *value, NSUInteger index, __unused BOOL *stop) {
            if (value.kind != DKSettingsValueKindImage || [change.oldValues[index] isEqual:change.values[index]]) return;
            DKBackupImageWrite *write = [[DKBackupImageWrite alloc] init];
            write.setting = value;
            write.previousData = change.oldValues[index];
            write.targetData = change.values[index];
            write.stagingPath = DKStagingPath(value.path);
            [writes addObject:write];
        }];
    }
    return writes;
}

// 先把新图片全部写成同目录随机名的 staging 文件（O_EXCL|O_NOFOLLOW），再逐个原子换上；
// 中途失败时把已换上的还原，还原结果如实回报，不假称「未改动」。
- (BOOL)applyImages:(NSArray<DKBackupImageWrite *> *)writes rollbackFailed:(BOOL *)rollbackFailed {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL staged = YES;
    for (DKBackupImageWrite *write in writes) {
        if (![write.targetData isKindOfClass:NSData.class]) continue;
        [fm createDirectoryAtPath:write.setting.path.stringByDeletingLastPathComponent
      withIntermediateDirectories:YES attributes:nil error:NULL];
        if (!DKWriteStagingFile(write.stagingPath, write.targetData)) {
            staged = NO;
            break;
        }
    }

    NSMutableArray<DKBackupImageWrite *> *applied = [NSMutableArray array];
    BOOL ok = staged;
    for (DKBackupImageWrite *write in writes) {
        if (!ok) break;
        ok = [write.targetData isKindOfClass:NSData.class] ? DKRename(write.stagingPath, write.setting.path)
                                                       : DKRemoveIfExists(write.setting.path);
        if (ok) [applied addObject:write];
    }
    if (!ok) {
        BOOL restored = YES;
        for (DKBackupImageWrite *write in applied) {
            if (!DKWriteImageState(write.setting.path, write.previousData)) restored = NO;
        }
        if (rollbackFailed) *rollbackFailed = !restored;
    }
    for (DKBackupImageWrite *write in writes) DKRemoveIfExists(write.stagingPath);
    return ok;
}

// 部分写入失败后整体回滚：设置值写回旧值、图片还原，并读回核对是否真回到提交前状态。
- (BOOL)rollbackPlan:(DKBackupPlan *)plan images:(NSArray<DKBackupImageWrite *> *)images {
    BOOL ok = YES;
    for (DKBackupChange *change in plan.changes) {
        [change.entry.values enumerateObjectsUsingBlock:^(DKSettingsValue *value, NSUInteger index, __unused BOOL *stop) {
            if (value.kind == DKSettingsValueKindImage) return;
            [value writeValue:change.oldValues[index] toStore:self->_store];
        }];
    }
    for (DKBackupImageWrite *write in images) {
        if (!DKWriteImageState(write.setting.path, write.previousData)) ok = NO;
    }
    for (DKBackupChange *change in plan.changes) {
        __block BOOL restored = YES;
        [change.entry.values enumerateObjectsUsingBlock:^(DKSettingsValue *value, NSUInteger index, BOOL *stop) {
            if ([[value currentValueInStore:self->_store] isEqual:change.oldValues[index]]) return;
            restored = NO;
            *stop = YES;
        }];
        if (!restored) ok = NO;
    }
    return ok;
}

- (void)writeValuesInPlan:(DKBackupPlan *)plan {
    for (DKBackupChange *change in plan.changes) {
        [change.entry.values enumerateObjectsUsingBlock:^(DKSettingsValue *value, NSUInteger index, __unused BOOL *stop) {
            if (value.kind == DKSettingsValueKindImage || [change.oldValues[index] isEqual:change.values[index]]) return;
            [value writeValue:change.values[index] toStore:self->_store];
        }];
    }
}

- (NSArray<NSString *> *)unwrittenTitlesInPlan:(DKBackupPlan *)plan {
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (DKBackupChange *change in plan.changes) {
        __block BOOL written = YES;
        [change.entry.values enumerateObjectsUsingBlock:^(DKSettingsValue *value, NSUInteger index, BOOL *stop) {
            if ([[value currentValueInStore:self->_store] isEqual:change.values[index]]) return;
            written = NO;
            *stop = YES;
        }];
        if (!written) [titles addObject:change.entry.title];
    }
    return titles;
}

@end
