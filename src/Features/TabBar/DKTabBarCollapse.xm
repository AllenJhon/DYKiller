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
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import "DouyinHeaders.h"

@interface _TtC5UIKit20_UITabBarPlatterView : UIView
@end

// 上滑累计到这个距离收缩，下滑累计到这个距离展开。
static const CGFloat kDKCollapseDistance = 48.0;
static const CGFloat kDKExpandDistance = 12.0;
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
@interface DKTabBarCollapsePanTarget : NSObject <UIGestureRecognizerDelegate>
@end

@implementation DKTabBarCollapsePanTarget {
    BOOL _fired;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan) _fired = NO;
    BOOL ended = pan.state == UIGestureRecognizerStateEnded;
    if ((pan.state != UIGestureRecognizerStateChanged && !ended) || _fired) return;

    CGPoint translation = [pan translationInView:pan.view];
    if (fabs(translation.y) <= fabs(translation.x)) return;
    // 短促快滑移动距离不够也能翻页，松手时把速度折算成距离。
    if (ended) translation.y += [pan velocityInView:pan.view].y * kDKFlickProjection;
    if (translation.y <= -kDKCollapseDistance) {
        _fired = YES;
        DKGlassTabBarSetCollapsed(YES);
    } else if (translation.y >= kDKExpandDistance) {
        _fired = YES;
        DKGlassTabBarSetCollapsed(NO);
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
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
static NSTimer *gDKIdleTimer = nil;
static NSTimeInterval gDKLastTouchReset = 0;

#pragma mark - 名称文案显示 3 秒后自动隐藏

// 名称、文案、底部相关栏目、进度条与图片指示器共用一个显隐计时：
// 切换到新视频或手动展开底栏时显示，满 3 秒后淡出隐藏；普通触摸不重新显示。
// 3 秒为固定值，不跟随闲置贴边档位。
static const NSTimeInterval kDKInfoShowDuration = 3.0;

// 「文案自动隐藏」开关：未写入时默认开，与设置项的默认显示一致。
static BOOL DKInfoAutoHideEnabled(void) {
    NSNumber *stored = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarInfoAutoHide];
    return [stored isKindOfClass:NSNumber.class] ? stored.boolValue : YES;
}
static BOOL gDKInfoHidden = NO;
static NSTimer *gDKInfoTimer = nil;
static __weak AWEPlayInteractionViewController *gDKCurrentInteraction = nil;
static __weak AWEPlayInteractionViewController *gDKLastShownInteraction = nil;
static NSInteger gDKInfoPostpones = 0;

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
    DKCollapseFadeTo(view, savedAlpha.doubleValue);
}

