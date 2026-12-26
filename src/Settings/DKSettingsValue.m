// DKSettingsValue.m — 设置项落盘值的规范化、读取与写入实现。

#import "DKSettingsValue.h"
#import <ImageIO/ImageIO.h>
#import <math.h>
#import "DKColorHex.h"
#import "DKSVGImage.h"

static const NSUInteger kDKMaxSetCount = 512;
static const NSUInteger kDKMaxIDLength = 128;
// 动图上限与正常导入路径一致（倍速悬浮图标导入限 150 帧）；总像素上限防逐帧全尺寸解码爆内存。
static const size_t kDKMaxImageFrames = 150;
static const unsigned long long kDKMaxImageTotalPixels = 40ULL * 1024 * 1024;

@implementation NSUserDefaults (DKSettingsStore)

- (NSArray<NSString *> *)dk_keysWithPrefix:(NSString *)prefix {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSString *key in self.dictionaryRepresentation) {
        if ([key isKindOfClass:NSString.class] && [key hasPrefix:prefix]) [keys addObject:key];
    }
    return keys;
}

@end

static void DKSetReason(NSString **reason, NSString *text) {
    if (reason) *reason = text;
}

static BOOL DKIsBoolNumber(id raw) {
    return [raw isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)raw) == CFBooleanGetTypeID();
}

// 整数型 NSNumber 直接取值；浮点型须为整数值且在 long long 范围内。
static BOOL DKIntegerFromNumber(NSNumber *number, long long *value) {
    if (![number isKindOfClass:NSNumber.class] || DKIsBoolNumber(number)) return NO;
    switch (number.objCType[0]) {
        case 'c': case 's': case 'i': case 'l': case 'q':
        case 'C': case 'S': case 'I':
            *value = number.longLongValue;
            return YES;
        case 'L': case 'Q':
            if (number.unsignedLongLongValue > (unsigned long long)LLONG_MAX) return NO;
            *value = number.longLongValue;
            return YES;
        case 'f': case 'd': {
            double d = number.doubleValue;
            if (!isfinite(d) || d != floor(d) || d < -9223372036854775808.0 || d >= 9223372036854775808.0) return NO;
            *value = (long long)d;
            return YES;
        }
        default:
            return NO;
    }
}

// 解析十进制整数字符串（可带负号），接受以字符串形式保存的整数设置。
static BOOL DKIntegerFromString(NSString *text, long long *value) {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL negative = [trimmed hasPrefix:@"-"];
    NSString *digits = negative ? [trimmed substringFromIndex:1] : trimmed;
    if (digits.length == 0 || digits.length > 19) return NO;
    unsigned long long limit = negative ? (unsigned long long)LLONG_MAX + 1ULL : (unsigned long long)LLONG_MAX;
    unsigned long long number = 0;
    for (NSUInteger i = 0; i < digits.length; i++) {
        unichar c = [digits characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
        unsigned int digit = c - '0';
        if (number > (limit - digit) / 10) return NO;
        number = number * 10 + digit;
    }
    *value = negative ? (long long)(0ULL - number) : (long long)number;
    return YES;
}

static BOOL DKValidID(id raw) {
    if (![raw isKindOfClass:NSString.class]) return NO;
    NSString *text = raw;
    if (text.length == 0 || text.length > kDKMaxIDLength) return NO;
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set = [NSCharacterSet.controlCharacterSet mutableCopy];
        [set formUnionWithCharacterSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        invalid = [set copy];
    });
    return [text rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

NSUInteger DKSettingsTextWidth(NSString *text) {
    __block NSUInteger width = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *piece, __unused NSRange range, __unused NSRange enclosing, __unused BOOL *stop) {
        width += (piece.length == 1 && [piece characterAtIndex:0] < 0x80) ? 1 : 2;
    }];
    return width;
}

@implementation DKSettingsValue

- (instancetype)initWithKind:(DKSettingsValueKind)kind key:(NSString *)key {
    if ((self = [super init])) {
        _kind = kind;
        _key = [key copy];
    }
    return self;
}

+ (instancetype)boolWithKey:(NSString *)key {
    return [[self alloc] initWithKind:DKSettingsValueKindBool key:key];
}

