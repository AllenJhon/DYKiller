// DKInteractionGlass.h — 右侧互动按钮液态玻璃底（头像/点赞/评论/收藏/分享）。

#ifndef DKInteractionGlass_h
#define DKInteractionGlass_h

#import <UIKit/UIKit.h>

@class AWEElementStackView;

#ifdef __cplusplus
extern "C" {
#endif

/// 对右侧互动栈逐按钮应用/移除液态玻璃底；不是右侧栈时直接返回。
void DKInteractionGlassApplyStack(AWEElementStackView *stack);

#ifdef __cplusplus
}
#endif

#endif /* DKInteractionGlass_h */
