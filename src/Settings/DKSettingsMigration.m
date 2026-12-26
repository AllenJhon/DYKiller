// DKSettingsMigration.m — 旧布尔开关向三档单选模式键、旧文案隐藏开关向时长档位的一次性存储迁移。

#import "DKSettingsMigration.h"
#import <UIKit/UIKit.h>
#import "DKGlassGuard.h"
#import "DKKeys.h"

NSDictionary<NSString *, NSString *> *DKSettingsLegacyModeMap(void) {
    static NSDictionary<NSString *, NSString *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"DYKillerHideMusicInfo":         DKKeyPlaybackMusicInfoMode,
            @"DYKillerHideCommentBottomBar":  DKKeyCommentReplyBottomBarMode,
            @"DYKillerHideFollowButton":      DKKeyFollowButtonDisplay,
            DKKeyPlaybackRemoveAllAnchors:   DKKeyPlaybackAllAnchorsMode,
            DKKeyPlaybackRemoveAllBottomBars: DKKeyPlaybackAllBottomBarsMode,
        };
    });
    return map;
}

// 旧开关只认布尔型或整数 0/1；其余（字符串、浮点、越界整数）视为无法理解，不据此删键。
static BOOL DKLegacyBoolValue(id raw, BOOL *value) {
    if (![raw isKindOfClass:NSNumber.class]) return NO;
    if (CFGetTypeID((__bridge CFTypeRef)raw) == CFBooleanGetTypeID()) {
        *value = [raw boolValue];
        return YES;
    }
    switch (((NSNumber *)raw).objCType[0]) {
        case 'c': case 's': case 'i': case 'l': case 'q':
        case 'C': case 'S': case 'I': case 'L': case 'Q': break;
        default: return NO;
    }
    long long number = [raw longLongValue];
    if (number != 0 && number != 1) return NO;
    *value = number != 0;
    return YES;
}

static BOOL DKValidModeValue(id raw, NSInteger maximum) {
    if (![raw isKindOfClass:NSNumber.class]
        || CFGetTypeID((__bridge CFTypeRef)raw) == CFBooleanGetTypeID()) return NO;
    switch (((NSNumber *)raw).objCType[0]) {
        case 'c': case 's': case 'i': case 'l': case 'q':
        case 'C': case 'S': case 'I': case 'L': case 'Q': break;
        default: return NO;
    }
    long long number = [raw longLongValue];
    return number >= 0 && number <= maximum;
}

NSDictionary<NSString *, id> *DKSettingsMigrateLegacySettings(NSDictionary<NSString *, id> *settings) {
    NSMutableDictionary<NSString *, id> *migrated = [settings mutableCopy] ?: [NSMutableDictionary dictionary];
    NSDictionary<NSString *, NSString *> *map = DKSettingsLegacyModeMap();
    for (NSString *oldKey in map) {
        id oldValue = migrated[oldKey];
        if (!oldValue) continue;
        NSString *newKey = map[oldKey];
        BOOL on = NO;
        if (DKLegacyBoolValue(oldValue, &on)) {
            // 新键缺失或不合法时按旧开关落盘（关也写显式 0，避免落到与旧版不同的默认档）；
            // 新键已有合法值则以新键为准。两种情况旧键都已无用，删除。
            if (!DKValidModeValue(migrated[newKey], 2)) migrated[newKey] = on ? @2 : @0;
            [migrated removeObjectForKey:oldKey];
        } else if (DKValidModeValue(migrated[newKey], 2)) {
            [migrated removeObjectForKey:oldKey];
        }
        // 旧值无法理解且新键无合法值：保留旧键，不静默丢弃配置。
    }

    id legacyCaption = migrated[DKKeyGlassTabBarInfoAutoHide];
    if (legacyCaption) {
        BOOL on = NO;
        if (DKLegacyBoolValue(legacyCaption, &on)) {
            if (!DKValidModeValue(migrated[DKKeyGlassTabBarInfoAutoHideDuration], 3)) {
                migrated[DKKeyGlassTabBarInfoAutoHideDuration] = on ? @2 : @0;
            }
            [migrated removeObjectForKey:DKKeyGlassTabBarInfoAutoHide];
        } else if (DKValidModeValue(migrated[DKKeyGlassTabBarInfoAutoHideDuration], 3)) {
            [migrated removeObjectForKey:DKKeyGlassTabBarInfoAutoHide];
        }
    }
    return migrated;
}

static void DKMigrateStoredSettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary<NSString *, id> *relevant = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSDictionary<NSString *, NSString *> *map = DKSettingsLegacyModeMap();
    for (NSString *oldKey in map) {
        [keys addObject:oldKey];
        [keys addObject:map[oldKey]];
    }
    [keys addObject:DKKeyGlassTabBarInfoAutoHide];
    [keys addObject:DKKeyGlassTabBarInfoAutoHideDuration];
    for (NSString *key in keys) {
        id value = [defaults objectForKey:key];
        if (value) relevant[key] = value;
    }
    if (!relevant.count) return;

    NSDictionary<NSString *, id> *migrated = DKSettingsMigrateLegacySettings(relevant);
    BOOL changed = NO;
    for (NSString *key in keys) {
        id before = relevant[key];
        id after = migrated[key];
        // 低系统下文案时长键受玻璃守卫：不把迁移结果写回去（守卫会清新键，旧键一并清掉防复活）。
        if (!DKGlassOSAvailable()
            && ([key isEqualToString:DKKeyGlassTabBarInfoAutoHide]
                || [key isEqualToString:DKKeyGlassTabBarInfoAutoHideDuration])) {
            if (before) {
                [defaults removeObjectForKey:key];
                changed = YES;
            }
            continue;
        }
        if (before == after || [before isEqual:after]) continue;
        if (after) [defaults setObject:after forKey:key];
        else [defaults removeObjectForKey:key];
        changed = YES;
    }

    // 文案时长存值越界时界面按第 0 项（关闭）显示，hook 却按原始值判定，两边不一致；
    // 落盘时统一钳到界面显示的档位。非整数存值清掉，回到默认三秒，与界面默认一致。
    if (DKGlassOSAvailable()) {
        id stored = [defaults objectForKey:DKKeyGlassTabBarInfoAutoHideDuration];
        if (stored && !DKValidModeValue(stored, 3)) {
            if ([stored isKindOfClass:NSNumber.class]
                && CFGetTypeID((__bridge CFTypeRef)stored) != CFBooleanGetTypeID()) {
                [defaults setInteger:0 forKey:DKKeyGlassTabBarInfoAutoHideDuration];
            } else {
                [defaults removeObjectForKey:DKKeyGlassTabBarInfoAutoHideDuration];
            }
            changed = YES;
        }
    }
    (void)changed; // 不在 ctor 期 synchronize，避免启动阻塞 cfprefsd
}

__attribute__((constructor))
static void DKSettingsMigrationCtor(void) {
    // 延后到启动完成后再迁移：ctor 期写 defaults 在宿主初始化前，异常存值/时序风险最高。
    // 功能读侧对旧值均有 fallback/钳制，晚迁移不影响启动。
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"DYKillerBisectDisableMigration"]) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
                        @try { DKMigrateStoredSettings(); } @catch (__unused NSException *e) {}
                    }];
    });
}
