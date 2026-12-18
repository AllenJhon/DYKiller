// DKRelatedBarOffset.xm — 通过原生底部容器归属定位底部相关栏目，叠加 transform 上移，命中区域随栏目移动。
#import "DKRelatedBarOffset.h"
#import "DKProgressOffset.h"
#import "DKPlaybackOverlay.h"
#import "DKAdjustRange.h"
#import "DKViewAdjust.h"
#import "DKSettings.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import "DouyinHeaders.h"
#import "DKTabBarCollapse.h"
#import <objc/runtime.h>

static NSHashTable<UIView *> *gDKRelatedBarStacks;
static char kDKRelatedBarOffsetOwnedKey;

void DKRelatedBarOffsetApplyStack(UIView *stack) {
    AWEPlayInteractionViewController *controller = (id)DKPlayInteractionControllerForView(stack);
    BOOL target = controller && controller.bottomContainerView == stack && !DKPlaybackOverlayIsPureControl(stack);
    BOOL owned = objc_getAssociatedObject(stack, &kDKRelatedBarOffsetOwnedKey) != nil;
    if (!target) {
        // 本入口对每个元素栈都会调用（含名称文案栈）：只有曾经是底部相关栏目的栈
        // 才恢复自动隐藏，否则会把名称文案栈刚施加的隐藏立刻恢复掉。
        BOOL wasRelatedBar = owned || [gDKRelatedBarStacks containsObject:stack];
        if (owned) {
            DKAdjustTransform(stack, CGAffineTransformIdentity);
            objc_setAssociatedObject(stack, &kDKRelatedBarOffsetOwnedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (wasRelatedBar) {
            [gDKRelatedBarStacks removeObject:stack];
            DKTabBarCollapseRestoreHide(stack);
        }
        return;
    }
    if (!gDKRelatedBarStacks) gDKRelatedBarStacks = [NSHashTable weakObjectsHashTable];
    [gDKRelatedBarStacks addObject:stack];
    // 底部相关栏目随名称文案一起显示设定秒数后自动隐藏。
    DKTabBarCollapseApplyInfoVisibility(stack);
    // 底部相关栏目与名称文案同步下沉，保持相对间距不重叠。
    CGFloat offset = DKAdjustValue(DKKeyRelatedBarOffset) - DKTabBarCollapseSinkAmount();
    CGFloat shiftX = DKTabBarCollapseShiftXAmount();
    if (offset == 0 && shiftX == 0 && !owned) return;
    DKAdjustTransform(stack, CGAffineTransformMakeTranslation(shiftX, -offset));
    objc_setAssociatedObject(stack, &kDKRelatedBarOffsetOwnedKey,
                             (offset != 0 || shiftX != 0) ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void DKRelatedBarOffsetRefresh(void) {
    for (UIView *stack in gDKRelatedBarStacks.allObjects) DKRelatedBarOffsetApplyStack(stack);
}

NSString *DKRelatedBarOffsetStatus(void) {
    NSMutableString *text = [NSMutableString stringWithFormat:@"底部相关栏目上移=%ldpt 已见容器=%lu\n",
        (long)DKAdjustValue(DKKeyRelatedBarOffset), (unsigned long)gDKRelatedBarStacks.allObjects.count];
    for (UIView *stack in gDKRelatedBarStacks.allObjects) {
        if (stack.window) [text appendFormat:@"  底部栏目 frame=%@ ty=%.1f\n",
            NSStringFromCGRect([stack convertRect:stack.bounds toView:nil]), stack.transform.ty];
    }
    return text;
}

%ctor {
    DKSettingsRegister(DKKeyRelatedBarOffset, ^{
        AWESettingItemModel *item = DKMakeAdjustSliderWithNote(DKKeyRelatedBarOffset, @"底部相关栏目上移",
            @"上移：0 pt 为抖音原位。", ^NSString *(NSInteger value) { return DKRelatedBarOffsetNote(value); },
            ^(__unused NSInteger value) { DKRelatedBarOffsetRefresh(); });
        return DKSettingsWithInfo(item,
            @"整体上移底部相关栏目，点击区域随之移动；昵称文案、互动区、进度条与图片指示器保持各自位置。");
    });
}
