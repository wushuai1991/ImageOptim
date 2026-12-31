#import "ImageOptimController.h"
#import "FilesController.h"
#import "RevealButtonCell.h"
#import "Backend/Job.h"
#import "JobProxy.h"
#import "File.h"
#import "Backend/Workers/Worker.h"
#import "PrefsController.h"
#import "MyTableView.h"
#import "SharedPrefs.h"
#include <mach/mach_host.h>
#include <mach/host_info.h>
#import <Quartz/Quartz.h>
#include <stdatomic.h>

@interface ImageOptimController () <IMStatusTotalsObserver>
@end

@implementation ImageOptimController

extern int quitWhenDone;

static const char *kIMPreviewPanelContext = "preview";

// 状态栏统计缓存。
// statusBarDirty 表示"自上次统计后是否有变化"，用 C11 原子量在 KVO（主线程）与统计队列
// （后台）之间传递，避免为这个标记再加一把锁去和主线程抢。
static atomic_bool statusBarDirty = true;
static atomic_bool statusBarRetryScheduled = false;
static CFAbsoluteTime statusBarLastScan = 0;
static NSString *statusBarCachedText = nil;
static BOOL statusBarCachedSelectable = NO;

@synthesize filesController;

- (void)applicationWillFinishLaunching:(NSNotification *)unused {
    if (quitWhenDone) {
        [NSApp hide:self];
    }

    NSMutableDictionary *defs = [NSMutableDictionary dictionaryWithContentsOfFile:[[NSBundle mainBundle] pathForResource:@"defaults" ofType:@"plist"]];

    NSUInteger maxTasks = [[NSProcessInfo processInfo] activeProcessorCount];

    defs[@"RunConcurrentFiles"] = @(maxTasks);
    defs[@"RunConcurrentDirscans"] = @((int)ceil((double)maxTasks / 3.9));

    // Use lighter defaults on slower machines
    if (maxTasks <= 4) {
        defs[@"PngOutEnabled"] = @(NO);
        if (maxTasks <= 2) {
            defs[@"PngCrush2Enabled"] = @(NO);
        }
    }

    NSUserDefaults *userDefaults = [NSUserDefaults standardUserDefaults];
    [userDefaults registerDefaults:defs];

    [self initStatusbarWithDefaults:userDefaults];

    IOSharedPrefsCopy(userDefaults);

    [filesController configureWithTableView:tableView];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(observeNotification:) name:kJobQueueFinished object:filesController];

    NSArray *monospaceFontColumns = @[
        fileColumn,
        sizeColumn,
        originalSizeColumn,
        savingsColumn,
        bestToolColumn,
    ];
    for (NSTableColumn *column in monospaceFontColumns) {
        NSFont *font = [NSFont systemFontOfSize:13];
        if ([NSFont respondsToSelector:@selector(monospacedDigitSystemFontOfSize:weight:)]) {
            if (@available(macOS 10.11, *)) {
                font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
            } else {
                // Fallback on earlier versions
            }
        }
        [column.dataCell setFont:font];
    }

    [NSApp setServicesProvider:self];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:kJobQueueFinished object:filesController];
    [credits removeObserver:self forKeyPath:@"effectiveAppearance"];
}

