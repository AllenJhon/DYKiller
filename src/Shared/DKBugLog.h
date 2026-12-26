// DKBugLog.h — Bug 记录：异常与关键错误落盘，设置里查看/复制/分享。正式包可用，不自动上传。
#ifndef DKBugLog_h
#define DKBugLog_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 记录一条 bug 并弹提示（带「复制日志」一键复制）；同类错误节流，弹窗不重复轰炸。
/// 任意线程可调；内部全程 @try，记录失败静默，绝不影响业务。
void DKBugLogRecord(NSString *module, NSString *message);

/// 只记录不弹窗（已有模态提示的场景用，如备份失败弹窗后）。
void DKBugLogRecordQuiet(NSString *module, NSString *message);

/// 记录 NSError：拼 domain/code/localizedDescription 与 context。
void DKBugLogRecordError(NSString *module, NSError *error, NSString *context, BOOL prompt);

/// 安装未捕获异常记录：链式调用原 handler，不吞崩溃。重复调用无副作用。
void DKBugLogInstallExceptionHandler(void);

/// 当前记录条数。
NSUInteger DKBugLogCount(void);

/// 导出全部日志文本（头部含插件/iOS/抖音版本）；无记录返回说明文字。
NSString *DKBugLogExportText(void);

/// 清空全部记录。
void DKBugLogClear(void);

#ifdef __cplusplus
}
#endif

#endif /* DKBugLog_h */
