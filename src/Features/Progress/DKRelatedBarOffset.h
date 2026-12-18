// DKRelatedBarOffset.h — 底部相关栏目独立位移的入口与探针接口，由元素栈统一布局入口调用。
#ifndef DKRelatedBarOffset_h
#define DKRelatedBarOffset_h
#import <UIKit/UIKit.h>
#ifdef __cplusplus
extern "C" {
#endif
void DKRelatedBarOffsetApplyStack(UIView *stack);
/// 下沉动画逐帧刷新已见底部相关栏目。
void DKRelatedBarOffsetRefresh(void);
NSString *DKRelatedBarOffsetStatus(void);
#ifdef __cplusplus
}
#endif
#endif