+ (instancetype)integerWithKey:(NSString *)key minimum:(long long)minimum maximum:(long long)maximum {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindInteger key:key];
    value->_minimum = minimum;
    value->_maximum = maximum;
    return value;
}

+ (instancetype)idSetWithPrefix:(NSString *)prefix {
    return [[self alloc] initWithKind:DKSettingsValueKindIDSet key:prefix];
}

+ (instancetype)integerMapWithPrefix:(NSString *)prefix minimum:(long long)minimum maximum:(long long)maximum {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindIntegerMap key:prefix];
    value->_minimum = minimum;
    value->_maximum = maximum;
    return value;
}

+ (instancetype)stringWithKey:(NSString *)key maxWidth:(NSUInteger)maxWidth {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindString key:key];
    value->_maxWidth = maxWidth;
    return value;
}

+ (instancetype)stringMapWithPrefix:(NSString *)prefix maxWidth:(NSUInteger)maxWidth {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindStringMap key:prefix];
    value->_maxWidth = maxWidth;
    return value;
}

+ (instancetype)colorWithKey:(NSString *)key gradient:(BOOL)gradient {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindColor key:key];
    value->_minimumColorCount = gradient ? 2 : 1;
    return value;
}

+ (instancetype)imageWithName:(NSString *)name path:(NSString *)path types:(NSArray<NSString *> *)types
                     maxBytes:(NSUInteger)maxBytes minSide:(NSUInteger)minSide maxSide:(NSUInteger)maxSide
                       square:(BOOL)square {
    DKSettingsValue *value = [[self alloc] initWithKind:DKSettingsValueKindImage key:name];
    value->_path = [path copy];
    value->_imageTypes = [types copy];
    value->_maxBytes = maxBytes;
    value->_minSide = minSide;
    value->_maxSide = maxSide;
    value->_square = square;
    return value;
}

#pragma mark - 规范化

- (id)normalize:(id)raw reason:(NSString **)reason {
    if (self.kind != DKSettingsValueKindIDSet && self.kind != DKSettingsValueKindIntegerMap
        && self.kind != DKSettingsValueKindStringMap && (!raw || raw == NSNull.null)) return NSNull.null;
    switch (self.kind) {
        case DKSettingsValueKindBool: return [self normalizeBool:raw reason:reason];
        case DKSettingsValueKindInteger: return [self normalizeInteger:raw reason:reason];
        case DKSettingsValueKindIDSet: return [self normalizeIDSet:raw reason:reason];
        case DKSettingsValueKindIntegerMap: return [self normalizeIntegerMap:raw reason:reason];
        case DKSettingsValueKindStringMap: return [self normalizeStringMap:raw reason:reason];
        case DKSettingsValueKindImage: return [self normalizeImage:raw reason:reason];
        case DKSettingsValueKindString: return [self normalizeString:raw reason:reason];
        case DKSettingsValueKindColor: return DKColorHexNormalizeSchemeAlpha(raw, self.minimumColorCount == 2, reason);
    }
    return nil;
}

