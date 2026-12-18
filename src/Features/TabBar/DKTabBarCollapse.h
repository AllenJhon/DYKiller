// DKTabBarCollapse.h — 底栏动态收缩：上滑收成系统圆键，下滑或点击展开。

#ifndef DKTabBarCollapse_h
#define DKTabBarCollapse_h

#import <UIKit/UIKit.h>

typedef NS_ENUM(NSInteger, DKTabBarCollapseSide) {
    DKTabBarCollapseSideOff = 0,
    DKTabBarCollapseSideLeft = 1,
    DKTabBarCollapseSideRight = 2,
    DKTabBarCollapseSideCenter = 3,
};

#ifdef __cplusplus
extern "C" {
#endif

/// 当前档位。iPad 与低于 iOS 26 的系统恒为关闭。
DKTabBarCollapseSide DKTabBarCollapseCurrentSide(void);

/// 在抖音 Tab 控制器的 view 上接收上下滑；重复调用无副作用。
void DKTabBarCollapseAttach(UIView *view);
void DKTabBarCollapseDetach(void);

/// 收缩状态变化时由玻璃底栏通知：驱动闲置自动贴边计时；手动展开时名称文案重新显示 3 秒。
void DKTabBarCollapseStateDidChange(BOOL collapsed);

/// 按当前文案显隐计时处理一个底部元素：显示期恢复，隐藏期淡出隐藏。
/// 只动 alpha 与 userInteractionEnabled，不碰 hidden；抖音本来隐藏（alpha 为 0 或 hidden）的元素恢复后仍保持原样。
/// 由各元素原有的布局/应用入口调用，隐藏期新出现或复用的视图也会被压住。
void DKTabBarCollapseApplyInfoVisibility(UIView *view);

/// 无条件恢复被自动隐藏的元素（元素不再属于隐藏范围时调用）；未被隐藏时无副作用。
void DKTabBarCollapseRestoreHide(UIView *view);

/// 报告某条视频的交互控制器成为当前（正在显示且非预加载）：名称文案重新显示并计 3 秒。
/// 同一控制器重复报告不重置计时，直到它停止显示后再次成为当前才重新计。
void DKTabBarCollapseNoteCurrentInteraction(UIViewController *controller);

#ifdef __cplusplus
}
#endif

#endif /* DKTabBarCollapse_h */
