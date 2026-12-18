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

/// 收缩状态变化时由玻璃底栏通知：驱动闲置计时与文案下沉动画。
void DKTabBarCollapseStateDidChange(BOOL collapsed);

/// 当前文案下沉量（pt，正数向下）：收缩且「贴边后文案下沉」开启时动画到贴底量，展开时回到 0。
/// 昵称文案、底部相关栏目、进度条与图片指示器的上移计算统一减去它，保持彼此相对位置。
CGFloat DKTabBarCollapseSinkAmount(void);

#ifdef __cplusplus
}
#endif

#endif /* DKTabBarCollapse_h */
