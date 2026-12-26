// DKTabBarCollapse.xm — 底栏动态收缩：手势判定、收缩态点击穿透、收缩底板几何拦截与设置项。

#import "DKTabBarCollapse.h"
#import "DKGlassTabBar.h"
#import "DKGlassGuard.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKInfoAppearance.h"
#import "DKProgressOffset.h"
#import "DKRelatedBarOffset.h"
#import "DKTopBarAlpha.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "DouyinHeaders.h"

@interface _TtC5UIKit20_UITabBarPlatterView : UIView
@end

// 上滑累计到这个距离收缩，下滑累计到这个距离展开。
static const CGFloat kDKCollapseDistance = 48.0;
// 展开阈值不能太小：上滑起手向下漂移十几 pt 很常见，12pt 会误判方向并锁死本次手势。
static const CGFloat kDKExpandDistance = 32.0;
static const CGFloat kDKFlickProjection = 0.1;

static BOOL DKCollapseSupported(void) {
    return DKGlassOSAvailable() && UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
}

DKTabBarCollapseSide DKTabBarCollapseCurrentSide(void) {
    if (!DKCollapseSupported()) return DKTabBarCollapseSideOff;
    NSInteger value = DKPrefInteger(DKKeyGlassTabBarCollapse);
    if (value >= DKTabBarCollapseSideLeft && value <= DKTabBarCollapseSideCenter) {
        return (DKTabBarCollapseSide)value;
    }
    return DKTabBarCollapseSideOff;
}

#pragma mark - 上下滑判定

// 仅旁听触摸（不取消、不延迟），沿响应链向上识别可竖向滚动的 UIScrollView。
static void DKInfoNoteSwipeDirection(BOOL swipeUp);
static BOOL DKCollapseKeyboardVisible(void);
static BOOL DKCollapseCommentShowing(void);

@interface DKTabBarCollapsePanTarget : NSObject <UIGestureRecognizerDelegate>
@end