- (id)normalizeString:(id)raw reason:(NSString **)reason {
    if (![raw isKindOfClass:NSString.class]) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    NSString *text = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (text.length == 0) return NSNull.null;
    if ([text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [text rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
        DKSetReason(reason, @"包含换行或控制字符");
        return nil;
    }
    if (DKSettingsTextWidth(text) > self.maxWidth) {
        DKSetReason(reason, @"文字过长");
        return nil;
    }
    return text;
}

- (NSNumber *)normalizeBool:(id)raw reason:(NSString **)reason {
    if (DKIsBoolNumber(raw)) return [raw boolValue] ? @YES : @NO;
    long long number = 0;
    if (DKIntegerFromNumber(raw, &number) && (number == 0 || number == 1)) return number ? @YES : @NO;
    DKSetReason(reason, @"类型不符");
    return nil;
}

- (NSNumber *)normalizeInteger:(id)raw reason:(NSString **)reason {
    long long number = 0;
    BOOL parsed = [raw isKindOfClass:NSString.class] ? DKIntegerFromString(raw, &number) : DKIntegerFromNumber(raw, &number);
    if (!parsed) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    if (number < self.minimum || number > self.maximum) {
        DKSetReason(reason, @"超出取值范围");
        return nil;
    }
    return @(number);
}

- (NSArray<NSString *> *)normalizeIDSet:(id)raw reason:(NSString **)reason {
    if (!raw || raw == NSNull.null) return @[];
    if (![raw isKindOfClass:NSArray.class]) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    if ([raw count] > kDKMaxSetCount) {
        DKSetReason(reason, @"条目过多");
        return nil;
    }
    NSMutableSet<NSString *> *ids = [NSMutableSet set];
    for (id item in raw) {
        if (!DKValidID(item)) {
            DKSetReason(reason, @"包含无效的条目");
            return nil;
        }
        [ids addObject:item];
    }
    return [ids.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

- (NSDictionary<NSString *, NSNumber *> *)normalizeIntegerMap:(id)raw reason:(NSString **)reason {
    if (!raw || raw == NSNull.null) return @{};
    if (![raw isKindOfClass:NSDictionary.class]) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    if ([raw count] > kDKMaxSetCount) {
        DKSetReason(reason, @"条目过多");
        return nil;
    }
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (id identifier in raw) {
        if (!DKValidID(identifier)) {
            DKSetReason(reason, @"包含无效的条目");
            return nil;
        }
        NSNumber *number = [self normalizeInteger:raw[identifier] reason:reason];
        if (!number) return nil;
        values[identifier] = number;
    }
    return values;
}

- (NSDictionary<NSString *, NSString *> *)normalizeStringMap:(id)raw reason:(NSString **)reason {
    if (!raw || raw == NSNull.null) return @{};
    if (![raw isKindOfClass:NSDictionary.class]) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    if ([raw count] > kDKMaxSetCount) {
        DKSetReason(reason, @"条目过多");
        return nil;
    }
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (id identifier in raw) {
        if (!DKValidID(identifier)) {
            DKSetReason(reason, @"包含无效的条目");
            return nil;
        }
        id text = [self normalizeString:raw[identifier] reason:reason];
        if (!text) return nil;
        if (text != NSNull.null) values[identifier] = text;
    }
    return values;
}

// 把动图逐帧缩小重编码为 GIF，保留每帧间隔与无限循环；任一帧失败返回 nil。
- (NSData *)reencodeGIF:(CGImageSourceRef)source frames:(size_t)count maxPixelSize:(NSUInteger)maxPixelSize {
    NSMutableData *output = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)output, CFSTR("com.compuserve.gif"), count, NULL);
    if (!destination) return nil;
    NSDictionary *loop = @{ (__bridge NSString *)kCGImagePropertyGIFDictionary:
                            @{ (__bridge NSString *)kCGImagePropertyGIFLoopCount: @0 } };
    CGImageDestinationSetProperties(destination, (__bridge CFDictionaryRef)loop);
    NSDictionary *thumbnailOptions = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixelSize),
        (__bridge NSString *)kCGImageSourceShouldCache: @NO,
    };
    BOOL ok = YES;
    for (size_t index = 0; index < count && ok; index++) {
        CGImageRef frame = CGImageSourceCreateThumbnailAtIndex(source, index, (__bridge CFDictionaryRef)thumbnailOptions);
        if (!frame) {
            ok = NO;
            break;
        }
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
        NSDictionary *gif = properties[(__bridge NSString *)kCGImagePropertyGIFDictionary];
        NSNumber *delay = gif[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime];
        if (delay.doubleValue <= 0) delay = gif[(__bridge NSString *)kCGImagePropertyGIFDelayTime];
        NSDictionary *frameProperties = delay.doubleValue > 0
            ? @{ (__bridge NSString *)kCGImagePropertyGIFDictionary:
                 @{ (__bridge NSString *)kCGImagePropertyGIFDelayTime: delay } }
            : nil;
        CGImageDestinationAddImage(destination, frame, (__bridge CFDictionaryRef)frameProperties);
        CGImageRelease(frame);
    }
    if (ok) ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? output : nil;
}

