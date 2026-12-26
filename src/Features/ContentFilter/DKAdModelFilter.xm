// DKAdModelFilter.xm — 作品和搜索模型构建后阻断明确广告；原生错误参数保持透传。
#import "DKContentFilter.h"
#import "DouyinHeaders.h"

// 专用广告模型字典若只有否定/空值（如 {"is_ad":"false"}、{"aweme_raw_ad":"0"}），不算广告载荷。
static BOOL DKFilterDedicatedPayload(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return NO;
    for (id value in [raw allValues]) {
        if ([value isKindOfClass:NSString.class]) {
            NSString *text = [[value stringByTrimmingCharactersInSet:
                NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
            if (text.length && ![@[@"0", @"0.0", @"-0", @"false", @"none", @"null", @"no", @"off",
                                    @"nil", @"undefined", @"{}", @"[]"] containsObject:text]) return YES;
        } else if ([value isKindOfClass:NSNumber.class]) {
            if ([value doubleValue] != 0) return YES;
        } else if ([value isKindOfClass:NSData.class]) {
            if ([value length] > 0) return YES;
        } else if ([value isKindOfClass:NSDictionary.class] || [value isKindOfClass:NSArray.class]) {
            if ([value count] > 0) return YES;
        } else if (value && value != NSNull.null) {
            return YES;
        }
    }
    return NO;
}

static BOOL DKFilterRejectModel(id result, id raw, NSString *entry, BOOL dedicated) {
    if (!result || !DKFilterCurrentConfig().removeAds) return NO;
    DKFilterEntry(entry, result);
    DKFilterAdReason reason = DKFilterAdModel(result) | DKFilterAdRaw(raw);
    if (dedicated && DKFilterDedicatedPayload(raw)) reason |= DKFilterAdPayload;
    if (!reason) return NO;
    DKFilterRecordAd(reason);
    return YES;
}

%group DKFilterAwemeModel
%hook AWEAwemeModel
- (id)initWithDictionary:(id)raw error:(NSError **)error {
    id result = %orig;
    return DKFilterRejectModel(result, raw, @"广告作品构建", NO) ? nil : result;
}
%end
%end

%group DKFilterSearchModel
%hook AWEGeneralSearchModel
- (id)initWithDictionary:(id)raw error:(NSError **)error {
    id result = %orig;
    return DKFilterRejectModel(result, raw, @"搜索广告卡构建", NO) ? nil : result;
}
%end
%end

%group DKFilterOriginalAd
%hook AWEOriginalAdModel
- (id)initWithDictionary:(id)raw error:(NSError **)error {
    id result = %orig;
    return DKFilterRejectModel(result, raw, @"广告专用载荷", YES) ? nil : result;
}
%end
%end

%ctor {
    SEL selector = @selector(initWithDictionary:error:);
    Class cls = NSClassFromString(@"AWEAwemeModel");
    BOOL install = DKFilterMethod(cls, selector, "@", @[@"@", @"^@"]);
    if (install) { %init(DKFilterAwemeModel); }
    DKFilterRegisterHook(@"广告作品构建", install, NO);
    cls = NSClassFromString(@"AWEGeneralSearchModel");
    install = DKFilterMethod(cls, selector, "@", @[@"@", @"^@"]);
    if (install) { %init(DKFilterSearchModel); }
    DKFilterRegisterHook(@"搜索广告卡构建", install, NO);
    cls = NSClassFromString(@"AWEOriginalAdModel");
    install = DKFilterMethod(cls, selector, "@", @[@"@", @"^@"]);
    if (install) { %init(DKFilterOriginalAd); }
    DKFilterRegisterHook(@"广告专用载荷", install, NO);
}
