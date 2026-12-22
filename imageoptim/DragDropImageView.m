/*
    File:       DragDropImageView.m

    Contains:   A sample to demonstrate Drag and Drop with Images in Cocoa
*/

#import "DragDropImageView.h"
#import "ImageOptimController.h"
#import "FilesController.h"

@implementation DragDropImageView

- (void)awakeFromNib {
    [self registerForDraggedTypes:@[ NSPasteboardTypeFileURL ]];
}

- (BOOL)allowsVibrancy {
    return true;
}

- (BOOL)isOpaque {
    return false;
}

// Destination Operations
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    highlight = YES;
    [self setNeedsDisplay:YES];
    return NSDragOperationCopy;
}

- (NSDragOperation)draggingSourceOperationMaskForLocal:(BOOL)flag {
    return NSDragOperationCopy; // send data as copy operation
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    highlight = NO; // remove highlight of the drop zone
    [self setNeedsDisplay:YES];
}

- (void)viewWillStartLiveResize {
    smoothSizes = YES;
    [super viewWillStartLiveResize];
}

- (void)drawRect:(NSRect) _unused {
    NSRect rect = self.bounds;

    [[NSColor clearColor] set];
    NSRectFillUsingOperation(rect, NSCompositingOperationSourceOver);

    NSColor *gray = [[NSColor secondaryLabelColor] colorWithAlphaComponent:highlight ? 1.0/4.0 : 1.0/8.0];
    [gray set];
    [gray setFill];

    NSRect bounds = [self bounds];
    CGFloat size = MIN(bounds.size.width/4.0, bounds.size.height/1.5);
    CGFloat width = MAX(2.0, size/32.0);
    NSRect frame = NSMakeRect((bounds.size.width-size)/2.0, (bounds.size.height-size)/2.0, size, size);

    if (!smoothSizes) {
        width = round(width);
        size = ceil(size);
        frame = NSMakeRect(round(frame.origin.x) + ((int)width & 1) / 2.0, round(frame.origin.y) + ((int)width & 1) / 2.0, round(frame.size.width), round(frame.size.height));
    }

    [NSBezierPath setDefaultLineWidth:width];

    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:frame xRadius:size / 14.0 yRadius:size / 14.0];
    const CGFloat dash[2] = { size / 10.0, size / 16.0 };
    [p setLineDash:dash count:2 phase:2];
    [p stroke];

    NSBezierPath *r = [NSBezierPath bezierPath];
    CGFloat baseWidth=size/8.0, baseHeight = size/8.0, arrowWidth=baseWidth*2, pointHeight=baseHeight*3.0, offset=-size/8.0;
    [r moveToPoint:NSMakePoint(bounds.size.width/2.0 - baseWidth, bounds.size.height/2.0 + baseHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0 + baseWidth, bounds.size.height/2.0 + baseHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0 + baseWidth, bounds.size.height/2.0 - baseHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0 + arrowWidth, bounds.size.height/2.0 - baseHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0, bounds.size.height/2.0 - pointHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0 - arrowWidth, bounds.size.height/2.0 - baseHeight - offset)];
    [r lineToPoint:NSMakePoint(bounds.size.width/2.0 - baseWidth, bounds.size.height/2.0 - baseHeight - offset)];
    [r fill];
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {
    highlight = NO; // finished with the drag so remove any highlighting
    [self setNeedsDisplay:YES];
    return YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    if ([sender draggingSource] != self) {
        // 拖放数据现在以 file URL 形式提供（NSPasteboardTypeFileURL），不再是路径字符串列表
        NSArray<NSURL *> *urls = [[sender draggingPasteboard] readObjectsForClasses:@[ [NSURL class] ]
                                                                           options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:[urls count]];
        for (NSURL *url in urls) {
            if (url.path) {
                [paths addObject:url.path];
            }
        }
        if ([paths count]) {
            // 用 GCD 替代 performSelectorInBackground:：后者不做编译期检查（改方法名只能运行时崩），
            // 也不建 autorelease pool —— 拖入大目录时批量添加的临时对象会堆到线程退出才释放。
            FilesController *controller = filesController;
            NSArray<NSString *> *pathsToAdd = paths;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                    [controller addPaths:pathsToAdd];
                }
            });
        }
    }
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES; // so source doesn't have to be the active window
}

@end