@implementation DKTabBarCollapsePanTarget {
    // 滑动中只记录待执行方向（1 上滑 / -1 下滑 / 0 无），松手才执行：
    // 手指还按着时触发底栏形变+全量刷新会堵主线程、打断抖音分页滚动（偶尔划不动）。
    NSInteger _pendingDirection;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (DKTabBarCollapseCurrentSide() == DKTabBarCollapseSideOff) return;
    if (pan.state == UIGestureRecognizerStateBegan) _pendingDirection = 0;
    if (pan.state == UIGestureRecognizerStateCancelled
        || pan.state == UIGestureRecognizerStateFailed) {
        _pendingDirection = 0;
        return;
    }
    BOOL ended = pan.state == UIGestureRecognizerStateEnded;
    if (pan.state != UIGestureRecognizerStateChanged && !ended) return;

    CGPoint translation = [pan translationInView:pan.view];
    if (fabs(translation.y) > fabs(translation.x)) {
        // 短促快滑移动距离不够也能翻页，松手时把速度折算成距离。
        CGFloat effectiveY = translation.y
            + (ended ? [pan velocityInView:pan.view].y * kDKFlickProjection : 0);
        if (effectiveY <= -kDKCollapseDistance) {
            _pendingDirection = 1;
        } else if (effectiveY >= kDKExpandDistance) {
            _pendingDirection = -1;
        } else if (ended) {
            // 松手以最终位移（含速度投影）为准：拖过阈值又拖回原位松手不执行旧方向。
            _pendingDirection = 0;
        }
    } else if (ended) {
        _pendingDirection = 0;
    }
    if (!ended || _pendingDirection == 0) return;
    BOOL swipeUp = _pendingDirection > 0;
    _pendingDirection = 0;
    DKInfoNoteSwipeDirection(swipeUp);
    DKGlassTabBarSetCollapsed(swipeUp);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // 动态收缩关闭、键盘弹起或评论面板打开时不判定方向，避免关了还贴边、面板里滚动误触发。
    if (DKTabBarCollapseCurrentSide() == DKTabBarCollapseSideOff
        || DKCollapseKeyboardVisible() || DKCollapseCommentShowing()) return NO;
    UIView *bar = DKGlassBarHostCurrent().superview;
    if (!bar.window || bar.isHidden || bar.alpha < 0.01 || [touch.view isDescendantOfView:bar]) return NO;

    for (UIView *view = touch.view; view; view = view.superview) {
        if (![view isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *scrollView = (UIScrollView *)view;
        if (scrollView.isScrollEnabled
            && (scrollView.alwaysBounceVertical
                || scrollView.contentSize.height > CGRectGetHeight(scrollView.bounds))) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

@end

static DKTabBarCollapsePanTarget *gPanTarget = nil;
static UIPanGestureRecognizer *gPan = nil;

void DKTabBarCollapseAttach(UIView *view) {
    if (gPan.view == view) return;
    if (!gPan) {
        gPanTarget = [[DKTabBarCollapsePanTarget alloc] init];
        gPan = [[UIPanGestureRecognizer alloc] initWithTarget:gPanTarget action:@selector(handlePan:)];
        gPan.delegate = gPanTarget;
        gPan.maximumNumberOfTouches = 1;
        gPan.cancelsTouchesInView = NO;
        gPan.delaysTouchesBegan = NO;
        gPan.delaysTouchesEnded = NO;
    }
    [view addGestureRecognizer:gPan];
}

void DKTabBarCollapseDetach(void) {
    [gPan.view removeGestureRecognizer:gPan];
}

#pragma mark - 闲置自动贴边与文案自动隐藏

// 闲置档位：0 关闭 / 1 一秒 / 2 三秒 / 3 五秒；未写入时默认三秒（仍需先开启动态收缩底栏）。
static NSTimeInterval DKAutoTuckDelay(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarAutoTuck];
    NSInteger choice = [value isKindOfClass:NSNumber.class] ? [value integerValue] : 2;
    switch (choice) {
        case 1: return 1.0;
        case 2: return 3.0;
        case 3: return 5.0;
        default: return 0;
    }
}

static BOOL gDKCollapsed = NO;
static BOOL gDKKeyboardVisible = NO;

static BOOL DKCollapseKeyboardVisible(void) {
    return gDKKeyboardVisible;
}
static NSTimer *gDKIdleTimer = nil;
static NSTimeInterval gDKLastTouchReset = 0;

#pragma mark - 贴边后文案下沉

// 「文案下沉高度」滑条值（0–100 pt，默认 0 不下沉）；底栏贴边收缩时才生效。
static CGFloat DKInfoSinkHeight(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarInfoSinkHeight];
    CGFloat height = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
    return MIN(100.0, MAX(0.0, height));
}

// 「文案左右位置」滑条值（-60–60 pt，默认 0，正数向右）；底栏贴边收缩时才生效。
static CGFloat DKInfoShiftX(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarInfoShiftX];
    CGFloat shift = [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
    return MIN(60.0, MAX(-60.0, shift));
}

// 下沉/左右量动画：当前值逐帧趋向目标，昵称文案、相关栏目、进度条与图片指示器统一施加，
// 保持彼此相对位置；与文案自动隐藏的 alpha 显隐互不干扰。
static CGFloat gDKSinkAmount = 0;
static CGFloat gDKSinkTarget = 0;
static CGFloat gDKShiftXAmount = 0;
static CGFloat gDKShiftXTarget = 0;
static CADisplayLink *gDKSinkLink = nil;

CGFloat DKTabBarCollapseSinkAmount(void) {
    return gDKSinkAmount;
}

CGFloat DKTabBarCollapseShiftXAmount(void) {
    return gDKShiftXAmount;
}

static void DKCollapseSinkRefreshAll(void) {
    DKInfoAppearanceRefresh();
    DKRelatedBarOffsetRefresh();
    DKProgressOffsetRefreshAll();
}

@interface DKTabBarSinkAnimator : NSObject
@end

@implementation DKTabBarSinkAnimator
- (void)step:(CADisplayLink *)link {
    CGFloat diffY = gDKSinkTarget - gDKSinkAmount;
    CGFloat diffX = gDKShiftXTarget - gDKShiftXAmount;
    if (fabs(diffY) < 0.5 && fabs(diffX) < 0.5) {
        gDKSinkAmount = gDKSinkTarget;
        gDKShiftXAmount = gDKShiftXTarget;
        [link invalidate];
        if (gDKSinkLink == link) gDKSinkLink = nil;
        // 只在到位帧全量刷新一遍把最终 transform 写下去。
        DKCollapseSinkRefreshAll();
        return;
    }
    // 与系统底栏形变接近的节奏：约 0.35 秒到位。
    // 动画期只推进数值，不每帧全量刷新（逐栈 layoutIfNeeded + 逐行 KVC）：
    // 那正好与松手后的分页减速、系统形变同帧竞争，是偶发划不动/掉帧的来源。
    // 代价是文案/相关栏/进度条在动画结束帧一次性落到终点，不再逐帧跟随下沉。
    gDKSinkAmount += diffY * 0.22;
    gDKShiftXAmount += diffX * 0.22;
}
@end

static DKTabBarSinkAnimator *gDKSinkAnimator = nil;

// 贴边/展开或滑条改动时调用：目标为贴边时的滑条值、展开时 0，动画过渡并刷新底部元素。
static void DKCollapseSinkAnimateToTarget(void) {
    gDKSinkTarget = gDKCollapsed ? DKInfoSinkHeight() : 0;
    gDKShiftXTarget = gDKCollapsed ? DKInfoShiftX() : 0;
    if (fabs(gDKSinkTarget - gDKSinkAmount) < 0.5 && fabs(gDKShiftXTarget - gDKShiftXAmount) < 0.5) {
        gDKSinkAmount = gDKSinkTarget;
        gDKShiftXAmount = gDKShiftXTarget;
        // 已到位就先停掉可能还在跑的 link，避免它下一帧又刷新一遍。
        [gDKSinkLink invalidate];
        gDKSinkLink = nil;
        DKCollapseSinkRefreshAll();
        return;
    }
    if (!gDKSinkAnimator) gDKSinkAnimator = [[DKTabBarSinkAnimator alloc] init];
    if (!gDKSinkLink) {
        gDKSinkLink = [CADisplayLink displayLinkWithTarget:gDKSinkAnimator selector:@selector(step:)];
        [gDKSinkLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
}

#pragma mark - 名称文案显示设定秒数后自动隐藏

// 名称、文案、底部相关栏目、进度条与图片指示器共用一个显隐计时：
// 上滑切下一个时一直隐藏不出现；下滑回上一个或手动展开底栏时显示，满设定秒数后淡出隐藏；普通触摸不重新显示。
// 档位：0 关闭 / 1 一秒 / 2 三秒 / 3 五秒，默认三秒，不跟随闲置贴边档位。
// 「关闭」不是一直显示，而是把这组元素永久隐藏、完全不出现（切视频也不闪现）；
// 切回任一秒数档后恢复显示并重新计时。
// 迁移：新 key 未写入时看旧开关 key，旧开关写入关对应关闭，开或未写入对应三秒。
static NSInteger DKInfoAutoHideChoice(void) {
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarInfoAutoHideDuration];
    if ([stored isKindOfClass:NSNumber.class]) return stored.integerValue;
    NSNumber *legacy = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarInfoAutoHide];
    if ([legacy isKindOfClass:NSNumber.class] && !legacy.boolValue) return 0;
    return 2;
}

static NSTimeInterval DKInfoAutoHideDelay(void) {
    switch (DKInfoAutoHideChoice()) {
        case 1: return 1.0;
        case 2: return 3.0;
        case 3: return 5.0;
        default: return 0;
    }
}

static BOOL DKInfoAutoHideEnabled(void) {
    return DKInfoAutoHideDelay() > 0;
}

// 「关闭」档 = 永久隐藏：这组元素完全不出现，切换视频、展开底栏都不重新显示。
static BOOL DKInfoPermanentlyHidden(void) {
    return DKInfoAutoHideChoice() == 0;
}
static BOOL gDKInfoHidden = NO;
// 最近一次滑动方向：上滑切下一个时文案一直隐藏；下滑回上一个时显示设定秒数。
static BOOL gDKInfoSwipeUp = NO;
static NSTimer *gDKInfoTimer = nil;
// 面板/键盘遮挡时推迟隐藏的次数上限：抖音常驻 presentedViewController 会让推迟无限循环、文案永远藏不住，封顶后强制隐藏。
static NSInteger gDKInfoHideDeferrals = 0;
static __weak AWEPlayInteractionViewController *gDKCurrentInteraction = nil;

static BOOL DKCollapseCommentShowing(void) {
    return gDKCurrentInteraction && [gDKCurrentInteraction isCommentVCShowing];
}
static __weak AWEPlayInteractionViewController *gDKLastShownInteraction = nil;
static NSTimeInterval gDKLastShownTime = 0;

static BOOL DKAutoTuckBlockedByOverlay(void);

// 被自动隐藏的视图上保存隐藏前的 alpha 与 userInteractionEnabled；alpha 关联值存在即表示正被我们隐藏。
static char kDKCollapseHideAlphaKey;
static char kDKCollapseHideInteractionKey;

static void DKCollapseFadeTo(UIView *view, CGFloat alpha) {
    if (!view.window) {
        view.alpha = alpha;
        return;
    }
    [UIView animateWithDuration:0.3 delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ view.alpha = alpha; }
                     completion:nil];
}

void DKTabBarCollapseRestoreHide(UIView *view) {
    if (!view) return;
    NSNumber *savedAlpha = objc_getAssociatedObject(view, &kDKCollapseHideAlphaKey);
    if (!savedAlpha) return;
    NSNumber *savedInteraction = objc_getAssociatedObject(view, &kDKCollapseHideInteractionKey);
    objc_setAssociatedObject(view, &kDKCollapseHideAlphaKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(view, &kDKCollapseHideInteractionKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    view.userInteractionEnabled = savedInteraction ? savedInteraction.boolValue : YES;
    // 恢复保存值本身：抖音本来透明的元素恢复后仍透明，不强制写 1 变常驻可见。
    DKCollapseFadeTo(view, savedAlpha.doubleValue);
}

void DKTabBarCollapseApplyInfoVisibility(UIView *view) {
    if (!view) return;
    // 文案自动隐藏仅 iPhone 可用；不支持的设备不压任何元素（含顶栏），避免无设置入口却永久隐藏。
    if (!DKCollapseSupported()) {
        DKTabBarCollapseRestoreHide(view);
        return;
    }
    BOOL permanentlyHidden = DKInfoPermanentlyHidden();
    if (!permanentlyHidden && (!gDKInfoHidden || !DKInfoAutoHideEnabled())) {
        DKTabBarCollapseRestoreHide(view);
        return;
    }
    if (!objc_getAssociatedObject(view, &kDKCollapseHideAlphaKey)) {
        objc_setAssociatedObject(view, &kDKCollapseHideAlphaKey, @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, &kDKCollapseHideInteractionKey, @(view.userInteractionEnabled),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.userInteractionEnabled = NO;
        // 永久隐藏直接压到 0 不淡出：新视频的视图首次布局就被拦住，不闪现；
        // 定时隐藏保留淡出效果。
        if (permanentlyHidden) {
            [view.layer removeAllAnimations];
            view.alpha = 0;
        } else {
            DKCollapseFadeTo(view, 0);
        }
    } else {
        // 隐藏期无条件重申：抖音可能只把 alpha 或 userInteractionEnabled 单独写回，
        // 只查 alpha 会留下看不见但挡点击的元素；先停动画防淡入动画把 alpha 写回。
        if (view.alpha > 0.01) [view.layer removeAllAnimations];
        view.alpha = 0;
        view.userInteractionEnabled = NO;
    }
}

static void DKInfoRefreshAllNow(void) {
    DKInfoAppearanceRefresh();
    DKRelatedBarOffsetRefresh();
    DKProgressOffsetRefreshAll();
    // 顶栏（频道栏/搜索等）跟文案同步隐藏/显示，共用同一状态与计时。
    DKTopBarInfoVisibilityRefresh();
}

// 全量刷新合并到下一 runloop 执行：松手 Ended、底栏形变回调、计时器到点常在同一帧
// 连环触发 DKInfoRefreshAll，同步逐栈 layoutIfNeeded 正好压在分页滚动减速起点，
// 是偶发划不动的来源。状态（显隐标志/计时/收缩）仍同步更新，只有重活延后一帧；
// 同一帧内多次请求只刷一遍。永久隐藏不靠这里压 alpha（布局回调里直接压），延后不闪现。
static BOOL gDKInfoRefreshPending = NO;
static void DKInfoRefreshAll(void) {
    if (gDKInfoRefreshPending) return;
    gDKInfoRefreshPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        gDKInfoRefreshPending = NO;
        DKInfoRefreshAllNow();
    });
}

static void DKInfoScheduleHide(void) {
    [gDKInfoTimer invalidate];
    gDKInfoTimer = nil;
    NSTimeInterval delay = DKInfoAutoHideDelay();
    if (delay <= 0) return;
    gDKInfoTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO
                                                       block:^(__unused NSTimer *timer) {
        gDKInfoTimer = nil;
        if (!DKInfoAutoHideEnabled()) return;
        // 键盘弹起、评论/分享面板打开期间不隐藏：推迟一个完整设定周期再检查，
        // 面板关闭后最多再显示约一个设定周期才隐藏。
        if ((DKAutoTuckBlockedByOverlay()
            || (gDKCurrentInteraction && [gDKCurrentInteraction isCommentVCShowing]))
            && gDKInfoHideDeferrals < 2) {
            gDKInfoHideDeferrals++;
            DKInfoScheduleHide();
            return;
        }
        gDKInfoHideDeferrals = 0;
        gDKInfoHidden = YES;
        DKInfoRefreshAll();
    }];
}

// 显示名称文案并按设定秒数重新计时：切换视频、手动展开底栏时调用。
// 选「关闭」时不显示：保持永久隐藏，只刷新一遍把新视频的元素压住，不计时。
static void DKInfoShowForDuration(void) {
    gDKInfoHideDeferrals = 0;
    if (DKInfoPermanentlyHidden()) {
        [gDKInfoTimer invalidate];
        gDKInfoTimer = nil;
        gDKInfoHidden = YES;
        DKInfoRefreshAll();
        return;
    }
    gDKInfoHidden = NO;
    DKInfoRefreshAll();
    DKInfoScheduleHide();
}

// 上滑切下一个：立即隐藏且不计时，后续一直上滑就一直隐藏，直到下滑才重新显示。
static void DKInfoHideUntilSwipeDown(void) {
    [gDKInfoTimer invalidate];
    gDKInfoTimer = nil;
    gDKInfoHidden = YES;
    DKInfoRefreshAll();
}

static void DKInfoNoteSwipeDirection(BOOL swipeUp) {
    gDKInfoSwipeUp = swipeUp;
    if (DKInfoPermanentlyHidden()) return;
    if (swipeUp) {
        DKInfoHideUntilSwipeDown();
    } else {
        DKInfoShowForDuration();
    }
}

// 档位变化：选「关闭」时立即永久隐藏并取消计时；选任一秒数时先显示，满设定秒数后隐藏。
static void DKInfoAutoHideSettingChanged(void) {
    if (DKInfoAutoHideEnabled()) {
        DKInfoShowForDuration();
    } else {
        [gDKInfoTimer invalidate];
        gDKInfoTimer = nil;
        gDKInfoHidden = YES;
        DKInfoRefreshAll();
    }
}

// 新视频成为当前（交互控制器 isDisplaying 且非预加载）时重新显示并计时；
// 同一控制器短时间内重复通知（评论返回等）只计一次，刷走再刷回则重新计。
static void DKInfoNoteCurrentInteraction(AWEPlayInteractionViewController *controller) {
    if (!controller.isDisplaying || controller.isPreload) return;
    gDKCurrentInteraction = controller;
    NSTimeInterval now = CACurrentMediaTime();
    if (controller == gDKLastShownInteraction && now - gDKLastShownTime < 1.0) return;
    gDKLastShownInteraction = controller;
    gDKLastShownTime = now;
    if (gDKInfoSwipeUp && !DKInfoPermanentlyHidden()) {
        DKInfoHideUntilSwipeDown();
    } else {
        DKInfoShowForDuration();
    }
}

static BOOL DKAutoTuckBarVisible(void) {
    UIView *bar = DKGlassBarHostCurrent().superview;
    return bar.window && !bar.isHidden && bar.alpha > 0.01;
}

// 评论、分享等以模态呈现的面板打开时不自动贴边；键盘弹起（聊天/评论输入）时同样跳过。
static BOOL DKAutoTuckBlockedByOverlay(void) {
    if (gDKKeyboardVisible) return YES;
    UIView *bar = DKGlassBarHostCurrent().superview;
    UIViewController *root = bar.window.rootViewController;
    return root.presentedViewController != nil;
}

static void DKAutoTuckSchedule(void);

// 面板遮挡推迟次数上限：抖音常驻 presentedViewController 会让推迟无限循环、贴边永远不触发。
static NSInteger gDKAutoTuckDeferrals = 0;

static void DKAutoTuckFire(void) {
    gDKIdleTimer = nil;
    if (gDKCollapsed || DKAutoTuckDelay() <= 0 || DKTabBarCollapseCurrentSide() == DKTabBarCollapseSideOff
        || !DKGlassTabBarActive()) return;
    // 底栏被抖音隐藏（清屏、聊天页等）或有面板/键盘时不收，重新等一个完整闲置周期；
    // 键盘是硬阻挡不封顶，面板判定封顶 3 次后只看键盘与底栏可见。
    BOOL barVisible = DKAutoTuckBarVisible();
    BOOL blocked = !barVisible
        || (DKAutoTuckBlockedByOverlay()
            && (gDKKeyboardVisible || gDKAutoTuckDeferrals < 3));
    if (!barVisible) gDKAutoTuckDeferrals = 0;
    if (blocked) {
        // 键盘硬阻挡不计数，避免污染面板封顶。
        if (!gDKKeyboardVisible) gDKAutoTuckDeferrals++;
        DKAutoTuckSchedule();
        return;
    }
    gDKAutoTuckDeferrals = 0;
    DKGlassTabBarSetCollapsed(YES);
}

static void DKAutoTuckSchedule(void) {
    [gDKIdleTimer invalidate];
    gDKIdleTimer = nil;
    NSTimeInterval delay = DKAutoTuckDelay();
    if (delay <= 0 || gDKCollapsed || DKTabBarCollapseCurrentSide() == DKTabBarCollapseSideOff
        || !DKCollapseSupported()) return;
    gDKIdleTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO
                                                     block:^(__unused NSTimer *timer) { DKAutoTuckFire(); }];
}

