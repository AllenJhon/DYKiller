// DKInfoAppearance.xm — 视频与直播预览卡左下昵称、文案区域的外观定制：透明度、缩放与上移。

#import "DKInfoAppearance.h"
#import "DouyinHeaders.h"
#import "DKAdjustRange.h"
#import "DKKeys.h"
#import "DKProgressTime.h"
#import "DKUtils.h"
#import "DKViewAdjust.h"
#import "DKTabBarCollapse.h"

typedef NS_ENUM(NSInteger, DKInfoRowKind) {
    DKInfoRowOther = 0,
    DKInfoRowNickname = 1,
    DKInfoRowDescription = 2,
    DKInfoRowPublishInfo = 3,
};

static NSHashTable<UIStackView *> *gDKInfoStacks;

// 发布信息行仅在插件接管当前作品时使用独立透明度。
extern BOOL DKPublishInfoOwnsTimestampElement(id element);

#pragma mark - 识别

id DKInfoRowElement(UIView *row) {
    static Class rowClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ rowClass = NSClassFromString(@"AWEBaseElementView"); });
    if (!rowClass || ![row isKindOfClass:rowClass]) return nil;
    @try {
        return [row valueForKey:@"element"];
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static DKInfoRowKind DKInfoKindOfRow(UIView *row) {
    static Class leftClass;
    static Class publishInfoClass;
    static Protocol *authorProtocol;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        leftClass = NSClassFromString(@"AWEPlayInteractionLeftElement");
        publishInfoClass = NSClassFromString(@"AWEPlayInteractionTimestampElement");
        authorProtocol = NSProtocolFromString(@"AWEPlayInteractionAuthorElementProtocol");
    });
    id element = DKInfoRowElement(row);
    if (!leftClass || ![element isKindOfClass:leftClass]) return DKInfoRowOther;
    if (publishInfoClass && [element isKindOfClass:publishInfoClass]) return DKInfoRowPublishInfo;
    if (authorProtocol && [element conformsToProtocol:authorProtocol]) return DKInfoRowNickname;
    return DKInfoRowDescription;
}

static BOOL DKInfoIsLeftStack(AWEElementStackView *stack) {
    if (!stack || !DKPlayInteractionControllerForView(stack)) return NO;
    for (UIView *row in stack.arrangedSubviews) {
        if (DKInfoKindOfRow(row) != DKInfoRowOther) return YES;
    }
    return NO;
}

// 直播预览信息列的行是 IESLiveLayoutContainerView，元素视图是它的子视图。
static id DKInfoLiveRowElement(UIView *row) {
    for (UIView *subview in row.subviews) {
        id element = DKInfoRowElement(subview);
        if (element) return element;
    }
    return nil;
}

// 昵称元素归昵称组；「直播中」标签、标题、在看人数等其余元素行归文案组。
static DKInfoRowKind DKInfoKindOfLiveRow(UIView *row) {
    static Class nicknameClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ nicknameClass = NSClassFromString(@"AWELiveStreamUserNameElement"); });
    id element = DKInfoLiveRowElement(row);
    if (!element) return DKInfoRowOther;
    return nicknameClass && [element isKindOfClass:nicknameClass] ? DKInfoRowNickname : DKInfoRowDescription;
}

// 直播预览四层容器内的左下信息：含昵称元素的列，以及其下方单独成栈的在看人数行；直播间内的同类栈不在此列。
static BOOL DKInfoIsLiveColumn(UIStackView *stack) {
    static Class containerClass;
    static Class extendClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        containerClass = NSClassFromString(@"AWELivePreStream4LayerContainerView");
        extendClass = NSClassFromString(@"AWELivePreStreamNewExtendElement");
    });
    if (!containerClass) return NO;

    BOOL hasInfo = NO;
    for (UIView *row in stack.arrangedSubviews) {
        if (DKInfoKindOfLiveRow(row) == DKInfoRowNickname
            || (extendClass && [DKInfoLiveRowElement(row) isKindOfClass:extendClass])) {
            hasInfo = YES;
            break;
        }
    }
    if (!hasInfo) return NO;
    for (UIView *ancestor = stack.superview; ancestor; ancestor = ancestor.superview) {
        if ([ancestor isKindOfClass:containerClass]) return YES;
    }
    return NO;
}