- (NSData *)normalizeImage:(id)raw reason:(NSString **)reason {
    if (![raw isKindOfClass:NSData.class]) {
        DKSetReason(reason, @"类型不符");
        return nil;
    }
    NSData *data = raw;
    if (data.length == 0 || data.length > self.maxBytes) {
        DKSetReason(reason, @"图片大小不符");
        return nil;
    }

    CGSize svgSize;
    if ([self.imageTypes containsObject:@"public.svg-image"] && DKSVGImageInspect(data, &svgSize, NULL)) {
        CGSize size = svgSize;
        // SVG 使用文档画布，像素尺寸约束留给位图；画布上限由 SVG 检查器统一处理。
        if (self.square && size.width != size.height) {
            DKSetReason(reason, @"图片尺寸不符");
            return nil;
        }
        return data;
    }

    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) {
        DKSetReason(reason, @"不是有效的图片");
        return nil;
    }
    NSString *failure = nil;
    NSString *type = (__bridge NSString *)CGImageSourceGetType(source);
    size_t count = CGImageSourceGetCount(source);
    BOOL animatable = [type isEqualToString:@"com.compuserve.gif"];
    if (!type || ![self.imageTypes containsObject:type]) {
        failure = @"图片格式不受支持";
    } else if (count == 0 || (!animatable && count != 1)) {
        failure = @"不是有效的图片";
    } else if (count > kDKMaxImageFrames) {
        failure = @"图片帧数过多";
    } else {
        // 逐帧读文件头尺寸：只查首帧会让后续超大帧绕过限制，消费方逐帧全尺寸解码时爆内存。
        unsigned long long totalPixels = 0;
        NSInteger maxDimension = 0;
        for (size_t index = 0; index < count && !failure; index++) {
            NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, index, NULL));
            NSInteger width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] integerValue];
            NSInteger height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] integerValue];
            if (width <= 0 || height <= 0 || (self.square && width != height)) {
                failure = @"图片尺寸不符";
            } else if (CGImageSourceGetStatusAtIndex(source, index) != kCGImageStatusComplete) {
                failure = @"图片已损坏";
            } else {
                totalPixels += (unsigned long long)width * (unsigned long long)height;
                maxDimension = MAX(maxDimension, MAX(width, height));
                if (index == 0 && (NSUInteger)MIN(width, height) < self.minSide) failure = @"图片尺寸不符";
            }
        }
        BOOL oversized = maxDimension > (NSInteger)self.maxSide || totalPixels > kDKMaxImageTotalPixels;
        if (!failure && oversized && count == 1) failure = @"图片尺寸不符";
        if (!failure && !oversized) {
            NSDictionary *options = @{ (__bridge NSString *)kCGImageSourceShouldCache: @NO };
            CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            CFDataRef pixels = image ? CGDataProviderCopyData(CGImageGetDataProvider(image)) : NULL;
            if (!pixels || CFDataGetLength(pixels) == 0) failure = @"图片已损坏";
            if (pixels) CFRelease(pixels);
            if (image) CGImageRelease(image);
        }
        if (!failure && oversized) {
            // 动图超限不直接拒绝：按正常导入路径等比缩小重编码（保留帧间隔），
            // 备份恢复不能把未经限制的原始 GIF 直接落盘。
            double scale = MIN(1.0, (double)self.maxSide / (double)maxDimension);
            if (totalPixels > kDKMaxImageTotalPixels) {
                scale = MIN(scale, sqrt((double)kDKMaxImageTotalPixels / (double)totalPixels));
            }
            NSUInteger target = (NSUInteger)floor((double)maxDimension * scale);
            NSData *reencoded = target >= self.minSide ? [self reencodeGIF:source frames:count maxPixelSize:target] : nil;
            CFRelease(source);
            if (!reencoded || reencoded.length == 0 || reencoded.length > self.maxBytes) {
                DKSetReason(reason, @"图片尺寸不符");
                return nil;
            }
            return reencoded;
        }
    }
    CFRelease(source);
    if (failure) {
        DKSetReason(reason, failure);
        return nil;
    }
    return data;
}

#pragma mark - 读写

