// DKSettingsMigration.h — 旧版设置键向新键的一次性迁移（存储与旧备份解码共用同一张表）。

#ifndef DKSettingsMigration_h
#define DKSettingsMigration_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// 旧布尔开关 key → 三档单选模式 key。
NSDictionary<NSString *, NSString *> *DKSettingsLegacyModeMap(void);

/// 对一份 settings 字典做旧键迁移，返回迁移后的副本：
/// 旧布尔开关 → 模式键（开=2 移除，关=0 显示），旧文案自动隐藏开关 → 时长档位（关=0，开=2 三秒）。
/// 新键已有合法值时以新键为准；旧值无法理解且新键无合法值时保留旧键，不静默丢弃。
NSDictionary<NSString *, id> *DKSettingsMigrateLegacySettings(NSDictionary<NSString *, id> *settings);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

#endif /* DKSettingsMigration_h */