static DKInfoRowKind DKInfoKindOfRowInStack(UIStackView *stack, UIView *row) {
    return [stack isKindOfClass:%c(AWEElementStackView)] ? DKInfoKindOfRow(row) : DKInfoKindOfLiveRow(row);
}

#pragma mark - 取值

static CGFloat DKInfoAlpha(UIView *row, DKInfoRowKind kind) {
    switch (kind) {
        case DKInfoRowNickname: return DKPrefFraction(DKKeyNicknameAlpha, 100);
        case DKInfoRowDescription: return DKPrefFraction(DKKeyDescriptionAlpha, 100);
        case DKInfoRowPublishInfo:
            return DKPublishInfoOwnsTimestampElement(DKInfoRowElement(row))
                ? 1.0 : DKPrefFraction(DKKeyDescriptionAlpha, 100);
        default: return 1.0;
    }
}

static CGFloat DKInfoScale(DKInfoRowKind kind) {
    switch (kind) {
        case DKInfoRowNickname: return DKAdjustValue(DKKeyNicknameScale) / 100.0;
        case DKInfoRowDescription:
        case DKInfoRowPublishInfo: return DKAdjustValue(DKKeyDescriptionScale) / 100.0;
        default: return 1.0;
    }
}

// 视频时长显示在进度条上方时先让出它要的高度，设置的上移量（可为负）叠加在让位之上。
static CGFloat DKInfoOffset(AWEElementStackView *stack) {
    // 底栏贴边收缩时整栈（昵称、文案、时间、归属地）按「文案下沉高度」下沉，展开时下沉量回到 0。
    return DKAdjustValue(DKKeyInfoOffset) + DKProgressTimeLift(stack) - DKTabBarCollapseSinkAmount();
}

#pragma mark - 内容底边

static BOOL DKInfoViewDrawsContent(UIView *view) {
    if ([view isKindOfClass:UIImageView.class]) return ((UIImageView *)view).image != nil;
    if ([view respondsToSelector:@selector(attributedText)]) {
        id text = [(id)view attributedText];
        return [text isKindOfClass:NSAttributedString.class] && [(NSAttributedString *)text length] > 0;
    }
    return NO;
}

static void DKInfoCollectContentBottom(UIView *view, UIView *row, CGFloat *bottom, BOOL *found) {
    for (UIView *subview in view.subviews) {
        if (subview.hidden || subview.alpha < 0.01 || CGRectIsEmpty(subview.bounds)) continue;
        if (DKInfoViewDrawsContent(subview)) {
            *bottom = MAX(*bottom, CGRectGetMaxY([subview convertRect:subview.bounds toView:row]));
            *found = YES;
        }
        DKInfoCollectContentBottom(subview, row, bottom, found);
    }
}

// 行内可见内容的最大底边（行坐标）：非空文本的标签与有图的图片视图；找不到时取行底。
static CGFloat DKInfoRowContentBottom(UIView *row) {
    CGFloat bottom = CGRectGetMinY(row.bounds);
    BOOL found = NO;
    DKInfoCollectContentBottom(row, row, &bottom, &found);
    return found ? MIN(bottom, CGRectGetMaxY(row.bounds)) : CGRectGetMaxY(row.bounds);
}

#pragma mark - 应用

// 逐行挂透明 mask，贴左缘锚内容底边缩放，整栈 transform 上移。
static void DKInfoApplyRows(UIStackView *stack, CGFloat offset, CGFloat shiftX) {
    if (!gDKInfoStacks) gDKInfoStacks = [NSHashTable weakObjectsHashTable];
    [gDKInfoStacks addObject:stack];

    // mask 向四周外扩栈的尺寸，覆盖缩放与上移后越出行 bounds 的内容。
    CGSize outset = stack.bounds.size;
    // kind 判定含 KVC 取 element，同一行在透明度与缩放里各算一遍是纯浪费：
    // 本次 Apply 内先逐行算好缓存，缩放 block 直接查表（block 同步执行，表活过调用）。
    NSMutableDictionary<NSValue *, NSNumber *> *kinds = [NSMutableDictionary dictionary];
    for (UIView *row in stack.arrangedSubviews) {
        DKInfoRowKind kind = DKInfoKindOfRowInStack(stack, row);
        kinds[[NSValue valueWithPointer:(__bridge const void *)row]] = @(kind);
        DKAdjustFade(row, DKInfoAlpha(row, kind), outset);
    }
    DKAdjustStackRows(stack, DKStackEdgeLeft,
                      ^CGFloat(UIView *row) {
                          NSNumber *kind = kinds[[NSValue valueWithPointer:(__bridge const void *)row]];
                          return DKInfoScale(kind ? (DKInfoRowKind)kind.integerValue : DKInfoRowOther);
                      },
                      ^CGFloat(UIView *row) { return DKInfoRowContentBottom(row); });
    DKAdjustTransform(stack, CGAffineTransformMakeTranslation(shiftX, -offset));
    // 名称文案显示满设定秒数后自动隐藏，切换视频或展开底栏时重新显示。
    DKTabBarCollapseApplyInfoVisibility(stack);
}