- (void)handleServices:(NSPasteboard *)pboard
              userData:(NSString *)userData
                 error:(NSString **)error {
    // Finder 服务现在以 file URL（public.file-url）传文件，不再是路径字符串列表
    NSArray<NSURL *> *urls = [pboard readObjectsForClasses:@[ [NSURL class] ]
                                                  options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
    if ([urls count] > 0) {
        [filesController addURLsInBackground:urls];
    }
}

static void appendFormatNameIfLossyEnabled(NSUserDefaults *defs, NSString *name, NSString *key, NSMutableArray *arr) {
    NSInteger q = [defs integerForKey:key];
    if (q > 0 && q < 100) {
        [arr addObject:[NSString stringWithFormat:@"%@ %ld%%", name, q]];
    }
}

- (void)initStatusbarWithDefaults:(NSUserDefaults *)defs {
    [[statusBarLabel cell] setBackgroundStyle:NSBackgroundStyleRaised];

    static BOOL overallAvg = NO;
    static NSString *defaultText;
    defaultText = statusBarLabel.stringValue;
    NSByteCountFormatter *sizeFormatter = [[NSByteCountFormatter alloc] init];

    static NSNumberFormatter *percFormatter;
    percFormatter = [NSNumberFormatter new];

    if (quitWhenDone) {
        defaultText = NSLocalizedString(@"ImageOptim will quit when optimizations are complete", @"status bar");
    }

    [percFormatter setMaximumFractionDigits:1];
    [percFormatter setNumberStyle:NSNumberFormatterPercentStyle];

    statusBarUpdateQueue = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0,
                                                  dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0));
    dispatch_source_set_event_handler(statusBarUpdateQueue, ^{
        // 抢脏标记：没抢到说明上次统计之后没有任何变化，直接复用缓存，
        // 空闲时不再做全量遍历（旧实现是每 10Hz 无条件扫一遍所有文件）。
        BOOL needsUpdate = atomic_exchange(&statusBarDirty, false);

        // 限流：距上次统计不足 100ms 就先不扫，安排 100ms 后再触发一次。
        // 旧实现靠 usleep(100000) 阻塞一个 GCD 线程来限流。
        if (needsUpdate && (CFAbsoluteTimeGetCurrent() - statusBarLastScan) < 0.1) {
            atomic_store(&statusBarDirty, true);
            if (!atomic_exchange(&statusBarRetryScheduled, true)) {
                // 注意：dispatch_after 的第二个参数是 queue，不是 source
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                               dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                                   atomic_store(&statusBarRetryScheduled, false);
                                   dispatch_source_merge_data(self->statusBarUpdateQueue, 1);
                               });
            }
            needsUpdate = NO;
        }

        if (!needsUpdate && statusBarCachedText) {
            NSString *cachedStr = statusBarCachedText;
            BOOL cachedSelectable = statusBarCachedSelectable;
            dispatch_async(dispatch_get_main_queue(), ^() {
                [self->statusBarLabel setStringValue:cachedStr];
                [self->statusBarLabel setSelectable:cachedSelectable];
            });
            return;
        }

        // 统计由 FilesController 增量维护，这里只取 O(1) 快照（不再遍历 content）
        const IMStatusTotals totals = [self->filesController statusTotalsSnapshot];

        NSString *str = defaultText;
        BOOL selectable = NO;
        if (totals.optimizedFileCount > 1 && totals.bytesTotal) {
            const double savedTotal = 1.0 - (double)totals.optimizedTotal / (double)totals.bytesTotal;
            const double savedAvg = totals.optimizedFractionTotal / (double)totals.optimizedFileCount;
            if (savedTotal > 0.001) {
                if (savedTotal * 0.8 > savedAvg) {
                    overallAvg = YES;
                } else if (savedAvg * 0.8 > savedTotal) {
                    overallAvg = NO;
                }

                NSString *fmtStr;
                double avgNum;
                if (overallAvg) {
                    fmtStr = NSLocalizedString(@"Saved %@ out of %@. %@ overall (up to %@ per file)", "total ratio, status bar");
                    avgNum = savedTotal;
                } else {
                    fmtStr = NSLocalizedString(@"Saved %@ out of %@. %@ per file on average (up to %@)", "per file avg, status bar");
                    avgNum = savedAvg;
                }

                const long long bytesSaved = totals.bytesTotal - totals.optimizedTotal;

                str = [NSString stringWithFormat:fmtStr,
                                                 [sizeFormatter stringFromByteCount:bytesSaved],
                                                 [sizeFormatter stringFromByteCount:totals.bytesTotal],
                                                 [percFormatter stringFromNumber:@(avgNum)],
                                                 [percFormatter stringFromNumber:@(totals.maxOptimizedFraction)]];
                selectable = YES;
            }
        } else if ([defs boolForKey:@"GuetzliEnabled"]) {
            str = @"Warning: Guetzli tool enabled. Optimizations may take a very long time.";
        } else if ([defs boolForKey:@"LossyEnabled"]) {
            NSMutableArray *arr = [NSMutableArray new];
            appendFormatNameIfLossyEnabled(defs, @"JPEG", @"JpegOptimMaxQuality", arr);
            appendFormatNameIfLossyEnabled(defs, @"PNG", @"PngMinQuality", arr);
            appendFormatNameIfLossyEnabled(defs, @"GIF", @"GifQuality", arr);
            if ([arr count]) {
                str = [NSString stringWithFormat:@"%@ (%@)",
                                                 NSLocalizedString(@"Lossy minification enabled", @"status bar"),
                                                 [arr componentsJoinedByString:@", "]];
            }
        } else if (totals.busyFileCount > 0) {
            str = @"";
        }

        // 缓存本次结果，供"没有变化"的事件直接复用
        @synchronized(self->filesController) {
            statusBarLastScan = CFAbsoluteTimeGetCurrent();
            statusBarCachedText = str;
            statusBarCachedSelectable = selectable;
        }

        dispatch_async(dispatch_get_main_queue(), ^() {
            [self->statusBarLabel setStringValue:str];
            [self->statusBarLabel setSelectable:selectable];
            // 停用/启用「停止」按钮要在主线程改 selectedObjects 派生状态
            [self->filesController updateStoppableState];
        });
    });
    dispatch_resume(statusBarUpdateQueue);

    // 只观察 O(1) 的属性。以前还观察 arrangedObjects.@sum.byteSizeOptimized，
    // 那会让 NSArrayController 在任一文件属性变化时对全部对象求和（O(n)/次）。
    [filesController setStatusTotalsObserver:self];
    [filesController addObserver:self forKeyPath:@"isBusy" options:0 context:nil];
    [filesController addObserver:self forKeyPath:@"arrangedObjects.@count" options:0 context:nil];
    [filesController addObserver:self forKeyPath:@"selectionIndexes" options:0 context:(void *)kIMPreviewPanelContext];

    [self updateStatusBar]; // Initial display

    [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification
                                                      object:defs
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
                                                      [self updateStatusBar];
                                                  }];
}

