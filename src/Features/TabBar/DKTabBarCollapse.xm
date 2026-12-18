// DKTabBarCollapse.xm — 底栏动态收缩：手势判定、收缩态点击穿透、收缩底板几何拦截与设置项。

#import "DKTabBarCollapse.h"
#import "DKGlassTabBar.h"
#import "DKGlassGuard.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DKAdjustRange.h"
#import "DKInfoAppearance.h"
#import "DKProgressOffset.h"
#import "DKRelatedBarOffset.h"
#import <QuartzCore/QuartzCore.h>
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

#pragma mark - 闲置自动贴边与文案下沉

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

// 贴边后文案下沉开关；未写入时默认开。
static BOOL DKCollapseSinkEnabled(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarCollapseSink];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : YES;
}

static BOOL gDKCollapsed = NO;
static BOOL gDKKeyboardVisible = NO;
static NSTimer *gDKIdleTimer = nil;
static NSTimeInterval gDKLastTouchReset = 0;

// 下沉量动画：当前值逐帧趋向目标，昵称文案、相关栏目、进度条与图片指示器在各自上移计算里减去它。
static CGFloat gDKSinkAmount = 0;
static CGFloat gDKSinkTarget = 0;
static CADisplayLink *gDKSinkLink = nil;

CGFloat DKTabBarCollapseSinkAmount(void) {
    return gDKSinkAmount;
}

// 下沉到最底部：以本机实测的进度条原生底边距离为基准，沉到距屏幕底边约 4pt；
// 还没测得时按安全区 + 底栏高 49 估算。用户自己的进度条上移量一并算入，保证最终贴底。
static CGFloat DKCollapseSinkTargetAmount(void) {
    if (!gDKCollapsed || !DKCollapseSinkEnabled()) return 0;
    CGFloat target = 0;
    id base = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyProgressBaseBottom];
    if ([base isKindOfClass:NSNumber.class] && [base doubleValue] > 30 && [base doubleValue] < 160) {
        target = [base doubleValue] + DKAdjustValue(DKKeyProgressOffset) - 4.0;
    } else {
        UIView *host = DKGlassBarHostCurrent();
        CGFloat safeBottom = host.window.safeAreaInsets.bottom;
        target = safeBottom + 49.0 - 4.0 + DKAdjustValue(DKKeyProgressOffset);
    }
    return MIN(120.0, MAX(0.0, target));
}

@interface DKTabBarSinkAnimator : NSObject
@end

@implementation DKTabBarSinkAnimator
- (void)step:(CADisplayLink *)link {
    CGFloat diff = gDKSinkTarget - gDKSinkAmount;
    if (fabs(diff) < 0.5) {
        gDKSinkAmount = gDKSinkTarget;
        [link invalidate];
        if (gDKSinkLink == link) gDKSinkLink = nil;
    } else {
        // 与系统底栏形变接近的节奏：约 0.35 秒到位。
        gDKSinkAmount += diff * 0.22;
    }
    DKInfoAppearanceRefresh();
    DKRelatedBarOffsetRefresh();
    DKProgressOffsetRefreshAll();
}
@end

static DKTabBarSinkAnimator *gDKSinkAnimator = nil;

static void DKCollapseSinkAnimateToTarget(void) {
    gDKSinkTarget = DKCollapseSinkTargetAmount();
    if (fabs(gDKSinkTarget - gDKSinkAmount) < 0.5) {
        gDKSinkAmount = gDKSinkTarget;
        DKInfoAppearanceRefresh();
        DKRelatedBarOffsetRefresh();
        DKProgressOffsetRefreshAll();
        return;
    }
    if (!gDKSinkAnimator) gDKSinkAnimator = [[DKTabBarSinkAnimator alloc] init];
    if (!gDKSinkLink) {
        gDKSinkLink = [CADisplayLink displayLinkWithTarget:gDKSinkAnimator selector:@selector(step:)];
        [gDKSinkLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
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
    }
    DKCollapseSinkAnimateToTarget();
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

// 旁听全部触摸给闲置计时续命，不拦截、不改动事件本身。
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
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ DKKeyGlassTabBarCollapseSink: @YES }];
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

    DKSettingsRegister(DKKeyGlassTabBarCollapseSink, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitch(DKKeyGlassTabBarCollapseSink, @"贴边后文案下沉",
            @"收缩时昵称文案、底部相关栏目与进度条一起下沉到屏幕最底部");
        DKSettingsOnChange(item, ^{ DKCollapseSinkAnimateToTarget(); });
        return DKSettingsWithInfo(item,
            @"底栏收缩贴边后，左下昵称文案、底部相关栏目、进度条与图片指示器整体下沉，"
            @"进度条贴到屏幕最底边；展开底栏时平滑恢复原位。默认开启，需开启「动态收缩底栏」。");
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
    }
}
