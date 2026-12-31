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