- (void)updateStatusBar {
    atomic_store(&statusBarDirty, true);
    dispatch_source_merge_data(statusBarUpdateQueue, 1);
}

- (void)statusTotalsDidChange {
    // 主线程回调：只置脏标记并合并事件，真正的取数与排版在统计队列上做
    [self updateStatusBar];
}

- (void)awakeFromNib {
    if (quitWhenDone) {
        [NSApp hide:self];
    }

    RevealButtonCell *cell = [[tableView tableColumnWithIdentifier:@"filename"] dataCell];
    [cell setInfoButtonAction:@selector(openInFinder:)];
    [cell setTarget:tableView];

    [credits setString:@""];

    // this creates and sets the text for textview
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            [self loadCreditsHTML:nil];
        }
    });
    [credits addObserver:self forKeyPath:@"effectiveAppearance" options:0 context:nil];
}

- (void)loadCreditsHTML:(id)_unused {
    static const char header[] = "<!DOCTYPE html>\
    <meta charset=utf-8>\
    <style>\
    html,body {font:11px/1.5 'Lucida Grande', sans-serif; color: #000; background: transparent; margin:0;}\
    </style>\
    <title>Credits</title>";

    NSMutableData *html = [NSMutableData dataWithBytes:header length:sizeof(header)];
    NSString*creditsPath = [[NSBundle mainBundle] pathForResource:@"Credits" ofType:@"html"];
    NSData *creditsData = [NSData dataWithContentsOfFile:creditsPath];
    if (!creditsData) {
        return;
    }
    [html appendData:creditsData];
    NSAttributedString *tmpStr = [[NSAttributedString alloc]
              initWithHTML:html
        documentAttributes:nil];

    if (!tmpStr) return;
    dispatch_async(dispatch_get_main_queue(), ^() {
        @try {
            [self->credits setEditable:YES];
            [self->credits insertText:tmpStr replacementRange:NSMakeRange(0, 0)];
            [self->credits setEditable:NO];
            [self adaptCreditsAppearance];
        } @catch (id) { /*nothing*/
        }
    });
}

