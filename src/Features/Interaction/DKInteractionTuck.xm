// DKInteractionTuck.xm — 右侧互动栏闲置自动贴边。
//
// 与底栏闲置贴边同一逻辑、同一秒数设置（DKKeyGlassTabBarAutoTuck，0 关 / 1 / 3 / 5 秒，
// 未写入默认 3 秒），但独立状态机：底栏那套前置条件（动态收缩开启、玻璃底栏激活、
// 底栏可见）全是底栏语义，互动栏不搭车。闲置到点后整栈右移只露一小条，
// 点小条展开并重新计时，滑动切视频展开，普通触摸只重置展开后的计时、不展开。

#import "DKInteractionTuck.h"
#import "DKInteractionAppearance.h"
#import "DKKeys.h"
#import "DKSettings.h"
#import "DKUtils.h"
#import "DouyinHeaders.h"
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

// 贴边后露出小条的宽度（pt）；栈右缘与屏幕右缘之间原有边距另计。
static const CGFloat kDKInteractionTuckPeek = 14.0;

static BOOL gDKInteractionTucked = NO;
static BOOL gDKInteractionKeyboardVisible = NO;
static NSTimer *gDKInteractionTuckTimer = nil;
static NSTimeInterval gDKInteractionLastTouchReset = 0;
static NSInteger gDKInteractionTuckDeferrals = 0;
// 上次读到的开关/秒数档位，供 NSUserDefaults 变化通知比对（秒数项在底栏设置里改）。
static BOOL gDKInteractionLastEnabled = YES;
static NSInteger gDKInteractionLastChoice = -1;

#pragma mark - 取值

// 独立开关，未写入时默认开（与闲置秒数默认 3 秒一致，装上即生效）；
// 秒数选「关闭」时同样不贴边。
static BOOL DKInteractionTuckEnabled(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyInteractionTuck];
    return [value isKindOfClass:NSNumber.class] ? [value boolValue] : YES;
}

// 与底栏 DKAutoTuckDelay 同一 key、同一档位映射。
static NSInteger DKInteractionTuckChoice(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:DKKeyGlassTabBarAutoTuck];
    return [value isKindOfClass:NSNumber.class] ? [value integerValue] : 2;
}

static NSTimeInterval DKInteractionTuckDelay(void) {
    switch (DKInteractionTuckChoice()) {
        case 1: return 1.0;
        case 2: return 3.0;
        case 3: return 5.0;
        default: return 0;
    }
}

BOOL DKInteractionTuckIsTucked(void) {
    return gDKInteractionTucked;
}

CGFloat DKInteractionTuckAmount(UIView *stack) {
    if (!gDKInteractionTucked || !stack) return 0;
    return MAX(0, CGRectGetWidth(stack.bounds) - kDKInteractionTuckPeek);
}

#pragma mark - 状态切换

static void DKInteractionTuckSchedule(void);

// 只动画当前可见右侧栈的 transform：状态先落定，布局在动画块内写终值由系统插值；
// 不做全量 layoutIfNeeded 刷新（第一轮滑不动教训），离屏/预加载栈回屏时布局自会跟随。
static void DKInteractionTuckApplyAnimated(void) {
    NSMutableArray<UIView *> *visible = [NSMutableArray array];
    for (UIView *stack in DKInteractionRightStacks()) {
        if (stack.window) [visible addObject:stack];
    }
    if (visible.count == 0) return;
    [UIView animateWithDuration:0.35 delay:0
                        options:UIViewAnimationOptionCurveEaseInOut
                                  | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        for (UIView *stack in visible) {
            [stack setNeedsLayout];
            [stack layoutIfNeeded];
        }
    } completion:nil];
}

static void DKInteractionTuckSetTucked(BOOL tucked) {
    if (gDKInteractionTucked == tucked) return;
    gDKInteractionTucked = tucked;
    // 切视频展开正压在分页滑动帧上，延后一帧再动 transform，避免与滚动抢主线程。
    dispatch_async(dispatch_get_main_queue(), ^{ DKInteractionTuckApplyAnimated(); });
}

