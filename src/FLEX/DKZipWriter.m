// DKZipWriter.m — 无压缩存储模式 ZIP 写入实现（zlib CRC32，支持 ZIP64 条目计数）。

#import "DKZipWriter.h"
#import <CoreFoundation/CoreFoundation.h>
#import <zlib.h>

static void DKZipAppendUInt16(NSMutableData *data, uint16_t value) {
    uint16_t v = CFSwapInt16HostToLittle(value);
    [data appendBytes:&v length:sizeof(v)];
}

static void DKZipAppendUInt32(NSMutableData *data, uint32_t value) {
    uint32_t v = CFSwapInt32HostToLittle(value);
    [data appendBytes:&v length:sizeof(v)];
}

static void DKZipAppendUInt64(NSMutableData *data, uint64_t value) {
    uint64_t v = CFSwapInt64HostToLittle(value);
    [data appendBytes:&v length:sizeof(v)];
}

static NSString *DKZipRelativePath(NSString *path, NSString *rootDir) {
    if (rootDir.length) {
        NSString *root = [rootDir hasSuffix:@"/"] ? [rootDir substringToIndex:rootDir.length - 1] : rootDir;
        NSString *prefix = [root stringByAppendingString:@"/"];
        if ([path hasPrefix:prefix]) {
            NSString *relative = [path substringFromIndex:prefix.length];
            if (relative.length) return relative;
        }
    }
    return path.lastPathComponent.length ? path.lastPathComponent : @"file";
}

static NSError *DKZipError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"DYKiller.Zip" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"ZIP failed"}];
}

static NSData *DKZipLocalHeader(NSData *nameData, uint32_t crc, uint32_t size) {
    NSMutableData *d = [NSMutableData data];
    DKZipAppendUInt32(d, 0x04034b50);
    DKZipAppendUInt16(d, 20);
    DKZipAppendUInt16(d, 0x0800);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt32(d, crc);
    DKZipAppendUInt32(d, size);
    DKZipAppendUInt32(d, size);
    DKZipAppendUInt16(d, (uint16_t)nameData.length);
    DKZipAppendUInt16(d, 0);
    [d appendData:nameData];
    return d;
}

static NSData *DKZipCentralHeader(NSData *nameData, uint32_t crc, uint32_t size, uint32_t offset) {
    NSMutableData *d = [NSMutableData data];
    DKZipAppendUInt32(d, 0x02014b50);
    DKZipAppendUInt16(d, 20);
    DKZipAppendUInt16(d, 20);
    DKZipAppendUInt16(d, 0x0800);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt32(d, crc);
    DKZipAppendUInt32(d, size);
    DKZipAppendUInt32(d, size);
    DKZipAppendUInt16(d, (uint16_t)nameData.length);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt16(d, 0);
    DKZipAppendUInt32(d, 0);
    DKZipAppendUInt32(d, offset);
    [d appendData:nameData];
    return d;
}

static NSData *DKZipEndRecords(uint64_t entryCount, uint64_t centralSize, uint64_t centralOffset) {
    NSMutableData *end = [NSMutableData data];
    // ZIP64 不只看条目数：中央目录偏移/大小触到 UINT32_MAX 哨兵值时，
    // 传统 EOCD 的 32 位字段同样装不下，必须写 ZIP64 记录并把传统字段饱和。
    BOOL needsZip64 = entryCount >= UINT16_MAX || centralSize >= UINT32_MAX || centralOffset >= UINT32_MAX;
    if (needsZip64) {
        uint64_t zip64EndOffset = centralOffset + centralSize;
        DKZipAppendUInt32(end, 0x06064b50);
        DKZipAppendUInt64(end, 44);
        DKZipAppendUInt16(end, 45);
        DKZipAppendUInt16(end, 45);
        DKZipAppendUInt32(end, 0);
        DKZipAppendUInt32(end, 0);
        DKZipAppendUInt64(end, entryCount);
        DKZipAppendUInt64(end, entryCount);
        DKZipAppendUInt64(end, centralSize);
        DKZipAppendUInt64(end, centralOffset);

        DKZipAppendUInt32(end, 0x07064b50);
        DKZipAppendUInt32(end, 0);
        DKZipAppendUInt64(end, zip64EndOffset);
        DKZipAppendUInt32(end, 1);
    }

    uint16_t legacyEntryCount = entryCount >= UINT16_MAX ? UINT16_MAX : (uint16_t)entryCount;
    DKZipAppendUInt32(end, 0x06054b50);
    DKZipAppendUInt16(end, 0);
    DKZipAppendUInt16(end, 0);
    DKZipAppendUInt16(end, legacyEntryCount);
    DKZipAppendUInt16(end, legacyEntryCount);
    DKZipAppendUInt32(end, centralSize >= UINT32_MAX ? UINT32_MAX : (uint32_t)centralSize);
    DKZipAppendUInt32(end, centralOffset >= UINT32_MAX ? UINT32_MAX : (uint32_t)centralOffset);
    DKZipAppendUInt16(end, 0);
    return end;
}

@implementation DKZipWriter

