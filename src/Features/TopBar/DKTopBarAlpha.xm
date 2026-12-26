// DKTopBarAlpha.xm — 首页顶栏整体透明度与文案同步显隐：透明度用半透明 mask 淡出以保留 0% 时的点击命中；
// 文案自动隐藏时顶栏容器整体 alpha 压到 0 并关点击，恢复时还原。

#import "DKTopBarAlpha.h"
#import "DouyinHeaders.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DKViewAdjust.h"
#import "DKTabBarCollapse.h"
#import <objc/runtime.h>

static NSHashTable<UIView *> *gDKTopBars;
static char kDKTopBarAlphaStateKey;

CGFloat DKTopBarAlphaFactor(void) {
    return DKPrefFraction(DKKeyTopBarAlpha, 100);
}

static void DKTopBarAlphaApply(UIView *container) {
    if (!gDKTopBars) gDKTopBars = [NSHashTable weakObjectsHashTable];
    [gDKTopBars addObject:container];
    // 透明度与尺寸都没变时跳过 mask 重挂（容器布局很频繁）。
    CGFloat factor = DKTopBarAlphaFactor();
    NSArray *state = objc_getAssociatedObject(container, &kDKTopBarAlphaStateKey);
    if (!state || [state[0] doubleValue] != factor
        || !CGSizeEqualToSize([state[1] CGSizeValue], container.bounds.size)) {
        objc_setAssociatedObject(container, &kDKTopBarAlphaStateKey,
                                 @[ @(factor), [NSValue valueWithCGSize:container.bounds.size] ],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // mask 外扩容器尺寸，覆盖越出容器的槽位内层与红点。
        DKAdjustFade(container, factor, container.bounds.size);
    }
    // 顶栏跟文案同一套显隐：隐藏期新出现/复用的顶栏在布局时也被压住，不闪现。
    DKTabBarCollapseApplyInfoVisibility(container);
}

void DKTopBarInfoVisibilityRefresh(void) {
    for (UIView *container in gDKTopBars.allObjects) {
        DKTabBarCollapseApplyInfoVisibility(container);
    }
}

void DKTopBarAlphaRefresh(void) {
    for (UIView *container in gDKTopBars.allObjects) DKTopBarAlphaApply(container);
}

NSString *DKTopBarAlphaStatus(void) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"顶栏透明度=%.0f%%  已见顶栏容器=%lu\n", DKTopBarAlphaFactor() * 100.0,
        (unsigned long)gDKTopBars.allObjects.count];
    for (UIView *container in gDKTopBars.allObjects) {
        [out appendFormat:@"  %@ frame=%@ hidden=%d alpha=%.2f 淡出=%.2f 在窗口=%@\n",
            NSStringFromClass(container.class), NSStringFromCGRect(container.frame), container.isHidden,
            container.alpha, DKAdjustFadeFactor(container), container.window ? @"是" : @"否"];
    }
    return out;
}

%hook AWEFeedTopBarContainer

- (void)layoutSubviews {
    %orig;
    DKTopBarAlphaApply(self);
}

- (void)didMoveToWindow {
    %orig;
    if (self.window) DKTopBarAlphaApply(self);
}

%end