void DKInteractionTuckExpandAndSchedule(void) {
    gDKInteractionTuckDeferrals = 0;
    DKInteractionTuckSetTucked(NO);
    DKInteractionTuckSchedule();
}

#pragma mark - 计时

static BOOL DKInteractionTuckBlockedByOverlay(void) {
    if (gDKInteractionKeyboardVisible) return YES;
    for (UIView *stack in DKInteractionRightStacks()) {
        if (!stack.window) continue;
        if (stack.window.rootViewController.presentedViewController) return YES;
        UIViewController *controller = DKPlayInteractionControllerForView(stack);
        if ([controller respondsToSelector:@selector(isCommentVCShowing)]
            && [(AWEPlayInteractionViewController *)controller isCommentVCShowing]) return YES;
        return NO;
    }
    return NO;
}

static BOOL DKInteractionTuckHasVisibleStack(void) {
    for (UIView *stack in DKInteractionRightStacks()) {
        if (stack.window && !stack.isHidden && stack.alpha > 0.01) return YES;
    }
    return NO;
}

static void DKInteractionTuckFire(void) {
    gDKInteractionTuckTimer = nil;
    if (gDKInteractionTucked || !DKInteractionTuckEnabled() || DKInteractionTuckDelay() <= 0) return;
    // 当前没有可见右侧栈（聊天页、清屏等）就不贴边也不空转重试；
    // 回到播放页时 PrepareStack / 切视频信号会重新计时。
    if (!DKInteractionTuckHasVisibleStack()) return;
    // 键盘硬阻挡不封顶；评论/分享等面板判定封顶 3 次，防常驻 presented 导致永不贴边。
    if (DKInteractionTuckBlockedByOverlay()
        && (gDKInteractionKeyboardVisible || gDKInteractionTuckDeferrals < 3)) {
        gDKInteractionTuckDeferrals++;
        DKInteractionTuckSchedule();
        return;
    }
    gDKInteractionTuckDeferrals = 0;
    DKInteractionTuckSetTucked(YES);
}

static void DKInteractionTuckSchedule(void) {
    [gDKInteractionTuckTimer invalidate];
    gDKInteractionTuckTimer = nil;
    NSTimeInterval delay = DKInteractionTuckDelay();
    if (delay <= 0 || gDKInteractionTucked || !DKInteractionTuckEnabled()) return;
    gDKInteractionTuckTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO
                                                                block:^(__unused NSTimer *timer) {
        DKInteractionTuckFire();
    }];
}

void DKInteractionTuckNoteActivity(void) {
    if (gDKInteractionTucked || !DKInteractionTuckEnabled() || DKInteractionTuckDelay() <= 0) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - gDKInteractionLastTouchReset < 0.25) return;
    gDKInteractionLastTouchReset = now;
    gDKInteractionTuckDeferrals = 0;
    DKInteractionTuckSchedule();
}

void DKInteractionTuckSettingChanged(void) {
    gDKInteractionLastEnabled = DKInteractionTuckEnabled();
    gDKInteractionLastChoice = DKInteractionTuckChoice();
    if (!gDKInteractionLastEnabled || DKInteractionTuckDelay() <= 0) {
        [gDKInteractionTuckTimer invalidate];
        gDKInteractionTuckTimer = nil;
        DKInteractionTuckSetTucked(NO);
        return;
    }
    DKInteractionTuckSchedule();
}

#pragma mark - 点小条展开

@interface DKInteractionTuckTapTarget : NSObject <UIGestureRecognizerDelegate>
@end

@implementation DKInteractionTuckTapTarget

- (void)handleTap:(__unused UITapGestureRecognizer *)tap {
    DKInteractionTuckExpandAndSchedule();
}

// 只在贴边时接收触摸，展开状态下手势完全不参与，不延迟按钮点击。
- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(__unused UITouch *)touch {
    return gDKInteractionTucked;
}

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)other {
    return YES;
}

@end

static DKInteractionTuckTapTarget *gDKInteractionTuckTapTarget = nil;
static const void *kDKInteractionTuckTapKey = &kDKInteractionTuckTapKey;