+ (BOOL)createZipAtPath:(NSString *)zipPath
                rootDir:(NSString *)rootDir
                  files:(NSArray<NSString *> *)files
               progress:(DKZipProgressBlock)progress
                  error:(NSError **)error {
    if (!zipPath.length || !files) {
        if (error) *error = DKZipError(-10, @"ZIP destination or file list missing");
        return NO;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parent = zipPath.stringByDeletingLastPathComponent;
    if (parent.length) {
        NSError *dirError = nil;
        if (![fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&dirError] && dirError) {
            if (error) *error = dirError;
            return NO;
        }
    }

    [fm removeItemAtPath:zipPath error:nil];
    if (![fm createFileAtPath:zipPath contents:NSData.data attributes:nil]) {
        if (error) {
            *error = [NSError errorWithDomain:@"DYKiller.Zip"
                                         code:-1
                                     userInfo:@{NSLocalizedDescriptionKey: @"ZIP file creation failed"}];
        }
        return NO;
    }

    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:zipPath];
    if (!handle) {
        if (error) {
            *error = [NSError errorWithDomain:@"DYKiller.Zip"
                                         code:-2
                                     userInfo:@{NSLocalizedDescriptionKey: @"ZIP file handle creation failed"}];
        }
        return NO;
    }

    NSMutableData *central = [NSMutableData data];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    uint32_t offset = 0;
    uint64_t entryCount = 0;
    NSUInteger total = files.count;
    NSUInteger done = 0;

    for (NSString *file in files) {
        NSError *entryError = nil;
        @autoreleasepool {
            do {
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:file isDirectory:&isDir] || isDir) {
                    entryError = DKZipError(-3, [NSString stringWithFormat:@"ZIP source file missing: %@", file]);
                    break;
                }

                NSString *relative = DKZipRelativePath(file, rootDir);
                if ([seenPaths containsObject:relative]) {   // 同一相对路径只写一次（先到者）
                    done++;
                    if (progress) progress((CGFloat)done / (CGFloat)MAX(total, 1));
                    break;
                }
                [seenPaths addObject:relative];
                // 映射读入：大截图/WAV 不再整份拷进内存，CRC 与写入按页触碰。
                NSData *content = [NSData dataWithContentsOfFile:file
                                                         options:NSDataReadingMappedIfSafe
                                                           error:nil]
                    ?: [NSData dataWithContentsOfFile:file]; // 空文件映射可能失败，退回普通读
                NSData *nameData = [relative dataUsingEncoding:NSUTF8StringEncoding];
                if (!content || !nameData.length || nameData.length > UINT16_MAX || content.length > UINT32_MAX) {
                    entryError = DKZipError(-4, [NSString stringWithFormat:@"ZIP entry unsupported: %@", relative]);
                    break;
                }

                uint32_t size = (uint32_t)content.length;
                // crc32 的长度是 32 位 uInt，分块喂避免接近 4GB 时截断。
                uLong crcValue = crc32(0, Z_NULL, 0);
                const Bytef *bytes = content.bytes;
                NSUInteger remaining = content.length;
                while (remaining > 0) {
                    uInt chunk = (uInt)MIN(remaining, (NSUInteger)1 << 30);
                    crcValue = crc32(crcValue, bytes, chunk);
                    bytes += chunk;
                    remaining -= chunk;
                }
                uint32_t crc = (uint32_t)crcValue;
                NSData *local = DKZipLocalHeader(nameData, crc, size);
                if (local.length + content.length > UINT32_MAX - offset) {
                    entryError = DKZipError(-8, @"ZIP32 data offset overflow");
                    break;
                }
                @try {
                    [handle writeData:local];
                    [handle writeData:content];
                } @catch (NSException *exception) {
                    entryError = DKZipError(-5, exception.reason ?: @"ZIP entry write failed");
                    break;
                }
                [central appendData:DKZipCentralHeader(nameData, crc, size, offset)];

                offset += (uint32_t)(local.length + content.length);
                entryCount++;
                done++;
                if (progress) progress((CGFloat)done / (CGFloat)MAX(total, 1));
            } while (NO);
        }
        if (entryError) {
            [handle closeFile];
            if (error) *error = entryError;
            return NO;
        }
    }

    if (central.length > UINT32_MAX) {
        [handle closeFile];
        if (error) *error = DKZipError(-9, @"ZIP32 central directory overflow");
        return NO;
    }
    uint64_t centralOffset = offset;
    uint64_t centralSize = central.length;
    @try {
        [handle writeData:central];
    } @catch (NSException *exception) {
        [handle closeFile];
        if (error) *error = DKZipError(-6, exception.reason ?: @"ZIP central directory write failed");
        return NO;
    }
    NSData *end = DKZipEndRecords(entryCount, centralSize, centralOffset);
    @try {
        [handle writeData:end];
    } @catch (NSException *exception) {
        [handle closeFile];
        if (error) *error = DKZipError(-7, exception.reason ?: @"ZIP footer write failed");
        return NO;
    }
    [handle closeFile];
    return YES;
}

@end