- (BOOL)isDarkMode {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 101400
    if (@available(macOS 10.14, *)) {
        NSAppearanceName bestAppearance = [credits.effectiveAppearance bestMatchFromAppearancesWithNames:@[ NSAppearanceNameAqua, NSAppearanceNameDarkAqua ]];
        return [bestAppearance isEqualToString:NSAppearanceNameDarkAqua];
    }
#endif
    return false;
}

- (void)adaptCreditsAppearance {
    credits.textColor = [self isDarkMode] ? [NSColor whiteColor] : [NSColor blackColor];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    // Defer and coalesce statusbar updates
    atomic_store(&statusBarDirty, true);
    dispatch_source_merge_data(statusBarUpdateQueue, 1);

    if (object == credits && [keyPath isEqualToString:@"effectiveAppearance"]) {
        [self adaptCreditsAppearance];
    }

    if (context == kIMPreviewPanelContext) {
        [previewPanel reloadData];
    }
}

- (void)observeNotification:(NSNotification *)notif {
    if (!filesController.isBusy) {
        if (quitWhenDone) {
            [NSApp terminate:self];
        } else if ([[NSUserDefaults standardUserDefaults] boolForKey:@"BounceDock"]) {
            [NSApp requestUserAttention:NSInformationalRequest];
        }
    }
}

// invoked by Dock
- (void)application:(NSApplication *)sender openFiles:(NSArray *)paths {
    [filesController setRow:-1];
    [sender replyToOpenOrPrint:[filesController addPaths:paths] ? NSApplicationDelegateReplySuccess : NSApplicationDelegateReplyFailure];
}

- (IBAction)quickLookAction:(id)sender {
    [tableView performSelector:@selector(quickLook)];
}

- (IBAction)revert:(id)sender {
    [filesController revert];
}

- (IBAction)stop:(id)sender {
    [filesController stopSelected];
}

- (IBAction)startAgain:(id)sender {
    // alt-click on a button (this is used from menu too, but alternative menu item covers that anyway
    BOOL onlyOptimized = !!([[NSApp currentEvent] modifierFlags] & NSEventModifierFlagOption);
    [filesController startAgainOptimized:onlyOptimized];
}

- (IBAction)startAgainOptimized:(id)sender {
    [filesController startAgainOptimized:YES];
}

- (IBAction)clearComplete:(id)sender {
    [filesController clearComplete];
}

- (IBAction)showPrefs:(id)sender {
    if (!prefsController) {
        prefsController = [PrefsController new];
    }
    [prefsController showWindow:self];
}

- (IBAction)showLossyPrefs:(id)sender {
    if (!prefsController) {
        prefsController = [PrefsController new];
    }
    [prefsController showLossySettings:sender];
}

- (IBAction)openApiHomepage:(id)sender {
    [self openURL:@"https://imageoptim.com/app-api"];
}

- (IBAction)openHomepage:(id)sender {
    [self openURL:@"https://imageoptim.com"];
}

/// 本项目是 fork，没有自己的 Sparkle 更新源；官方更新源会用官方版本覆盖本应用，
/// 所以「检查更新」只打开发布页，由用户手动下载。
- (IBAction)openReleasesPage:(id)sender {
    [self openURL:@"https://github.com/wushuai1991/ImageOptim/releases"];
}

