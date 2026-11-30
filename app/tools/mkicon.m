// 生成 App 图标：圆角底 + 系统 lock.open 符号（白色，用符号的 alpha 当蒙版）
// 用法：mkicon <输出 png 路径>
#import <Cocoa/Cocoa.h>

static NSBitmapImageRep *Rep(CGFloat S) {
    return [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                   pixelsWide:(NSInteger)S pixelsHigh:(NSInteger)S
                                                   bitsPerSample:8 samplesPerPixel:4
                                                        hasAlpha:YES isPlanar:NO
                                                  colorSpaceName:NSCalibratedRGBColorSpace
                                                     bytesPerRow:0 bitsPerPixel:0];
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: mkicon out.png\n"); return 1; }
        NSString *out = [NSString stringWithUTF8String:argv[1]];

        // 1. 先把符号单独画到一张透明底图上，只留 alpha 当蒙版
        CGFloat M = 512;
        NSBitmapImageRep *maskRep = Rep(M);
        NSGraphicsContext *mctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:maskRep];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:mctx];
        NSImage *sym = [NSImage imageWithSystemSymbolName:@"lock.open" accessibilityDescription:@"unlock"];
        if (!sym) { fprintf(stderr, "no SF Symbol lock.open\n"); return 2; }
        NSImageSymbolConfiguration *cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:340 weight:NSFontWeightSemibold];
        sym = [sym imageWithSymbolConfiguration:cfg];
        NSRect symRect = NSMakeRect(56, 56, 400, 400);
        [NSColor.blackColor set];
        [sym drawInRect:symRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0
              respectFlipped:NO hints:nil];
        [NSGraphicsContext restoreGraphicsState];

        // 2. 正式图标：圆角底 + 白色蒙版
        CGFloat S = 1024;
        NSBitmapImageRep *rep = Rep(S);
        NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
        [NSGraphicsContext saveGraphicsState];
        [NSGraphicsContext setCurrentContext:ctx];

        NSRect rect = NSMakeRect(100, 100, 824, 824);
        NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:185 yRadius:185];
        NSGradient *g = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithSRGBRed:0.17 green:0.36 blue:0.74 alpha:1]
                                                      endingColor:[NSColor colorWithSRGBRed:0.08 green:0.18 blue:0.42 alpha:1]];
        [g drawInBezierPath:bg angle:-90];

        CGContextRef cg = ctx.CGContext;
        CGImageRef mask = maskRep.CGImage;
        if (mask) {
            CGRect dst = CGRectMake(212, 212, 600, 600);
            CGContextSaveGState(cg);
            CGContextClipToMask(cg, dst, mask);
            CGContextSetRGBFillColor(cg, 1, 1, 1, 1);
            CGContextFillRect(cg, dst);
            CGContextRestoreGState(cg);
        }
        [NSGraphicsContext restoreGraphicsState];

        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (![png writeToFile:out atomically:YES]) { fprintf(stderr, "write failed\n"); return 3; }
        printf("%s\n", out.UTF8String);
    }
    return 0;
}