// 任意触摸都算活动：重置闲置计时。滑动时触摸事件很密，节流到 0.25 秒一次。
static void DKAutoTuckNoteActivity(void) {
    if (gDKCollapsed || DKAutoTuckDelay() <= 0) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - gDKLastTouchReset < 0.25) return;
    gDKLastTouchReset = now;
    gDKAutoTuckDeferrals = 0;
    DKAutoTuckSchedule();
}

void DKTabBarCollapseStateDidChange(BOOL collapsed) {
    gDKCollapsed = collapsed;
    if (collapsed) {
        [gDKIdleTimer invalidate];
        gDKIdleTimer = nil;
        // 贴边时昵称文案、相关栏目与进度条按滑条高度下沉。
        DKCollapseSinkAnimateToTarget();
    } else {
        DKAutoTuckSchedule();
        // 展开（下滑或点圆键）后清掉上滑状态，避免切下一条时文案立刻被隐藏。
        gDKInfoSwipeUp = NO;
        // 展开时下沉量回到 0，名称文案重新显示设定秒数，方便主动查看。
        DKCollapseSinkAnimateToTarget();
        DKInfoShowForDuration();
    }
}


#pragma mark - Hook

%group DKTabBarCollapseHooks

// 收缩后只有圆键接收触摸，其余位置交给底栏下方的内容。圆键可能在 UITabBar 之外，直接问它。
// 抖音隐藏底栏（如清屏）时按 UIView 默认规则不接收触摸，避免看不见的圆键挡住下方按钮。
%hook AWENormalModeTabBar

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *circle = DKGlassTabBarCollapsedHitView();
    if (!circle || self.isHidden || self.alpha <= 0.01 || !self.userInteractionEnabled) return %orig;
    return [circle hitTest:[self convertPoint:point toView:circle] withEvent:event];
}

