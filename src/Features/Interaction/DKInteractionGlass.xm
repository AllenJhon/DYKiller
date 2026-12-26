// DKInteractionGlass.xm — 右侧互动按钮液态玻璃底：半透明毛玻璃、圆角胶囊、高光边缘。
// 玻璃垫在按钮内容下方且不参与 hit-test；逐行缩放/整栈平移由 DKInteractionAppearance 负责，
// 本模块只写玻璃自身 frame，不碰行与整栈 transform，避免单槽基线冲突。

#import "DKInteractionGlass.h"
#import "DouyinHeaders.h"
#import "DKGlassFlexView.h"
#import "DKGlassGuard.h"
#import "DKKeys.h"
#import "DKUtils.h"

#import <objc/runtime.h>

static const void *kDKInteractionGlassKey = &kDKInteractionGlassKey;
// 已挂玻璃的目标弱表：开关关闭时直接摘除全部，不必为找玻璃再全量递归识别。
static NSHashTable<UIView *> *gDKInteractionGlassTargets = nil;
static const void *kDKInteractionGlassStateKey = &kDKInteractionGlassStateKey;

#pragma mark - 右侧栈识别（与 DKInteractionAppearance 同判据）

static BOOL DKGlassIsClass(UIView *view, NSString *className) {
    Class cls = NSClassFromString(className);
    return cls && [view isKindOfClass:cls];
}

static BOOL DKGlassContainsClass(UIView *view, NSString *className) {
    if (!view) return NO;
    if (DKGlassIsClass(view, className)) return YES;
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:DKGlassFlexView.class]) continue;
        if (DKGlassContainsClass(subview, className)) return YES;
    }
    return NO;
}

static NSUInteger DKGlassCountClass(UIView *view, NSString *className) {
    if (!view) return 0;
    NSUInteger count = DKGlassIsClass(view, className) ? 1 : 0;
    for (UIView *subview in view.subviews) {
        if ([subview isKindOfClass:DKGlassFlexView.class]) continue;
        count += DKGlassCountClass(subview, className);
    }
    return count;
}

static BOOL DKGlassIsRightStack(AWEElementStackView *stack) {
    if (!stack || !DKPlayInteractionControllerForView(stack)) return NO;
    if ([stack.accessibilityLabel isEqualToString:@"right"]) return YES;
    if (DKGlassContainsClass(stack, @"AWEPlayInteractionUserProfileContainerView")) return YES;
    if (DKGlassContainsClass(stack, @"AWEPlayInteractionListenFeedView")) return YES;
    NSUInteger buttons = DKGlassCountClass(stack, @"AWEFeedVideoButton");
    BOOL hasLeftAnchor = DKGlassContainsClass(stack, @"AWEFeedAnchorContainerView");
    return buttons >= 2 && !hasLeftAnchor;
}

static void DKGlassCollect(UIView *root, NSString *className, NSMutableArray<UIView *> *result) {
    if (!root) return;
    if (DKGlassIsClass(root, className)) [result addObject:root];
    for (UIView *subview in root.subviews) {
        if ([subview isKindOfClass:DKGlassFlexView.class]) continue;
        DKGlassCollect(subview, className, result);
    }
}

#pragma mark - 玻璃底应用

static BOOL DKInteractionGlassEnabled(void) {
    return DKGlassOSAvailable() && DKPrefBool(DKKeyInteractionGlass);
}

// 头像容器含下方关注/私信小圆标，玻璃只垫顶部圆形头像区；普通按钮垫整个 bounds 的胶囊。
static CGRect DKGlassFrameForTarget(UIView *target, BOOL avatar) {
    CGRect bounds = target.bounds;
    if (avatar) {
        CGFloat side = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
        return CGRectMake(CGRectGetMidX(bounds) - side / 2.0, CGRectGetMinY(bounds), side, side);
    }
    return CGRectInset(bounds, 2.0, 2.0);
}

