// DKSearchCleanHooks.xm — 搜索中间页：区块配置来源、整块榜单与语音入口。
#import "DKSearchClean.h"
#import "DKKeys.h"
#import "DKUtils.h"
#import <objc/runtime.h>

@interface BDXLynxKitParams : NSObject
@property (nonatomic, copy) NSString *originURL;
@end

@interface AWEVoiceSearchManager : NSObject
- (BOOL)isVoiceSearchMiddlePagePosition:(long long)position;
- (BOOL)isVoiceSearchSugPagePosition:(long long)position;
@end

%group DKSearchRanks
%hook AWESearchMiddleNATabViewComponent
// 移除全部榜单时返回空模型，走原生零尺寸分支。
+ (id)filerTabDataModel:(id)viewModel {
    id model = %orig;
    return DKPrefBool(DKKeySearchRemoveAllRanks) ? nil : model;
}
%end
%end

// 三个来源类可能分属不同框架、加载时机不同，拆组后各自在类出现时安装一次。
%group DKSearchSourceLynx
// Lynx 卡片的 abParams 与 settings 最终都经此交给 LynxView。
%hook BDXLynxKitParams
- (NSDictionary *)globalProps {
    return DKSearchCleanGlobalProps(%orig, self.originURL);
}
%end
%end

%group DKSearchSourceSettings
// 原生中间页的各类型取值方法都汇到这里读取区块配置。
%hook AWEBaseSettings
- (id)objectForKeyPath:(NSString *)keyPath defaultValue:(id)defaultValue stable:(BOOL)stable {
    id value = %orig;
    return [keyPath isEqualToString:DKSearchPageConfigKey] ? DKSearchCleanPageConfig(value) : value;
}
%end
%end

%group DKSearchSourceAB
%hook AWESearchABTestServiceObjc
+ (BOOL)middlePageRankClose {
    return DKPrefBool(DKKeySearchRemoveAllRanks) || %orig;
}
%end
%end

%group DKSearchVoice
%hook AWEVoiceSearchManager
- (BOOL)shouldHiddenWithPagePositionType:(long long)position {
    if (DKPrefBool(DKKeySearchRemoveVoice) &&
        ([self isVoiceSearchMiddlePagePosition:position] || [self isVoiceSearchSugPagePosition:position])) return YES;
    return %orig;
}
%end
%end

void DKSearchInstallNativeHooks(void) {
    static BOOL ranksInstalled, voiceInstalled, lynxInstalled, settingsInstalled, abInstalled;
    if (!lynxInstalled
        && class_getInstanceMethod(NSClassFromString(@"BDXLynxKitParams"), @selector(globalProps))) {
        %init(DKSearchSourceLynx);
        lynxInstalled = YES;
    }
    if (!settingsInstalled
        && class_getInstanceMethod(NSClassFromString(@"AWEBaseSettings"),
                                   @selector(objectForKeyPath:defaultValue:stable:))) {
        %init(DKSearchSourceSettings);
        settingsInstalled = YES;
    }
    if (!abInstalled
        && class_getClassMethod(NSClassFromString(@"AWESearchABTestServiceObjc"),
                                @selector(middlePageRankClose))) {
        %init(DKSearchSourceAB);
        abInstalled = YES;
    }
    Class ranks = NSClassFromString(@"AWESearchMiddleNATabViewComponent");
    if (!ranksInstalled && class_getClassMethod(ranks, @selector(filerTabDataModel:))) {
        %init(DKSearchRanks);
        ranksInstalled = YES;
    }
    Class voice = NSClassFromString(@"AWEVoiceSearchManager");
    if (!voiceInstalled && class_getInstanceMethod(voice, @selector(shouldHiddenWithPagePositionType:)) &&
        class_getInstanceMethod(voice, @selector(isVoiceSearchMiddlePagePosition:)) &&
        class_getInstanceMethod(voice, @selector(isVoiceSearchSugPagePosition:))) {
        %init(DKSearchVoice);
        voiceInstalled = YES;
    }
}

%ctor {
    DKSearchInstallNativeHooks();
}