%end

%hook _TtC5UIKit20_UITabBarPlatterView

// 收缩底板的尺寸与位置由 UIKit 按内部常量写入，这里换成实际值，系统形变以它为终点。
- (void)setBounds:(CGRect)bounds {
    if (self == DKGlassTabBarCollapsePlatter()) bounds.size = DKGlassTabBarCollapseFrame().size;
    %orig(bounds);
}

- (void)setCenter:(CGPoint)center {
    if (self == DKGlassTabBarCollapsePlatter()) {
        CGRect frame = DKGlassTabBarCollapseFrame();
        center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    }
    %orig(center);
}

- (void)setFrame:(CGRect)frame {
    %orig(self == DKGlassTabBarCollapsePlatter() ? DKGlassTabBarCollapseFrame() : frame);
}

// 系统展开时先显示胶囊再开始形变，收缩过程不会显示胶囊。
- (void)setHidden:(BOOL)hidden {
    %orig;
    if (!hidden) DKGlassTabBarPlatterDidShow(self);
}

%end

// 切换视频信号：新一条的播放交互控制器变为正在显示且非预加载。
%hook AWEPlayInteractionViewController

- (void)setIsDisplaying:(BOOL)isDisplaying {
    %orig;
    if (isDisplaying) DKInfoNoteCurrentInteraction(self);
}