static void DKGlassRemoveFromTarget(UIView *target) {
    [gDKInteractionGlassTargets removeObject:target];
    DKGlassFlexView *glass = objc_getAssociatedObject(target, kDKInteractionGlassKey);
    if (!glass) return;
    [glass removeFromSuperview];
    objc_setAssociatedObject(target, kDKInteractionGlassKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void DKGlassApplyToTarget(UIView *target, BOOL avatar, BOOL enabled) API_AVAILABLE(ios(26.0)) {
    if (!target) return;
    // bounds 太小（复用瞬间）时内缩 2pt 会产生负宽高/负圆角，直接摘除跳过。
    if (!enabled || CGRectGetWidth(target.bounds) <= 4.0 || CGRectGetHeight(target.bounds) <= 4.0) {
        DKGlassRemoveFromTarget(target);
        return;
    }

    if (!gDKInteractionGlassTargets) {
        gDKInteractionGlassTargets = [NSHashTable weakObjectsHashTable];
    }
    [gDKInteractionGlassTargets addObject:target];
    DKGlassFlexView *glass = objc_getAssociatedObject(target, kDKInteractionGlassKey);
    BOOL fresh = glass == nil;
    if (fresh) {
        glass = [[DKGlassFlexView alloc] initWithEffect:nil];
        glass.userInteractionEnabled = NO;
        glass.flexSourceView = target;
        objc_setAssociatedObject(target, kDKInteractionGlassKey, glass, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 复用时玻璃可能残留在旧父视图，先摘下再垫到当前目标内容下方。
    if (glass.superview != target) {
        [glass removeFromSuperview];
        [target insertSubview:glass atIndex:0];
    } else if (target.subviews.firstObject != glass) {
        [target sendSubviewToBack:glass];
    }

    CGRect frame = DKGlassFrameForTarget(target, avatar);
    if (!CGRectEqualToRect(glass.frame, frame)) glass.frame = frame;
    CGFloat radius = MIN(CGRectGetWidth(frame), CGRectGetHeight(frame)) / 2.0;
    glass.layer.cornerRadius = radius;
    glass.layer.masksToBounds = YES;
    glass.layer.borderWidth = 0.5;
    glass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;

    UIUserInterfaceStyle style = target.traitCollection.userInterfaceStyle;
    NSString *want = [NSString stringWithFormat:@"regular|%ld", (long)style];
    UIGlassEffect *current = [glass.effect isKindOfClass:UIGlassEffect.class]
        ? (UIGlassEffect *)glass.effect : nil;
    if (!current || ![objc_getAssociatedObject(glass, kDKInteractionGlassStateKey) isEqualToString:want]) {
        UIGlassEffect *effect = [UIGlassEffect effectWithStyle:UIGlassEffectStyleRegular];
        effect.interactive = YES;
        void (^install)(void) = ^{ glass.effect = effect; };
        if (fresh) [UIView animateWithDuration:0.25 animations:install];
        else install();
        objc_setAssociatedObject(glass, kDKInteractionGlassStateKey, want, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}

void DKInteractionGlassApplyStack(AWEElementStackView *stack) {
    BOOL enabled = DKInteractionGlassEnabled();
    if (!enabled) {
        // 关闭时只摘已挂玻璃就返回，不做右侧识别/按钮收集递归（布局热路径）。
        if (gDKInteractionGlassTargets.count == 0) return;
        for (UIView *target in gDKInteractionGlassTargets.allObjects) {
            DKGlassRemoveFromTarget(target);
        }
        return;
    }
    if (!DKGlassIsRightStack(stack)) return;

    NSMutableArray<UIView *> *buttons = [NSMutableArray array];
    DKGlassCollect(stack, @"AWEFeedVideoButton", buttons);
    BOOL buttonsVisible = DKPrefDisplayMode(DKKeyInteractionDisplay) == DKDisplayModeShow;
    for (UIView *button in buttons) {
        if (@available(iOS 26.0, *)) DKGlassApplyToTarget(button, NO, enabled && buttonsVisible);
        else DKGlassRemoveFromTarget(button);
    }

    NSMutableArray<UIView *> *avatars = [NSMutableArray array];
    DKGlassCollect(stack, @"AWEPlayInteractionUserProfileContainerView", avatars);
    BOOL avatarVisible = DKPrefDisplayMode(DKKeyAvatarDisplay) == DKDisplayModeShow;
    for (UIView *avatar in avatars) {
        if (@available(iOS 26.0, *)) DKGlassApplyToTarget(avatar, YES, enabled && avatarVisible);
        else DKGlassRemoveFromTarget(avatar);
    }
}

#pragma mark - Hook

%hook AWEElementStackView

- (void)layoutSubviews {
    %orig;
    DKInteractionGlassApplyStack(self);
}

%end

%ctor {
    if (DKGlassOSAvailable()) %init;
}
