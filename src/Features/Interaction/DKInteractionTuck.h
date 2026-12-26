// DKInteractionTuck.h — 右侧互动栏闲置自动贴边：与底栏闲置贴边同一秒数设置，独立状态机。

#ifndef DKInteractionTuck_h
#define DKInteractionTuck_h

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 当前是否处于贴边状态（供命中让位判定几何偏移是否生效）。
BOOL DKInteractionTuckIsTucked(void);

/// 该右侧栈当前应右移的量（pt）：贴边时为栈宽减露出小条宽度，展开时为 0。
/// 由互动外观在整栈 transform 的同一 delta 里合并写入，避免单槽基线互相覆盖。
CGFloat DKInteractionTuckAmount(UIView *stack);

/// 右侧栈每次布局时调用：挂点小条展开手势（只挂一次），并在需要时启动闲置计时。
void DKInteractionTuckPrepareStack(UIView *stack);

/// 展开并重新计时：滑动切视频、点小条时调用。
void DKInteractionTuckExpandAndSchedule(void);

/// 任意触摸活动：展开状态下重置闲置计时；贴边后普通触摸不展开。
void DKInteractionTuckNoteActivity(void);

/// 开关或秒数设置变化后调用：关闭时立即展开并取消计时，开启时重新计时。
void DKInteractionTuckSettingChanged(void);

#ifdef __cplusplus
}
#endif

#endif /* DKInteractionTuck_h */