- (void)setIsPreload:(BOOL)isPreload {
    %orig;
    if (!isPreload) DKInfoNoteCurrentInteraction(self);
}

%end

// 旁听全部触摸给闲置计时续命，不拦截、不改动事件本身；普通触摸不重新显示文案。
%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    %orig;
    if (event.type != UIEventTypeTouches) return;
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseBegan || touch.phase == UITouchPhaseMoved) {
            DKAutoTuckNoteActivity();
            break;
        }
    }
}

%end

%end

#pragma mark - 设置项注册

%ctor {
    DKSettingsRegister(DKKeyGlassTabBarCollapse, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeChoice(DKKeyGlassTabBarCollapse, @"动态收缩底栏",
                                                 @[ @"关闭", @"左侧", @"右侧", @"中间" ]);
        DKSettingsOnChange(item, ^{ DKGlassTabBarRefresh(); });
        return DKSettingsWithInfo(item,
            @"上滑时底栏收缩为一颗系统圆键，可选左侧、右侧或屏幕水平中心。"
            @"圆键显示当前页面的图标，略微下滑或点圆键展开。"
            @"收缩后圆键以外的位置不拦截点击，拍摄键一起隐藏。需开启「悬浮玻璃底栏」，仅 iPhone 可用。");
    });

    DKSettingsRegister(DKKeyGlassTabBarAutoTuck, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeChoiceWithDefault(DKKeyGlassTabBarAutoTuck, @"闲置自动贴边",
            @[ @"关闭", @"1秒", @"3秒", @"5秒" ], 2);
        DKSettingsOnChange(item, ^{ DKAutoTuckSchedule(); });
        return DKSettingsWithInfo(item,
            @"底栏展开后闲置到设定秒数，自动收缩贴边为圆键；触摸、滑动或点圆键展开都会重新计时。"
            @"键盘弹起、评论等面板打开或底栏被隐藏时不自动收缩。需开启「动态收缩底栏」，仅 iPhone 可用。");
    });

    DKSettingsRegister(DKKeyGlassTabBarInfoAutoHideDuration, ^AWESettingItemModel *{
        // 默认档位含旧开关迁移：旧开关关对应关闭，其余对应 3 秒。
        AWESettingItemModel *item = DKMakeChoiceWithDefault(DKKeyGlassTabBarInfoAutoHideDuration, @"文案自动隐藏",
            @[ @"关闭", @"1秒", @"3秒", @"5秒" ], DKInfoAutoHideChoice());
        DKSettingsOnChange(item, ^{ DKInfoAutoHideSettingChanged(); });
        return DKSettingsWithInfo(item,
            @"每次切换视频时，名称、文案、底部相关栏目、进度条、图片指示器与顶部频道栏先显示设定秒数，然后自动隐藏；"
            @"展开底栏时也会重新显示设定秒数。键盘弹起、评论等面板打开期间不隐藏。选关闭后这些元素永久隐藏，不再出现。仅 iPhone 可用。");
    });

    DKSettingsRegister(DKKeyGlassTabBarInfoSinkHeight, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeUnitSlider(DKKeyGlassTabBarInfoSinkHeight, @"文案下沉高度",
            @"下沉：0 pt 为不下沉。", 0, 100, 0, @" pt",
            ^(__unused NSInteger value) { DKCollapseSinkAnimateToTarget(); });
        return DKSettingsWithInfo(item,
            @"底栏贴边收缩时，昵称、文案、时间、归属地、底部相关栏目与进度条一起向下沉设定高度；"
            @"底栏展开时恢复原位。0 为不下沉。需开启「动态收缩底栏」，仅 iPhone 可用。");
    });

    DKSettingsRegister(DKKeyGlassTabBarInfoShiftX, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeUnitSlider(DKKeyGlassTabBarInfoShiftX, @"文案左右位置",
            @"左右：0 pt 为原位，正数向右、负数向左。", -60, 60, 0, @" pt",
            ^(__unused NSInteger value) { DKCollapseSinkAnimateToTarget(); });
        return DKSettingsWithInfo(item,
            @"底栏贴边收缩时，昵称、文案、时间、归属地、底部相关栏目与进度条一起左右移动设定距离；"
            @"底栏展开时恢复原位。0 为原位。需开启「动态收缩底栏」，仅 iPhone 可用。");
    });


    if (DKCollapseSupported()) {
        %init(DKTabBarCollapseHooks);
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:UIKeyboardWillShowNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) { gDKKeyboardVisible = YES; }];
        [center addObserverForName:UIKeyboardWillHideNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) {
                            gDKKeyboardVisible = NO;
                            DKAutoTuckSchedule();
                        }];
        [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(__unused NSNotification *note) { DKAutoTuckSchedule(); }];
        DKAutoTuckSchedule();
        // 首条视频同样显示设定秒数后隐藏；若切换信号先到会重新计时。
        // 启动时已选「关闭」则从一开始就永久隐藏，首条视频也不闪现。
        if (DKInfoPermanentlyHidden()) gDKInfoHidden = YES;
        DKInfoScheduleHide();
    }
}
