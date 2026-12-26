// DKBugLogSettings.xm — Bug 记录设置页：查看/复制/分享/清空，并安装异常捕获。
#import "DKBugLog.h"
#import "DKKeys.h"
#import "DKSettings.h"

@interface DKBugLogViewController : UIViewController
@end

@implementation DKBugLogViewController {
    UITextView *_textView;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Bug 记录";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    _textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _textView.editable = NO;
    _textView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    _textView.text = DKBugLogExportText();
    [self.view addSubview:_textView];
    self.navigationItem.rightBarButtonItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"分享" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(dkShare)],
        [[UIBarButtonItem alloc] initWithTitle:@"复制" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(dkCopy)],
    ];
}
- (void)dkCopy {
    UIPasteboard.generalPasteboard.string = DKBugLogExportText();
    self.title = @"已复制";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ self.title = @"Bug 记录"; });
}
- (void)dkShare {
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[ DKBugLogExportText() ]
                                          applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItems.firstObject;
    [self presentViewController:share animated:YES completion:nil];
}
@end

static void DKOpenBugLogPage(UIViewController *presenter) {
    NSUInteger count = DKBugLogCount();
    NSString *countDetail = count ? [NSString stringWithFormat:@"%lu 条", (unsigned long)count] : @"暂无记录";
    AWESettingItemModel *view = DKMakeAction([DKKeyBugLogPage stringByAppendingString:@"#view"],
        @"查看日志", countDetail, ^(__unused AWESettingItemModel *item, UIViewController *page) {
            DKBugLogViewController *vc = [DKBugLogViewController new];
            if (page.navigationController) [page.navigationController pushViewController:vc animated:YES];
            else [page presentViewController:[[UINavigationController alloc] initWithRootViewController:vc]
                                    animated:YES completion:nil];
        });
    AWESettingItemModel *copy = DKMakeAction([DKKeyBugLogPage stringByAppendingString:@"#copy"],
        @"复制全部日志", @"", ^(__unused AWESettingItemModel *item, UIViewController *page) {
            UIPasteboard.generalPasteboard.string = DKBugLogExportText();
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制"
                message:@"日志已复制到剪贴板，可直接粘贴发给老板。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
            [page presentViewController:alert animated:YES completion:nil];
        });
    AWESettingItemModel *share = DKMakeAction([DKKeyBugLogPage stringByAppendingString:@"#share"],
        @"分享日志", @"", ^(__unused AWESettingItemModel *item, UIViewController *page) {
            UIActivityViewController *activity =
                [[UIActivityViewController alloc] initWithActivityItems:@[ DKBugLogExportText() ]
                                                  applicationActivities:nil];
            activity.popoverPresentationController.sourceView = page.view;
            activity.popoverPresentationController.sourceRect =
                CGRectMake(CGRectGetMidX(page.view.bounds), CGRectGetMidY(page.view.bounds), 1, 1);
            [page presentViewController:activity animated:YES completion:nil];
        });
    AWESettingItemModel *clear = DKSettingsMarkDestructive(DKMakeAction(
        [DKKeyBugLogPage stringByAppendingString:@"#clear"], @"清空记录", @"",
        ^(__unused AWESettingItemModel *item, UIViewController *page) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清空 bug 记录？"
                message:@"清空后无法恢复。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive
                handler:^(__unused UIAlertAction *action) {
                    DKBugLogClear();
                    DKSettingsReloadCurrentPage();
                }]];
            [page presentViewController:alert animated:YES completion:nil];
        }));
    for (AWESettingItemModel *item in @[ view, copy, share, clear ]) DKSettingsWithoutBackup(item);
    DKSettingsPushNotedSections(presenter, @"Bug 记录",
        @"插件遇到异常或关键错误时自动记录（最多保留最近 200 条，已脱敏，不自动上传）。"
        @"遇到问题时复制或分享日志发给老板即可。",
        @[ DKSettingsMakeSection(nil, nil, @[ view, copy, share ]),
           DKSettingsMakeSection(nil, nil, @[ clear ]) ]);
}

%ctor {
    DKBugLogInstallExceptionHandler();
    DKSettingsRegister(DKKeyBugLogPage, ^AWESettingItemModel *{
        NSUInteger count = DKBugLogCount();
        NSString *detail = count ? [NSString stringWithFormat:@"%lu 条", (unsigned long)count] : @"暂无记录";
        return DKSettingsWithoutBackup(DKMakeAction(DKKeyBugLogPage, @"Bug 记录", detail,
            ^(__unused AWESettingItemModel *item, UIViewController *presenter) {
                DKOpenBugLogPage(presenter);
            }));
    });
}
