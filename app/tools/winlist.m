// 列出屏幕上的窗口：id、owner、标题。用法：winlist [owner 关键字]
#import <Cocoa/Cocoa.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *filter = (argc > 1) ? [NSString stringWithUTF8String:argv[1]] : nil;
        CFArrayRef arr = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
        for (NSDictionary *w in CFBridgingRelease(arr)) {
            NSString *owner = w[(id)kCGWindowOwnerName] ?: @"";
            NSString *title = w[(id)kCGWindowName] ?: @"";
            if (filter && ![owner containsString:filter] && ![title containsString:filter]) continue;
            NSDictionary *b = w[(id)kCGWindowBounds];
            printf("%s\t%s\t%s\t%.0fx%.0f\n", [[w[(id)kCGWindowNumber] stringValue] UTF8String],
                   owner.UTF8String, title.UTF8String,
                   [b[@"Width"] doubleValue], [b[@"Height"] doubleValue]);
        }
    }
    return 0;
}
