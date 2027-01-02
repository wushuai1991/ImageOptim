//
//  PrefsController.m
//
//  Created by porneL on 24.wrz.07.
//

#import "PrefsController.h"
#import "ImageOptimController.h"
#import "Transformers.h"

static const char *kGuetzliContext = "guetzli";

@implementation PrefsController

- (instancetype)init {
    if ((self = [super initWithWindowNibName:@"PrefsController"])) {
        CeilFormatter *cf = [CeilFormatter new];
        [NSValueTransformer setValueTransformer:cf forName:@"CeilFormatter"];

        DisabledColor *dc = [DisabledColor new];
        [NSValueTransformer setValueTransformer:dc forName:@"DisabledColor"];

        [[NSUserDefaults standardUserDefaults] addObserver:self forKeyPath:@"GuetzliEnabled" options:0 context:(void *)kGuetzliContext];

        // 旧版启用 Guetzli 时会强制打开「剥离 JPEG 元信息」。现在 Guetzli 会保留元信息，撤销当时的强制设置
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults boolForKey:@"JpegTranStripAllSetByGuetzli"]) {
            [defaults removeObjectForKey:@"JpegTranStripAll"];
            [defaults removeObjectForKey:@"JpegTranStripAllSetByGuetzli"];
        }
    }
    return self;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)defaults
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (context == (void *)kGuetzliContext) {
        if ([defaults boolForKey:@"GuetzliEnabled"]) {
            if (!notified) {
                notified = YES;
                [self warnGuetzliSlowness];
            }
            if ([defaults integerForKey:@"JpegOptimMaxQuality"] < 85) {
                [defaults setInteger:85 forKey:@"JpegOptimMaxQuality"];
            }
        }
    }
}

- (NSBox *)resizeGroupTitle:(NSString *)title content:(NSArray<NSView *> *)rows {
    NSBox *box = [[NSBox alloc] initWithFrame:NSZeroRect];
    box.title = title;
    box.titlePosition = NSAtTop;
    NSStackView *stack = [NSStackView stackViewWithViews:rows];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-12],
    ]];
    return box;
}

- (NSStackView *)resizeRow:(NSString *)label control:(NSView *)control {
    NSTextField *labelField = [NSTextField labelWithString:label];
    labelField.alignment = NSTextAlignmentRight;
    [labelField.widthAnchor constraintEqualToConstant:240].active = YES;
    NSStackView *row = [NSStackView stackViewWithViews:@[ labelField, control ]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.spacing = 8;
    return row;
}

- (NSTextField *)resizeNumberFieldKey:(NSString *)key {
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 80, 22)];
    NSNumberFormatter *fmt = [NSNumberFormatter new];
    fmt.allowsFloats = NO;
    fmt.minimum = @0;
    fmt.maximum = @65535;
    field.formatter = fmt;
    [field.widthAnchor constraintEqualToConstant:80].active = YES;
    NSUserDefaultsController *dc = [NSUserDefaultsController sharedUserDefaultsController];
    [field bind:NSValueBinding toObject:dc withKeyPath:[@"values." stringByAppendingString:key] options:nil];
    return field;
}

/// 偏好面板新增「尺寸」页：默认比例 80%，支持长边/宽高/适配框，高级项含采样算法、质量与不放大。
- (void)setupResizeTab {
    if (!self.tabs) return;
    for (NSTabViewItem *item in self.tabs.tabViewItems) {
        if ([item.identifier isEqual:@"resize"]) return;
    }
    NSUserDefaultsController *dc = [NSUserDefaultsController sharedUserDefaultsController];

    NSButton *enable = [NSButton checkboxWithTitle:@"Enable pixel resize (lossy)" target:nil action:nil];
    [enable bind:NSValueBinding toObject:dc withKeyPath:@"values.ResizeEnabled" options:nil];

    NSPopUpButton *modePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 24) pullsDown:NO];
    [modePopup addItemsWithTitles:@[ @"Percent", @"LongEdge", @"Width", @"Height", @"Box" ]];
    [modePopup bind:@"selectedValue" toObject:dc withKeyPath:@"values.ResizeMode" options:nil];

    NSPopUpButton *filterPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 24) pullsDown:NO];
    [filterPopup addItemsWithTitles:@[ @"Mitchell", @"CatmullRom", @"Linear", @"Nearest" ]];
    [filterPopup bind:@"selectedValue" toObject:dc withKeyPath:@"values.ResizeFilter" options:nil];

    NSButton *noUpscale = [NSButton checkboxWithTitle:@"Do not upscale" target:nil action:nil];
    [noUpscale bind:NSValueBinding toObject:dc withKeyPath:@"values.ResizeNoUpscale" options:nil];

    NSBox *common = [self resizeGroupTitle:@"Common" content:@[
        [self resizeRow:@"Mode:" control:modePopup],
        [self resizeRow:@"Percent (%) [default]:" control:[self resizeNumberFieldKey:@"ResizePercent"]],
        [self resizeRow:@"Long edge (px):" control:[self resizeNumberFieldKey:@"ResizeLongEdge"]],
        [self resizeRow:@"Width (px):" control:[self resizeNumberFieldKey:@"ResizeWidth"]],
        [self resizeRow:@"Height (px) / Box height:" control:[self resizeNumberFieldKey:@"ResizeHeight"]],
    ]];
    NSBox *advanced = [self resizeGroupTitle:@"Advanced" content:@[
        noUpscale,
        [self resizeRow:@"Filter:" control:filterPopup],
        [self resizeRow:@"JPEG quality (0 = JPEG setting):" control:[self resizeNumberFieldKey:@"ResizeQuality"]],
    ]];

    NSStackView *stack = [NSStackView stackViewWithViews:@[ enable, common, advanced ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 660, 300)];
    [view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:view.topAnchor constant:12],
    ]];
    NSTabViewItem *item = [[NSTabViewItem alloc] initWithIdentifier:@"resize"];
    item.label = @"Size";
    item.view = view;
    [self.tabs addTabViewItem:item];
}

- (void)windowDidLoad {
    [super windowDidLoad];
    [self setupResizeTab];
}

- (void)warnGuetzliSlowness {
    NSAlert *alert = [NSAlert new];
    alert.alertStyle = NSAlertStyleWarning;
    alert.messageText = NSLocalizedString(@"Guetzli is very slow", "alert box");
    alert.informativeText = NSLocalizedString(@"It can take up to 30 minutes per image. Your system may be unresponsive while Guetzli is running.", "alert box");
    [alert beginSheetModalForWindow:[self window] completionHandler:nil];
}

- (IBAction)showLossySettings:(id)sender {
    [self showWindow:sender];
    [self.tabs selectTabViewItemAtIndex:1];
}

- (IBAction)showHelp:(id)sender {
    NSInteger tag = [sender tag];

    [[self window] setHidesOnDeactivate:NO];

    NSString *locBookName = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleHelpBookName"];
    NSString *anchors[] = { @"general", @"jpegoptim", @"optipng", @"optipng", @"pngcrush", @"pngout" };
    NSString *anchor = @"main";

    if (tag >= 1 && tag <= 6) {
        anchor = anchors[tag - 1];
    }
    [[NSHelpManager sharedHelpManager] openHelpAnchor:anchor inBook:locBookName];
}

// This doesn't belong here :(
- (BOOL)svgSupported {
    NSFileManager *fm = [NSFileManager defaultManager];
    return [fm isExecutableFileAtPath:@"/usr/local/bin/node"] || [fm isExecutableFileAtPath:@"/opt/homebrew/bin/node"];
}
@end
