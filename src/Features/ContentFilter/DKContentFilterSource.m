// DKContentFilterSource.m — 来源绑定按数据控制器保存，弱引用页面，避免跨页面共享的全局当前来源。
#import "DKContentFilter.h"
#import <os/lock.h>

@interface DKFilterOwnerBinding : NSObject
@property (nonatomic, weak) id owner;
@property (nonatomic, weak) id controller;
@property (nonatomic, copy) NSString *source;
@end
@implementation DKFilterOwnerBinding
@end

static char kDKFilterBindingsKey, kDKFilterOwnerKey;
static os_unfair_lock gDKSourceLock = OS_UNFAIR_LOCK_INIT;

void DKFilterBindSource(id owner, id controller, NSString *source) {
    if (!owner) return;
    NSString *name = [source isKindOfClass:NSString.class]
        ? [source stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : nil;
    if (!name.length) name = nil;
    os_unfair_lock_lock(&gDKSourceLock);
    DKFilterOwnerBinding *binding = objc_getAssociatedObject(owner, &kDKFilterOwnerKey);
    id previous = binding.controller;
    if (previous && (previous != controller || !name)) {
        NSMutableArray *records = objc_getAssociatedObject(previous, &kDKFilterBindingsKey);
        [records removeObjectIdenticalTo:binding];
    }
    // 空来源不建绑定，也不保留旧绑定毒化共享控制器（令其误判冲突）；来源明确后再绑定。
    if (!name) {
        binding.controller = nil;
        binding.source = nil;
        os_unfair_lock_unlock(&gDKSourceLock);
        return;
    }
    if (!binding) {
        binding = [DKFilterOwnerBinding new];
        binding.owner = owner;
        objc_setAssociatedObject(owner, &kDKFilterOwnerKey, binding, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    binding.controller = controller;
    binding.source = name;
    if (controller) {
        NSMutableArray *records = objc_getAssociatedObject(controller, &kDKFilterBindingsKey);
        if (!records) {
            records = [NSMutableArray array];
            objc_setAssociatedObject(controller, &kDKFilterBindingsKey, records, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSIndexSet *expired = [records indexesOfObjectsPassingTest:^BOOL(DKFilterOwnerBinding *record, NSUInteger index, BOOL *stop) {
            return !record.owner;
        }];
        [records removeObjectsAtIndexes:expired];
        if (![records containsObject:binding]) [records addObject:binding];
    }
    os_unfair_lock_unlock(&gDKSourceLock);
}

DKFilterSource DKFilterControllerSource(id controller) {
    os_unfair_lock_lock(&gDKSourceLock);
    NSMutableArray<DKFilterOwnerBinding *> *records = objc_getAssociatedObject(controller, &kDKFilterBindingsKey);
    BOOL recommended = NO, other = NO;
    NSIndexSet *expired = [records indexesOfObjectsPassingTest:^BOOL(DKFilterOwnerBinding *record, NSUInteger index, BOOL *stop) {
        return !record.owner || record.controller != controller;
    }];
    [records removeObjectsAtIndexes:expired];
    for (DKFilterOwnerBinding *record in records) {
        // 空来源不计冲突（防御：正常路径已不为其建绑定）。
        if (!record.source.length) continue;
        if ([record.source isEqualToString:@"homepage_hot"]) recommended = YES;
        else other = YES;
    }
    os_unfair_lock_unlock(&gDKSourceLock);
    if (recommended && other) return DKFilterSourceConflict;
    if (other) return DKFilterSourceOther;
    if (recommended) return DKFilterSourceRecommended;
    return DKFilterSourceUnknown;
}