void DKInteractionTuckPrepareStack(UIView *stack) {
    if (!stack) return;
    if (!objc_getAssociatedObject(stack, kDKInteractionTuckTapKey)) {
        if (!gDKInteractionTuckTapTarget) {
            gDKInteractionTuckTapTarget = [[DKInteractionTuckTapTarget alloc] init];
        }
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:gDKInteractionTuckTapTarget action:@selector(handleTap:)];
        tap.delegate = gDKInteractionTuckTapTarget;
        tap.cancelsTouchesInView = NO;
        tap.delaysTouchesBegan = NO;
        tap.delaysTouchesEnded = NO;
        [stack addGestureRecognizer:tap];
        objc_setAssociatedObject(stack, kDKInteractionTuckTapKey, tap,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 首次进入播放页（或从无可见栈状态回来）时启动闲置计时；已有计时不重置，
    // 否则每次布局都会续命、永远贴不了边。
    if (!gDKInteractionTucked && !gDKInteractionTuckTimer
        && DKInteractionTuckEnabled() && DKInteractionTuckDelay() > 0) {
        DKInteractionTuckSchedule();
    }
}

#pragma mark - Hook

// 贴边时命中整栈都返回栈本身，吞掉露出小条上点赞/评论等按钮的误触，
// 由 tap 手势展开；展开后恢复原生命中，热区自动恢复。
%hook AWEElementStackView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (gDKInteractionTucked && DKInteractionIsRightStackView(self)
        && CGRectContainsPoint(self.bounds, point)) {
        return self;
    }
    return %orig(point, event);
}

%end

// 滑动切视频展开：新一条正在显示且非预加载时触发，不走文案那套 1 秒去重。
%hook AWEPlayInteractionViewController

- (void)setIsDisplaying:(BOOL)isDisplaying {
    %orig;
    if (isDisplaying && !self.isPreload) DKInteractionTuckExpandAndSchedule();
}

- (void)setIsPreload:(BOOL)isPreload {
    %orig;
    if (!isPreload && self.isDisplaying) DKInteractionTuckExpandAndSchedule();
}

%end

// 旁听全部触摸给闲置计时续命，不拦截事件；贴边后普通触摸不展开。
%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    %orig;
    if (event.type != UIEventTypeTouches) return;
    for (UITouch *touch in event.allTouches) {
        if (touch.phase == UITouchPhaseBegan || touch.phase == UITouchPhaseMoved) {
            DKInteractionTuckNoteActivity();
            break;
        }
    }
}

%end

#pragma mark - 设置项注册

%ctor {
    %init;
    gDKInteractionLastEnabled = DKInteractionTuckEnabled();
    gDKInteractionLastChoice = DKInteractionTuckChoice();

    DKSettingsRegister(DKKeyInteractionTuck, ^AWESettingItemModel *{
        AWESettingItemModel *item = DKMakeSwitchWithDefault(DKKeyInteractionTuck, @"互动栏自动贴边",
            @"闲置到「闲置自动贴边」设定秒数后，右侧互动栏滑到右边缘只露一小条；"
            @"点小条或滑动切视频展开并重新计时。键盘弹起、评论等面板打开期间不贴边。"
            @"秒数与底栏共用同一设置，选关闭时不贴边。", YES);
        DKSettingsOnChange(item, ^{ DKInteractionTuckSettingChanged(); });
        return item;
    });

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIKeyboardWillShowNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        gDKInteractionKeyboardVisible = YES;
    }];
    [center addObserverForName:UIKeyboardWillHideNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        gDKInteractionKeyboardVisible = NO;
        DKInteractionTuckSchedule();
    }];
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        DKInteractionTuckSchedule();
    }];
    // 秒数项在底栏设置页改动时同步：档位或开关变化才处理，避免每次写 defaults 都重排。
    [center addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        if (DKInteractionTuckEnabled() != gDKInteractionLastEnabled
            || DKInteractionTuckChoice() != gDKInteractionLastChoice) {
            DKInteractionTuckSettingChanged();
        }
    }];
}