- (IBAction)viewSource:(id)sender {
    [self openURL:@"https://imageoptim.com/source"];
}

- (IBAction)openDonationPage:(id)sender {
    [self openURL:@"https://imageoptim.com/donate.html"];
}

- (void)openURL:(NSString *)stringURL {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:stringURL]];
}

- (IBAction)browseForFiles:(id)sender {
    NSOpenPanel *oPanel = [NSOpenPanel openPanel];

    [oPanel setAllowsMultipleSelection:YES];
    [oPanel setCanChooseDirectories:YES];
    [oPanel setResolvesAliases:YES];
    [oPanel setAllowedFileTypes:[filesController fileTypes]];

    [oPanel beginSheetModalForWindow:[tableView window]
                   completionHandler:^(NSInteger returnCode) {
                       if (returnCode == NSModalResponseOK) {
                           NSWindow *myWindow = [self->tableView window];
                           [myWindow setStyleMask:[myWindow styleMask] | NSWindowStyleMaskResizable];
                           [self->filesController setRow:-1];
                           [self->filesController addURLs:oPanel.URLs];
                       }
                   }];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)theApplication {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)n {
    [filesController cleanup];
}

- (NSString *)version {
    return [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"];
}

// Quick Look panel support
- (BOOL)acceptsPreviewPanelControl:(QLPreviewPanel *)panel;
{
    return YES;
}

- (void)beginPreviewPanelControl:(QLPreviewPanel *)panel {
    // This document is now responsible of the preview panel
    // It is allowed to set the delegate, data source and refresh panel.
    previewPanel = panel;
    panel.delegate = self;
    panel.dataSource = self;
}

- (void)endPreviewPanelControl:(QLPreviewPanel *)panel {
    // This document loses its responsisibility on the preview panel
    // Until the next call to -beginPreviewPanelControl: it must not
    // change the panel's delegate, data source or refresh it.
    previewPanel = nil;
}

// Quick Look panel data source
- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel *)panel {
    return [[filesController selectedObjects] count];
}

- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel *)panel previewItemAtIndex:(NSInteger)index {
    return [filesController selectedObjects][index];
}

// Quick Look panel delegate
- (BOOL)previewPanel:(QLPreviewPanel *)panel handleEvent:(NSEvent *)event {
    // redirect all key down events to the table view
    if ([event type] == NSEventTypeKeyDown) {
        [tableView keyDown:event];
        return YES;
    }
    return NO;
}

- (BOOL)validateMenuItem:(NSMenuItem *)menuItem {
    SEL action = [menuItem action];
    if (action == @selector(startAgain:)) {
        return [filesController canStartAgainOptimized:NO];
    } else if (action == @selector(startAgainOptimized:)) {
        return [filesController canStartAgainOptimized:YES];
    } else if (action == @selector(clearComplete:)) {
        return [filesController canClearComplete];
    } else if (action == @selector(revert:)) {
        return [filesController canRevert];
    } else if (action == @selector(stop:)) {
        return [filesController isStoppable];
    }

    return [menuItem isEnabled];
}

// This delegate method provides the rect on screen from which the panel will zoom.
- (NSRect)previewPanel:(QLPreviewPanel *)panel sourceFrameOnScreenForPreviewItem:(id<QLPreviewItem>)item {
    NSInteger index = [[filesController arrangedObjects] indexOfObject:item];
    if (index == NSNotFound) {
        return NSZeroRect;
    }

    NSRect iconRect = [tableView frameOfCellAtColumn:0 row:index];

    // check that the icon rect is visible on screen
    NSRect visibleRect = [tableView visibleRect];

    if (!NSIntersectsRect(visibleRect, iconRect)) {
        return NSZeroRect;
    }

    // convert icon rect to screen coordinates
    iconRect.origin = [tableView convertPoint:iconRect.origin toView:nil];
    iconRect = [tableView.window convertRectToScreen:iconRect];

    return iconRect;
}

@end
