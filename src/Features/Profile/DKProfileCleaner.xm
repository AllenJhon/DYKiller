// DKProfileCleaner.xm — 移除个人主页作品空态的发布引导。

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <logos/logos.h>
#import "../../Shared/DKKeys.h"
#import "../../Shared/DKUtils.h"
#import "../../Headers/DouyinHeaders.h"
#import "../../Settings/DKSettings.h"

static char kDKProfileGuideHiddenByUsKey;

#pragma mark - Hook 1: 移除作品空态引导

%hook AWEUserProfileUGCContributionGuideEmptyCollectionViewCell

+ (double)viewHeight {
    if (DKPrefBool(DKKeyProfileHideUGCGuide)) {
        return 0.0;
    }
    return %orig;
}

- (void)configWithUserModel:(id)arg0 context:(id)arg1 {
    %orig;
    if (DKPrefBool(DKKeyProfileHideUGCGuide)) {
        objc_setAssociatedObject(self.bodyView, &kDKProfileGuideHiddenByUsKey, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        self.bodyView.hidden = YES;
    } else if (objc_getAssociatedObject(self.bodyView, &kDKProfileGuideHiddenByUsKey)) {
        // 只恢复本模块藏起的引导，不覆盖宿主自己的 hidden 状态。
        objc_setAssociatedObject(self.bodyView, &kDKProfileGuideHiddenByUsKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        self.bodyView.hidden = NO;
    }
}

%end

#pragma mark - 注册设置

%ctor {
    DKSettingsRegister(DKKeyProfileHideUGCGuide, ^{
        return DKMakeSwitch(DKKeyProfileHideUGCGuide, @"移除个人主页发作品区域", @"隐藏「作品」下方的去发布等引导元素");
    });
}
