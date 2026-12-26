// DKMediaDownloader.h — 顺序下载：候选与镜像逐个重试，校验不过就换下一个地址。
#ifndef DKMediaDownloader_h
#define DKMediaDownloader_h

#import "DKMediaSaveItem.h"

// 校验通过返回 nil，否则返回原因。
typedef NSString *(^DKMediaValidator)(NSURL *file);
typedef void (^DKMediaFetchCompletion)(NSURL *file, DKMediaCandidate *candidate, NSString *url, NSString *error);

@interface DKMediaDownloader : NSObject
- (instancetype)initWithDirectory:(NSURL *)directory;
// 当前下载任务的进度，0–1。
@property (atomic, readonly) double fraction;
// maxBytes 为单文件字节上限（<=0 时用默认上限）；仅接受 https 地址与 https 重定向。
// 已有 fetch 进行中时重叠调用立即以错误完成，不覆盖进行中的任务。
- (void)fetch:(NSArray<DKMediaCandidate *> *)candidates
       accept:(NSString *)accept
     maxBytes:(long long)maxBytes
     validate:(DKMediaValidator)validate
   completion:(DKMediaFetchCompletion)completion;
- (void)cancel;
@end

#endif