- (id)currentValueInStore:(id<DKSettingsStore>)store {
    switch (self.kind) {
        case DKSettingsValueKindBool:
        case DKSettingsValueKindInteger:
        case DKSettingsValueKindColor:
        case DKSettingsValueKindString:
            return [self normalize:[store objectForKey:self.key] reason:NULL] ?: NSNull.null;
        case DKSettingsValueKindIDSet: {
            NSMutableArray<NSString *> *ids = [NSMutableArray array];
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                NSNumber *on = [self normalizeBool:[store objectForKey:key] reason:NULL];
                if (DKValidID(identifier) && on.boolValue) [ids addObject:identifier];
            }
            return [ids sortedArrayUsingSelector:@selector(compare:)];
        }
        case DKSettingsValueKindIntegerMap: {
            NSMutableDictionary *values = [NSMutableDictionary dictionary];
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                NSNumber *number = [self normalizeInteger:[store objectForKey:key] reason:NULL];
                if (DKValidID(identifier) && number) values[identifier] = number;
            }
            return values;
        }
        case DKSettingsValueKindStringMap: {
            NSMutableDictionary *values = [NSMutableDictionary dictionary];
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                id text = [self normalizeString:[store objectForKey:key] reason:NULL];
                if (DKValidID(identifier) && [text isKindOfClass:NSString.class]) values[identifier] = text;
            }
            return values;
        }
        case DKSettingsValueKindImage: {
            NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:self.path error:NULL];
            if (!attributes || attributes.fileSize == 0 || attributes.fileSize > self.maxBytes) return NSNull.null;
            return [NSData dataWithContentsOfFile:self.path] ?: NSNull.null;
        }
    }
    return NSNull.null;
}

- (void)writeValue:(id)value toStore:(id<DKSettingsStore>)store {
    switch (self.kind) {
        case DKSettingsValueKindBool:
        case DKSettingsValueKindInteger:
        case DKSettingsValueKindColor:
        case DKSettingsValueKindString:
            if (value == NSNull.null) [store removeObjectForKey:self.key];
            else [store setObject:value forKey:self.key];
            break;
        case DKSettingsValueKindIDSet: {
            NSSet<NSString *> *selected = [NSSet setWithArray:value];
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                if ([selected containsObject:identifier]) continue;
                // 只删合法 ID 且值为布尔开的键（当前值里出现过的）；关的、值不合法的、
                // ID 不合法的键可能是未来版本的配置，保留不动。
                NSNumber *on = [self normalizeBool:[store objectForKey:key] reason:NULL];
                if (DKValidID(identifier) && on.boolValue) [store removeObjectForKey:key];
            }
            for (NSString *identifier in selected) {
                NSString *key = [self.key stringByAppendingString:identifier];
                if (![[self normalizeBool:[store objectForKey:key] reason:NULL] boolValue]) [store setObject:@YES forKey:key];
            }
            break;
        }
        case DKSettingsValueKindIntegerMap: {
            NSDictionary *values = value;
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                if (values[identifier]) continue;
                if (DKValidID(identifier)
                    && [self normalizeInteger:[store objectForKey:key] reason:NULL]) {
                    [store removeObjectForKey:key];
                }
            }
            for (NSString *identifier in values) {
                NSString *key = [self.key stringByAppendingString:identifier];
                if (![[store objectForKey:key] isEqual:values[identifier]]) [store setObject:values[identifier] forKey:key];
            }
            break;
        }
        case DKSettingsValueKindStringMap: {
            NSDictionary *values = value;
            for (NSString *key in [store dk_keysWithPrefix:self.key]) {
                NSString *identifier = [key substringFromIndex:self.key.length];
                if (values[identifier]) continue;
                id text = [self normalizeString:[store objectForKey:key] reason:NULL];
                if (DKValidID(identifier) && [text isKindOfClass:NSString.class]) {
                    [store removeObjectForKey:key];
                }
            }
            for (NSString *identifier in values) {
                NSString *key = [self.key stringByAppendingString:identifier];
                if (![[store objectForKey:key] isEqual:values[identifier]]) [store setObject:values[identifier] forKey:key];
            }
            break;
        }
        case DKSettingsValueKindImage:
            break;
    }
}

@end
