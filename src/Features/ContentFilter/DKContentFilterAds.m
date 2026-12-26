// DKContentFilterAds.m — 广告判据只读取明确标志与具名载荷。
#import "DKContentFilter.h"

static BOOL DKFilterAdFlag(id value) {
    if ([value isKindOfClass:NSNumber.class]) {
        double number = [value doubleValue];
        return number == 1.0;
    }
    if (![value isKindOfClass:NSString.class]) return NO;
    NSString *text = [[value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    return [text isEqualToString:@"1"] || [text isEqualToString:@"true"] || [text isEqualToString:@"yes"];
}

static BOOL DKFilterNegativePayloadText(NSString *text) {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *lower = trimmed.lowercaseString;
    if (!lower.length) return YES;
    if ([@[@"0", @"0.0", @"-0", @"false", @"none", @"null", @"no", @"off", @"nil", @"undefined"]
            containsObject:lower]) return YES;
    NSString *compact = [[lower componentsSeparatedByCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet] componentsJoinedByString:@""];
    if ([compact isEqualToString:@"{}"] || [compact isEqualToString:@"[]"]) return YES;
    // 短载荷可能是 JSON 片段（如 "\"false\""、"{}" 带空格）；解析后为空/否定同样不算广告载荷。
    // 长字符串不解析，避免为真实广告载荷付出整段 JSON 解析成本；不透明字符串仍按存在载荷计。
    if (trimmed.length > 128) return NO;
    id parsed = [NSJSONSerialization JSONObjectWithData:[trimmed dataUsingEncoding:NSUTF8StringEncoding]
        options:NSJSONReadingAllowFragments error:nil];
    if (!parsed) return NO;
    if (parsed == NSNull.null) return YES;
    if ([parsed isKindOfClass:NSNumber.class]) return [parsed doubleValue] == 0;
    if ([parsed isKindOfClass:NSString.class]) return DKFilterNegativePayloadText(parsed);
    if ([parsed isKindOfClass:NSDictionary.class] || [parsed isKindOfClass:NSArray.class])
        return [parsed count] == 0;
    return NO;
}

static BOOL DKFilterMeaningfulPayload(id value) {
    if ([value isKindOfClass:NSString.class]) return !DKFilterNegativePayloadText(value);
    if ([value isKindOfClass:NSDictionary.class] || [value isKindOfClass:NSArray.class]) return [value count] > 0;
    if ([value isKindOfClass:NSData.class]) {
        if (![value length]) return NO;
        if ([value length] > 128) return YES;
        NSString *text = [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
        return !text || !DKFilterNegativePayloadText(text);
    }
    return DKFilterAdFlag(value);
}

static DKFilterAdReason DKFilterAdDictionary(id raw, NSUInteger depth) {
    if (depth > 8 || ![raw isKindOfClass:NSDictionary.class]) return DKFilterAdNone;
    NSDictionary *dictionary = raw;
    DKFilterAdReason reason = DKFilterAdNone;
    for (NSString *key in @[@"is_ads", @"is_ad"]) {
        if (DKFilterAdFlag(dictionary[key])) reason |= DKFilterAdRawFlag;
    }
    for (NSString *key in @[@"aweme_raw_ad", @"raw_ad_data"]) {
        if (DKFilterMeaningfulPayload(dictionary[key])) reason |= DKFilterAdPayload;
    }
    for (NSString *key in @[@"aweme", @"aweme_info", @"item", @"common_dynamic_patch_model"]) {
        reason |= DKFilterAdDictionary(dictionary[key], depth + 1);
    }
    return reason;
}

DKFilterAdReason DKFilterAdRaw(id raw) {
    return DKFilterAdDictionary(raw, 0);
}

static DKFilterAdReason DKFilterAwemeAd(id model) {
    if (!DKFilterIsClass(model, @"AWEAwemeModel")) return DKFilterAdNone;
    for (NSString *name in @[@"checkIsAd", @"isHardAdModel", @"isHardAd", @"isAds"]) {
        if (DKFilterBool(model, NSSelectorFromString(name))) return DKFilterAdModelFlag;
    }
    return DKFilterAdNone;
}

DKFilterAdReason DKFilterAdModel(id model) {
    DKFilterAdReason reason = DKFilterAwemeAd(model);
    if (reason || !DKFilterIsClass(model, @"AWEGeneralSearchModel")) return reason;
    id patch = DKFilterObject(model, @selector(commonDynamicPatchModel));
    if (DKFilterBool(patch, NSSelectorFromString(@"is_ad"))) reason |= DKFilterAdRawFlag;
    for (NSString *name in @[@"aweme", @"awemeInVideoFeed"]) {
        if (DKFilterAwemeAd(DKFilterObject(model, NSSelectorFromString(name)))) reason |= DKFilterAdEmbedded;
    }
    return reason;
}