void DKTabBarCollapseApplyInfoVisibility(UIView *view) {
    if (!view) return;
    if (!gDKInfoHidden || !DKInfoAutoHideEnabled()) {
        DKTabBarCollapseRestoreHide(view);
        return;
    }
    if (!objc_getAssociatedObject(view, &kDKCollapseHideAlphaKey)) {
        objc_setAssociatedObject(view, &kDKCollapseHideAlphaKey, @(view.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(view, &kDKCollapseHideInteractionKey, @(view.userInteractionEnabled),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.userInteractionEnabled = NO;
        DKCollapseFadeTo(view, 0);
    } else if (view.alpha > 0.01) {
        // 刷视频复用或抖音重排时可能把 alpha 写回，隐藏期直接压住，避免闪现。
        view.alpha = 0;
        view.userInteractionEnabled = NO;
    }
}

static void DKInfoRefreshAll(void) {
    DKInfoAppearanceRefresh();
    DKRelatedBarOffsetRefresh();
    DKProgressOffsetRefreshAll();
}

static void DKInfoScheduleHide(void) {
    [gDKInfoTimer invalidate];
    gDKInfoTimer = nil;
    if (!DKInfoAutoHideEnabled()) return;
    // 通用模式计时：滑动等 tracking 期间也照常到点，不被 runloop 模式拖住。
    gDKInfoTimer = [NSTimer timerWithTimeInterval:kDKInfoShowDuration repeats:NO
                                            block:^(__unused NSTimer *timer) {
        gDKInfoTimer = nil;
        if (!DKInfoAutoHideEnabled()) return;
        // 键盘弹起期间不隐藏；评论/分享面板打开期间推迟再检查，但最多推迟 3 次，
        // 避免守卫误判（面板状态卡住）时永远不隐藏。
        BOOL panelShowing = DKAutoTuckBlockedByOverlay()
            || (gDKCurrentInteraction && [gDKCurrentInteraction isCommentVCShowing]);
        if (gDKKeyboardVisible || (panelShowing && gDKInfoPostpones < 3)) {
            gDKInfoPostpones++;
            DKInfoScheduleHide();
            return;
        }
        gDKInfoPostpones = 0;
        gDKInfoHidden = YES;
        DKInfoRefreshAll();
    }];
    [NSRunLoop.mainRunLoop addTimer:gDKInfoTimer forMode:NSRunLoopCommonModes];
}

// 显示名称文案并重新计 3 秒：切换视频、手动展开底栏时调用。开关关时只恢复显示，不计时。
static void DKInfoShowForDuration(void) {
    gDKInfoHidden = NO;
    gDKInfoPostpones = 0;
    DKInfoRefreshAll();
    DKInfoScheduleHide();
}

// 开关变化：关时立即恢复显示并取消计时；重新打开时先显示，满 3 秒后隐藏。
static void DKInfoAutoHideSettingChanged(void) {
    if (DKInfoAutoHideEnabled()) {
        DKInfoShowForDuration();
    } else {
        [gDKInfoTimer invalidate];
        gDKInfoTimer = nil;
        gDKInfoHidden = NO;
        DKInfoRefreshAll();
    }
}

// 新视频成为当前（交互控制器 isDisplaying 且非预加载）时重新显示并计时；
// 同一控制器重复通知（循环播放、评论返回、布局补报等）不重置计时，
// 直到它停止显示后再次成为当前（刷走再刷回）才重新计。
void DKTabBarCollapseNoteCurrentInteraction(UIViewController *controller) {
    AWEPlayInteractionViewController *interaction = (AWEPlayInteractionViewController *)controller;
    if (!interaction.isDisplaying || interaction.isPreload) return;
    gDKCurrentInteraction = interaction;
    if (interaction == gDKLastShownInteraction) return;
    gDKLastShownInteraction = interaction;
    DKInfoShowForDuration();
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

static void DKAutoTuckFire(void) {
    gDKIdleTimer = nil;
    if (gDKCollapsed || DKAutoTuckDelay() <= 0 || DKTabBarCollapseCurrentSide() == DKTabBarCollapseSideOff
        || !DKGlassTabBarActive()) return;
    // 底栏被抖音隐藏（清屏、聊天页等）或有面板/键盘时不收，重新等一个完整闲置周期。
    if (!DKAutoTuckBarVisible() || DKAutoTuckBlockedByOverlay()) {
        DKAutoTuckSchedule();
        return;
    }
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
    DKAutoTuckSchedule();
}

void DKTabBarCollapseStateDidChange(BOOL collapsed) {
    gDKCollapsed = collapsed;
    if (collapsed) {
        [gDKIdleTimer invalidate];
        gDKIdleTimer = nil;
    } else {
        DKAutoTuckSchedule();
        // 手动展开底栏时名称文案重新显示 3 秒，方便主动查看。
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
    if (isDisplaying) {
        DKTabBarCollapseNoteCurrentInteraction(self);
    } else if (self == gDKLastShownInteraction) {
        // 刷走后清掉记录，刷回同一条时重新显示计 3 秒。
        gDKLastShownInteraction = nil;
    }
}

- (void)setIsPreload:(BOOL)isPreload {
    %orig;
    if (!isPreload) DKTabBarCollapseNoteCurrentInteraction(self);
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

    DKSettingsRegister(DKKeyGlassTabBarInfoAutoHide, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitchWithDefault(DKKeyGlassTabBarInfoAutoHide, @"文案自动隐藏",
            @"切换视频时名称、文案、进度条显示 3 秒后自动隐藏。", YES);
        DKSettingsOnChange(item, ^{ DKInfoAutoHideSettingChanged(); });
        return DKSettingsWithInfo(item,
            @"每次切换视频时，名称、文案、底部相关栏目、进度条与图片指示器先显示 3 秒，然后自动隐藏；"
            @"展开底栏时也会重新显示 3 秒。键盘弹起、评论等面板打开期间不隐藏。关闭后这些元素不再自动隐藏。仅 iPhone 可用。");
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
        // 首条视频同样显示 3 秒后隐藏；若切换信号先到会重新计时。
        DKInfoScheduleHide();
    }
}