// 按元素基类 / 协议分昵称、文案与发布信息组。
void DKInfoAppearanceApplyStack(AWEElementStackView *stack) {
    if (!DKInfoIsLeftStack(stack)) return;
    DKInfoApplyRows(stack, DKInfoOffset(stack), DKTabBarCollapseShiftXAmount());
}

// 直播预览没有进度条，上移量只取设置值。
void DKInfoAppearanceApplyLiveStack(UIStackView *stack) {
    if (!DKInfoIsLiveColumn(stack)) return;
    DKInfoApplyRows(stack, DKAdjustValue(DKKeyInfoOffset), 0);
}

void DKInfoAppearanceRefresh(void) {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ DKInfoAppearanceRefresh(); });
        return;
    }
    // 只刷正在显示的栈：预加载/离屏栈刷了也看不见，却要付逐行 KVC 与递归算底边的钱，
    // 且常在松手瞬间同步执行、堵分页滚动。离屏栈回到屏幕时自有布局回调重新 Apply。
    for (UIStackView *stack in gDKInfoStacks.allObjects) {
        if (!stack.window) continue;
        [stack setNeedsLayout];
        [stack layoutIfNeeded];
    }
}

#pragma mark - 诊断

static NSString *DKInfoKindText(DKInfoRowKind kind) {
    switch (kind) {
        case DKInfoRowNickname: return @"昵称";
        case DKInfoRowDescription: return @"文案";
        case DKInfoRowPublishInfo: return @"发布信息";
        default: return @"其他";
    }
}

NSString *DKInfoAppearanceStatus(void) {
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"昵称透明度=%.0f%% 缩放=%ld%% · 文案透明度=%.0f%% 缩放=%ld%% · 发布信息透明度=接管时独立、原生时沿用文案组 · 上移=%ldpt\n",
        DKInfoAlpha(nil, DKInfoRowNickname) * 100.0, (long)DKAdjustValue(DKKeyNicknameScale),
        DKInfoAlpha(nil, DKInfoRowDescription) * 100.0, (long)DKAdjustValue(DKKeyDescriptionScale),
        (long)DKAdjustValue(DKKeyInfoOffset)];
    [out appendFormat:@"可见左侧栈=%lu\n", (unsigned long)gDKInfoStacks.allObjects.count];
    for (UIStackView *stack in gDKInfoStacks.allObjects) {
        [out appendFormat:@"  %@ frame=%@ transform.ty=%.1f\n", NSStringFromClass(stack.class),
            NSStringFromCGRect(stack.frame), stack.transform.ty];
        for (UIView *row in stack.arrangedSubviews) {
            DKInfoRowKind kind = DKInfoKindOfRowInStack(stack, row);
            id element = DKInfoRowElement(row) ?: DKInfoLiveRowElement(row);
            CGAffineTransform t = row.transform;
            [out appendFormat:@"    [%@] %@ bounds=%@ hidden=%d 内容底=%.1f 缩放=%.3f tx=%.1f ty=%.1f 淡出=%.2f 透明度路径=%@\n",
                DKInfoKindText(kind), element ? NSStringFromClass([element class]) : @"-",
                NSStringFromCGSize(row.bounds.size), row.isHidden, DKInfoRowContentBottom(row),
                t.a, t.tx, t.ty, DKAdjustFadeFactor(row),
                kind == DKInfoRowPublishInfo
                    ? (DKPublishInfoOwnsTimestampElement(element) ? @"独立" : @"文案组") : @"-" ];
        }
    }
    return out;
}
