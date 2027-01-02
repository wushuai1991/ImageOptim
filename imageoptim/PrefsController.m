//
//  PrefsController.m
//
//  Created by porneL on 24.wrz.07.
//

#import "PrefsController.h"
#import "ImageOptimController.h"
#import "Transformers.h"

/// 把存储用的英文键映射为界面显示的中文选项，再反向映射回设置值
@interface IOChoiceTransformer : NSValueTransformer
@property (copy) NSDictionary<NSString *, NSString *> *displayByValue;
@end
@implementation IOChoiceTransformer
+ (BOOL)allowsReverseTransformation { return YES; }
- (id)transformedValue:(id)value { return self.displayByValue[value] ?: value; }
- (id)reverseTransformedValue:(id)value {
    for (NSString *key in self.displayByValue) {
        if ([self.displayByValue[key] isEqual:value]) return key;
    }
    return value;
}
@end

static const char *kGuetzliContext = "guetzli";

@implementation PrefsController

- (instancetype)init {
    if ((self = [super initWithWindowNibName:@"PrefsController"])) {
        IOChoiceTransformer *modeTransformer = [IOChoiceTransformer new];
        modeTransformer.displayByValue = @{
            @"Percent": @"按比例（默认）", @"LongEdge": @"限制长边", @"Width": @"指定宽度", @"Height": @"指定高度", @"Box": @"适配到宽×高框内",
        };
        [NSValueTransformer setValueTransformer:modeTransformer forName:@"ResizeModeDisplay"];
        IOChoiceTransformer *filterTransformer = [IOChoiceTransformer new];
        filterTransformer.displayByValue = @{
            @"Mitchell": @"Mitchell（默认，均衡）", @"CatmullRom": @"CatmullRom（更锐）",
            @"Linear": @"Linear（线性，快）", @"Nearest": @"Nearest（最近邻）",
        };
        [NSValueTransformer setValueTransformer:filterTransformer forName:@"ResizeFilterDisplay"];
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
    stack.spacing = 4;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:8],
        [stack.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-8],
        [stack.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:6],
        [stack.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-6],
    ]];
    return box;
}

- (NSStackView *)resizeRow:(NSString *)label control:(NSView *)control {
    NSTextField *labelField = [NSTextField labelWithString:label];
    labelField.alignment = NSTextAlignmentRight;
    [labelField.widthAnchor constraintEqualToConstant:290].active = YES;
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

    NSButton *enable = [NSButton checkboxWithTitle:@"启用像素尺寸缩放（有损）" target:nil action:nil];
    [enable bind:NSValueBinding toObject:dc withKeyPath:@"values.ResizeEnabled" options:nil];

    NSPopUpButton *modePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 24) pullsDown:NO];
    [modePopup addItemsWithTitles:@[ @"按比例（默认）", @"限制长边", @"指定宽度", @"指定高度", @"适配到宽×高框内" ]];
    [modePopup bind:@"selectedValue" toObject:dc withKeyPath:@"values.ResizeMode"
            options:@{ NSValueTransformerNameBindingOption : @"ResizeModeDisplay" }];

    NSPopUpButton *filterPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 24) pullsDown:NO];
    [filterPopup addItemsWithTitles:@[ @"Mitchell（默认，均衡）", @"CatmullRom（更锐）", @"Linear（线性，快）", @"Nearest（最近邻）" ]];
    [filterPopup bind:@"selectedValue" toObject:dc withKeyPath:@"values.ResizeFilter"
              options:@{ NSValueTransformerNameBindingOption : @"ResizeFilterDisplay" }];

    NSButton *noUpscale = [NSButton checkboxWithTitle:@"不放大（原图小于目标尺寸时保持原尺寸）" target:nil action:nil];
    [noUpscale bind:NSValueBinding toObject:dc withKeyPath:@"values.ResizeNoUpscale" options:nil];

    NSBox *common = [self resizeGroupTitle:@"常用" content:@[
        [self resizeRow:@"缩放方式：" control:modePopup],
        [self resizeRow:@"比例（%）[默认]：" control:[self resizeNumberFieldKey:@"ResizePercent"]],
        [self resizeRow:@"长边（px）：" control:[self resizeNumberFieldKey:@"ResizeLongEdge"]],
        [self resizeRow:@"宽度（px）：" control:[self resizeNumberFieldKey:@"ResizeWidth"]],
        [self resizeRow:@"高度（px）/ 适配框高度：" control:[self resizeNumberFieldKey:@"ResizeHeight"]],
    ]];
    NSBox *advanced = [self resizeGroupTitle:@"高级" content:@[
        noUpscale,
        [self resizeRow:@"采样算法：" control:filterPopup],
        [self resizeRow:@"缩放后 JPEG 质量（0=沿用 JPEG 质量）：" control:[self resizeNumberFieldKey:@"ResizeQuality"]],
    ]];

    NSStackView *stack = [NSStackView stackViewWithViews:@[ enable, common, advanced ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 6;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 617, 314)];
    [view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-16],
        [stack.topAnchor constraintEqualToAnchor:view.topAnchor constant:8],
        [common.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
        [advanced.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
    ]];
    NSTabViewItem *item = [[NSTabViewItem alloc] initWithIdentifier:@"resize"];
    item.label = @"尺寸";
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
