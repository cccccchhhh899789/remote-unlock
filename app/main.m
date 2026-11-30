// 远程解锁.app —— 安装器 + 控制台（Objective-C / AppKit）
// 只做三件事：装、体检、卸载；解锁本身仍由 launchd 后台的 remote-unlock 完成。
// 环境变量（调试用）：
//   RU_DRY_RUN=1     演练模式：不写文件、不动 launchd、不碰钥匙串
//   RU_START_STEP=N  启动时直接跳到第 N 屏（1-6）

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <unistd.h>
#import <sys/stat.h>
#import <fcntl.h>

extern CFDictionaryRef CGSessionCopyCurrentDictionary(void);

static NSString *const kLabel = @"com.local.remote-unlock";
static NSString *const kService = @"remote-unlock";
static NSString *const kAppVersion = @"1.0";

#pragma mark - 路径

static NSString *Home(void) { return NSHomeDirectory(); }
static NSString *P(NSString *rel) { return [Home() stringByAppendingPathComponent:rel]; }
static NSString *SupportDir(void) { return P(@"Library/Application Support/RemoteUnlock"); }
static NSString *BinPath(void) { return [SupportDir() stringByAppendingPathComponent:@"remote-unlock"]; }
static NSString *BackupDir(void) { return [SupportDir() stringByAppendingPathComponent:@"backup"]; }
static NSString *PlistPath(void) { return P(@"Library/LaunchAgents/com.local.remote-unlock.plist"); }
static NSString *TriggerDir(void) { return P(@".config/remote-unlock"); }
static NSString *TriggerPath(void) { return [TriggerDir() stringByAppendingPathComponent:@"trigger"]; }
static NSString *LogPath(void) { return [TriggerDir() stringByAppendingPathComponent:@"agent.log"]; }

static BOOL DryRun(void) {
    static BOOL v = NO; static BOOL once = NO;
    if (!once) { once = YES; v = [NSProcessInfo.processInfo.environment[@"RU_DRY_RUN"] isEqualToString:@"1"]; }
    return v;
}

#pragma mark - 命令执行

static NSDictionary *RunCmdT(NSString *path, NSArray<NSString *> *args, NSData *stdinData, double timeoutSec) {
    NSTask *t = [NSTask new];
    t.launchPath = path;
    t.arguments = args ?: @[];
    NSPipe *o = [NSPipe pipe], *e = [NSPipe pipe];
    t.standardOutput = o; t.standardError = e;
    NSPipe *in = nil;
    if (stdinData) {
        in = [NSPipe pipe];
        t.standardInput = in;
    }
    @try { [t launch]; }
    @catch (NSException *ex) { return @{@"rc": @(-1), @"out": @"", @"err": ex.reason ?: @"launch failed"}; }
    if (in) {
        @try {
            [in.fileHandleForWriting writeData:stdinData];
            [in.fileHandleForWriting closeFile];
        } @catch (NSException *ex) {}
    }
    // 超时：security 这类程序在「App 由终端启动」时会去读 tty 而不是我们的管道，
    // 于是一直等输入、永不退出。限时掐掉，免得整个界面挂死。
    BOOL timedOut = NO;
    if (timeoutSec > 0) {
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeoutSec];
        while (t.isRunning && deadline.timeIntervalSinceNow > 0) usleep(50000);
        if (t.isRunning) {
            timedOut = YES;
            [t terminate];
            usleep(300000);
            if (t.isRunning) kill(t.processIdentifier, SIGKILL);   // 不认 SIGTERM 的，硬杀
            usleep(100000);
        }
    }
    // 先读完管道再等退出：否则子进程输出超过管道缓冲时双方互等（死锁）
    NSData *od = [o.fileHandleForReading readDataToEndOfFile];
    NSData *ed = [e.fileHandleForReading readDataToEndOfFile];
    [t waitUntilExit];
    NSString *so = [[NSString alloc] initWithData:od encoding:NSUTF8StringEncoding] ?: @"";
    NSString *se = [[NSString alloc] initWithData:ed encoding:NSUTF8StringEncoding] ?: @"";
    return @{@"rc": @(timedOut ? -2 : t.terminationStatus), @"out": so, @"err": se, @"timeout": @(timedOut)};
}

static NSDictionary *RunCmd(NSString *path, NSArray<NSString *> *args, NSData *stdinData) {
    return RunCmdT(path, args, stdinData, 0);
}

static NSString *Trim(NSString *s);   // 定义在下面，这里先声明

// 只有「自己装的那份 4.1」才支持 --check / --check-ax。
// 别的新旧二进制收到未知参数会走正常解锁流程（真去解锁），所以调用前必须验版本。
static NSMutableDictionary *gBinVerCache = nil;

static BOOL BinIsOurVersion(NSString *path) {
    // 缓存键必须带 mtime+size：同一个路径先后放过不同版本（装新版、被人覆盖回旧版）
    // 时，只按路径缓存会给出过期答案——轻则第 4 屏永远不变绿，重则对旧二进制跑 --check（真去解锁）。
    NSDictionary *st = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (!st) return NO;                  // 文件不在：不缓存，装上以后立刻能验到
    NSString *key = [NSString stringWithFormat:@"%@|%.0f|%@", path,
                     [st[NSFileModificationDate] timeIntervalSince1970], st[NSFileSize]];
    if (!gBinVerCache) gBinVerCache = [NSMutableDictionary dictionary];
    @synchronized (gBinVerCache) {
        NSNumber *hit = gBinVerCache[key];
        if (hit) return hit.boolValue;
        NSDictionary *r = RunCmdT(path, @[@"--version"], nil, 5);
        BOOL ok = ([r[@"rc"] intValue] == 0) &&
                  [Trim((NSString *)(r[@"out"] ?: @"")) isEqualToString:@"remote-unlock 4.1"];
        gBinVerCache[key] = @(ok);
        return ok;
    }
}

static NSString *Trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// 触发解锁：原地改 mtime，不换 inode。
// launchd 的 WatchPaths 盯的是这个文件的 vnode，原子写（换 inode）有可能让 watch 失效；
// 老脚本一直用 touch，我们就照 touch 的语义来。
static BOOL TouchTrigger(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:TriggerPath()]) {
        if (![fm createFileAtPath:TriggerPath() contents:[NSData data] attributes:nil]) return NO;
    }
    struct timespec ts[2];
    ts[0].tv_sec = time(NULL); ts[0].tv_nsec = 0;
    ts[1] = ts[0];
    return utimensat(AT_FDCWD, TriggerPath().fileSystemRepresentation, ts, 0) == 0;
}

static BOOL ScreenLocked(void) {
    NSDictionary *d = CFBridgingRelease(CGSessionCopyCurrentDictionary());
    if (!d) return NO;
    return [d[@"CGSSessionScreenIsLocked"] boolValue];
}

static NSString *LocalIP(void) {
    struct ifaddrs *ifs = NULL;
    if (getifaddrs(&ifs) != 0) return nil;
    NSString *best = nil;
    for (struct ifaddrs *p = ifs; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        if (!(p->ifa_flags & IFF_UP) || (p->ifa_flags & IFF_LOOPBACK)) continue;
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
        inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
        NSString *ip = [NSString stringWithUTF8String:buf];
        NSString *name = [NSString stringWithUTF8String:p->ifa_name];
        if ([name hasPrefix:@"en"] && !best) best = ip;
        else if (!best) best = ip;
    }
    freeifaddrs(ifs);
    return best;
}

static BOOL SSHPortOpen(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    struct timeval tv = {0, 400000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET; a.sin_port = htons(22);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    BOOL ok = (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0);
    close(fd);
    return ok;
}

#pragma mark - 小控件

static NSTextField *L(NSString *s, CGFloat sz, BOOL bold, NSColor *c) {
    NSTextField *t = [[NSTextField alloc] initWithFrame:NSZeroRect];
    t.stringValue = s ?: @"";
    t.editable = NO; t.bordered = NO; t.drawsBackground = NO; t.selectable = YES;
    t.font = bold ? [NSFont boldSystemFontOfSize:sz] : [NSFont systemFontOfSize:sz];
    t.textColor = c ?: [NSColor labelColor];
    t.lineBreakMode = NSLineBreakByWordWrapping;
    t.maximumNumberOfLines = 0;
    t.translatesAutoresizingMaskIntoConstraints = NO;
    t.cell.wraps = YES;
    t.cell.usesSingleLineMode = NO;
    return t;
}

static NSTextField *Mono(NSString *s, CGFloat sz, NSColor *c) {
    NSTextField *t = L(s, sz, NO, c);
    t.font = [NSFont monospacedSystemFontOfSize:sz weight:NSFontWeightRegular];
    return t;
}

static NSButton *B(NSString *title, id target, SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.bezelStyle = NSBezelStyleRounded;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

static NSStackView *VStack(void) {
    NSStackView *s = [NSStackView stackViewWithViews:@[]];
    s.orientation = NSUserInterfaceLayoutOrientationVertical;
    s.alignment = NSLayoutAttributeLeading;
    s.spacing = 10;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    return s;
}

static NSStackView *HStack(void) {
    NSStackView *s = [NSStackView stackViewWithViews:@[]];
    s.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    s.alignment = NSLayoutAttributeCenterY;
    s.spacing = 10;
    s.translatesAutoresizingMaskIntoConstraints = NO;
    return s;
}

#pragma mark - App

@interface FlippedView : NSView
@end
@implementation FlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface AppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSView *contentHost;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subtitleLabel;
@property (nonatomic, strong) NSButton *backBtn;
@property (nonatomic, strong) NSButton *nextBtn;
@property (nonatomic, assign) NSInteger step;

@property (nonatomic, strong) NSMutableString *installLog;
@property (nonatomic, strong) NSTextView *logView;
@property (nonatomic, strong) NSTextField *busyLabel;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@property (nonatomic, assign) BOOL installing;
@property (nonatomic, assign) BOOL autoRanInstall;

@property (nonatomic, strong) NSMutableDictionary *state;
@property (nonatomic, strong) NSSecureTextField *passField;
@property (nonatomic, strong) NSTextField *passStatus;
@property (nonatomic, strong) NSTextField *axStatus;
@property (nonatomic, strong) NSTextField *testStatus;
@property (nonatomic, strong) NSTextField *oldInstallNote;

@property (nonatomic, assign) BOOL pollAX;
@property (nonatomic, assign) BOOL pollingTest;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)n {
    self.state = [NSMutableDictionary dictionary];
    self.installLog = [NSMutableString string];

    NSRect frame = NSMakeRect(0, 0, 820, 600);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                             styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable)
                                               backing:NSBackingStoreBuffered
                                                 defer:NO];
    self.window.title = @"远程解锁";
    self.window.minSize = NSMakeSize(780, 520);
    [self.window center];

    NSView *root = [[NSView alloc] initWithFrame:frame];
    self.window.contentView = root;

    self.titleLabel = L(@"", 22, YES, nil);
    self.subtitleLabel = L(@"", 12, NO, [NSColor secondaryLabelColor]);
    self.backBtn = B(@"上一步", self, @selector(goBack:));
    self.nextBtn = B(@"下一步", self, @selector(goNext:));

    NSStackView *top = VStack();
    [top addArrangedSubview:self.titleLabel];
    [top addArrangedSubview:self.subtitleLabel];

    self.contentHost = [[NSView alloc] initWithFrame:NSZeroRect];
    self.contentHost.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *bottom = HStack();
    [bottom addArrangedSubview:self.backBtn];
    [bottom addArrangedSubview:self.nextBtn];
    NSView *spacer = [[NSView alloc] initWithFrame:NSZeroRect];
    spacer.translatesAutoresizingMaskIntoConstraints = NO;
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    [bottom addArrangedSubview:spacer];
    NSButton *quit = B(@"退出", self, @selector(quit:));
    [bottom addArrangedSubview:quit];

    [root addSubview:top];
    [root addSubview:self.contentHost];
    [root addSubview:bottom];

    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:root.topAnchor constant:20],
        [top.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:24],
        [top.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-24],

        [self.contentHost.topAnchor constraintEqualToAnchor:top.bottomAnchor constant:14],
        [self.contentHost.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:24],
        [self.contentHost.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-24],
        [self.contentHost.bottomAnchor constraintEqualToAnchor:bottom.topAnchor constant:-14],

        [bottom.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:24],
        [bottom.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-24],
        [bottom.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-18],
        [bottom.heightAnchor constraintEqualToConstant:30],
    ]];

    NSString *env = NSProcessInfo.processInfo.environment[@"RU_START_STEP"];
    self.step = env ? MAX(1, MIN(6, env.integerValue)) : 1;

    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    [self probeThenShow];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)s { return YES; }

- (void)quit:(id)sender { [NSApp terminate:nil]; }

#pragma mark - 体检

- (void)probeSilently {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *st = [NSMutableDictionary dictionaryWithDictionary:self.state];
        NSFileManager *fm = NSFileManager.defaultManager;
        st[@"hasBin"] = @([fm fileExistsAtPath:BinPath()]);
        st[@"hasPlist"] = @([fm fileExistsAtPath:PlistPath()]);
        NSData *pd = [NSData dataWithContentsOfFile:PlistPath()];
        NSString *plistBin = @"";
        if (pd) {
            id pl = [NSPropertyListSerialization propertyListWithData:pd options:0 format:NULL error:NULL];
            if ([pl isKindOfClass:NSDictionary.class]) {           // 根不是字典就别取下标，会抛异常
                NSArray *pa = ((NSDictionary *)pl)[@"ProgramArguments"];
                if ([pa isKindOfClass:NSArray.class] && pa.count > 0 &&
                    [pa[0] isKindOfClass:NSString.class]) plistBin = pa[0];
            }
        }
        st[@"plistBin"] = plistBin;
        // 文件在、但解析不出 ProgramArguments → 配置坏了，不能显示成「没有配置」
        st[@"plistBroken"] = @([fm fileExistsAtPath:PlistPath()] && plistBin.length == 0);
        NSDictionary *kc = RunCmdT(@"/usr/bin/security", @[@"find-generic-password", @"-a", NSUserName(), @"-s", kService], nil, 8);
        st[@"hasKeychain"] = @([kc[@"rc"] intValue] == 0);
        // rc≠0 有两种：条目真不在（stderr 含 "could not be found"），和读不到（钥匙串锁着 / 被系统拦）。
        // 后者不能说成「没有密码」，否则用户会白重存一遍，而真正的问题在读权限。
        st[@"kcDenied"] = @([kc[@"rc"] intValue] != 0 &&
                            [kc[@"err"] rangeOfString:@"could not be found"].location == NSNotFound);

        // 这两项不跟着重算，「重新体检」就会显示上一轮的结论
        NSString *uidS = [NSString stringWithFormat:@"%u", (unsigned)getuid()];
        NSDictionary *jp = RunCmdT(@"/bin/launchctl",
            @[@"print", [NSString stringWithFormat:@"gui/%@/%@", uidS, kLabel]], nil, 5);
        st[@"jobLoaded"] = @([jp[@"rc"] intValue] == 0);
        st[@"ax"] = AXStateName([self probeAXByLaunchd]);

        dispatch_async(dispatch_get_main_queue(), ^{ self.state = st; });
    });
}

- (void)probeThenShow {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary *st = [NSMutableDictionary dictionary];
        st[@"os"] = Trim(RunCmd(@"/usr/bin/sw_vers", @[@"-productVersion"], nil)[@"out"]);
        st[@"arch"] = Trim(RunCmd(@"/usr/bin/uname", @[@"-m"], nil)[@"out"]);
        st[@"host"] = Trim(RunCmd(@"/bin/hostname", @[], nil)[@"out"]);
        st[@"user"] = NSUserName();

        NSFileManager *fm = NSFileManager.defaultManager;
        st[@"hasBin"] = @([fm fileExistsAtPath:BinPath()]);
        st[@"hasPlist"] = @([fm fileExistsAtPath:PlistPath()]);

        NSString *plistBin = nil;
        NSData *pd = [NSData dataWithContentsOfFile:PlistPath()];
        if (pd) {
            id pl = [NSPropertyListSerialization propertyListWithData:pd options:0 format:NULL error:NULL];
            if ([pl isKindOfClass:NSDictionary.class]) {
                NSArray *pa = ((NSDictionary *)pl)[@"ProgramArguments"];
                if ([pa isKindOfClass:NSArray.class] && pa.count > 0 &&
                    [pa[0] isKindOfClass:NSString.class]) plistBin = pa[0];
            }
        }
        st[@"plistBin"] = plistBin ?: @"";
        st[@"plistBroken"] = @([fm fileExistsAtPath:PlistPath()] && plistBin.length == 0);

        NSDictionary *kc = RunCmdT(@"/usr/bin/security", @[@"find-generic-password", @"-a", NSUserName(), @"-s", kService], nil, 8);
        st[@"hasKeychain"] = @([kc[@"rc"] intValue] == 0);
        // rc≠0 有两种：条目真不在（stderr 含 "could not be found"），和读不到（钥匙串锁着 / 被系统拦）。
        // 后者不能说成「没有密码」，否则用户会白重存一遍，而真正的问题在读权限。
        st[@"kcDenied"] = @([kc[@"rc"] intValue] != 0 &&
                            [kc[@"err"] rangeOfString:@"could not be found"].location == NSNotFound);

        // 不再调 --check：它的授权结论不可信（见 probeAXByLaunchd），钥匙串上面已经单独问过了。

        // 后台任务到底加载了没有：盘上有 plist ≠ launchd 认了它
        NSString *uidS = [NSString stringWithFormat:@"%u", (unsigned)getuid()];
        NSDictionary *jp = RunCmdT(@"/bin/launchctl",
            @[@"print", [NSString stringWithFormat:@"gui/%@/%@", uidS, kLabel]], nil, 5);
        st[@"jobLoaded"] = @([jp[@"rc"] intValue] == 0);

        // 辅助功能：不能信 --check（见 probeAXByLaunchd 注释），让 launchd 真跑一次
        st[@"ax"] = AXStateName([self probeAXByLaunchd]);

        dispatch_async(dispatch_get_main_queue(), ^{
            self.state = st;
            [self showStep:self.step];
        });
    });
}

#pragma mark - 屏幕框架

- (void)setHeader:(NSString *)title subtitle:(NSString *)sub {
    self.titleLabel.stringValue = title;
    self.subtitleLabel.stringValue = sub;
    self.backBtn.hidden = (self.step <= 1);
    self.nextBtn.hidden = (self.step >= 6);
    self.nextBtn.title = (self.step == 5) ? @"进入控制台" : @"下一步";
}

- (NSScrollView *)wrap:(NSView *)v {
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    sv.hasVerticalScroller = YES;
    sv.drawsBackground = NO;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *doc = [[FlippedView alloc] initWithFrame:NSZeroRect];
    doc.translatesAutoresizingMaskIntoConstraints = NO;
    [sv setDocumentView:doc];
    [doc addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [doc.widthAnchor constraintEqualToAnchor:sv.contentView.widthAnchor],
        [v.topAnchor constraintEqualToAnchor:doc.topAnchor],
        [v.leadingAnchor constraintEqualToAnchor:doc.leadingAnchor constant:4],
        [v.trailingAnchor constraintEqualToAnchor:doc.trailingAnchor constant:-4],
        [v.bottomAnchor constraintEqualToAnchor:doc.bottomAnchor],
    ]];
    return sv;
}

- (void)fill:(NSView *)view {
    for (NSView *s in self.contentHost.subviews) [s removeFromSuperview];
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentHost addSubview:view];
    [NSLayoutConstraint activateConstraints:@[
        [view.topAnchor constraintEqualToAnchor:self.contentHost.topAnchor],
        [view.leadingAnchor constraintEqualToAnchor:self.contentHost.leadingAnchor],
        [view.trailingAnchor constraintEqualToAnchor:self.contentHost.trailingAnchor],
        [view.bottomAnchor constraintEqualToAnchor:self.contentHost.bottomAnchor],
    ]];
}

- (void)addText:(NSString *)text to:(NSStackView *)stack size:(CGFloat)sz bold:(BOOL)b color:(NSColor *)c {
    NSTextField *t = L(text, sz, b, c);
    t.preferredMaxLayoutWidth = MAX(200, self.window.frame.size.width - 60);
    [stack addArrangedSubview:t];
    [t.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
}

- (void)addRow:(NSView *)row to:(NSStackView *)stack {
    [stack addArrangedSubview:row];
    [row.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
}

#pragma mark - 各屏

- (void)showStep:(NSInteger)step {
    self.step = step;
    for (NSView *s in self.contentHost.subviews) [s removeFromSuperview];
    self.pollAX = NO;

    switch (step) {
        case 1: [self step1]; break;
        case 2: [self step2]; break;
        case 3: [self step3]; break;
        case 4: [self step4]; break;
        case 5: [self step5]; break;
        default: [self step6]; break;
    }
}

- (NSView *)dotRow:(NSString *)label value:(NSString *)value color:(NSColor *)color {
    NSStackView *h = HStack();
    NSTextField *d = L(@"●", 12, YES, color);
    [h addArrangedSubview:d];
    NSTextField *k = L(label, 13, YES, nil);
    [k setContentHuggingPriority:NSLayoutPriorityDefaultHigh forOrientation:NSLayoutConstraintOrientationHorizontal];
    [h addArrangedSubview:k];
    NSTextField *v = L(value, 13, NO, [NSColor secondaryLabelColor]);
    [h addArrangedSubview:v];
    [v setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return h;
}

- (void)step1 {
    [self setHeader:@"第 1 步 · 体检" subtitle:@"先看清这台机器现在的状态，再决定要不要装。体检不改任何配置（会让后台任务空跑一次，用来确认授权）。"];

    NSStackView *s = VStack();
    s.spacing = 8;

    NSString *os = self.state[@"os"] ?: @"?";
    NSString *arch = self.state[@"arch"] ?: @"?";
    [self addText:[NSString stringWithFormat:@"%@　·　macOS %@（%@）　·　用户 %@",
                   self.state[@"host"] ?: @"?", os, arch, self.state[@"user"] ?: @"?"]
               to:s size:12 bold:NO color:[NSColor secondaryLabelColor]];

    BOOL hasBin = [self.state[@"hasBin"] boolValue];
    BOOL hasPlist = [self.state[@"hasPlist"] boolValue];
    BOOL hasKC = [self.state[@"hasKeychain"] boolValue];
    NSString *ax = self.state[@"ax"] ?: @"unknown";
    NSString *plistBin = self.state[@"plistBin"] ?: @"";
    BOOL ours = hasPlist && [plistBin isEqualToString:BinPath()];
    BOOL foreign = hasPlist && plistBin.length > 0 && ![plistBin isEqualToString:BinPath()];

    [self addRow:[self dotRow:@"解锁程序" value:(hasBin ? BinPath() : @"未安装（App 会装到 Application Support）")
                        color:(hasBin ? NSColor.systemGreenColor : NSColor.tertiaryLabelColor)] to:s];
    BOOL plistBroken = [self.state[@"plistBroken"] boolValue];
    BOOL jobLoaded = [self.state[@"jobLoaded"] boolValue];
    NSString *plistValue = plistBroken ? @"配置读不出来（文件可能坏了）"
        : (hasPlist ? (ours ? @"已指向本 App 的安装" : plistBin) : @"未安装");
    [self addRow:[self dotRow:@"后台触发器" value:plistValue
                        color:(ours ? NSColor.systemGreenColor
                               : (plistBroken ? NSColor.systemRedColor
                                  : (foreign ? NSColor.systemOrangeColor : NSColor.tertiaryLabelColor)))] to:s];
    // 盘上有配置 ≠ launchd 认了它；没加载的话锁屏就是解不开
    [self addRow:[self dotRow:@"后台任务" value:(hasPlist ? (jobLoaded ? @"已加载" : @"没加载（锁屏不会自动解锁）") : @"—")
                        color:(jobLoaded ? NSColor.systemGreenColor : (hasPlist ? NSColor.systemOrangeColor : NSColor.tertiaryLabelColor))] to:s];
    BOOL kcDenied = [self.state[@"kcDenied"] boolValue];
    [self addRow:[self dotRow:@"钥匙串密码" value:(hasKC ? @"已存在" : (kcDenied ? @"读不到（钥匙串锁着或被系统拦了）" : @"没有（第 3 步会存）"))
                        color:(hasKC ? NSColor.systemGreenColor : (kcDenied ? NSColor.systemRedColor : NSColor.systemOrangeColor))] to:s];

    NSString *axText = @"未知";
    NSColor *axColor = NSColor.tertiaryLabelColor;
    if ([ax isEqualToString:@"granted"]) { axText = @"已授权"; axColor = NSColor.systemGreenColor; }
    else if ([ax isEqualToString:@"denied"]) { axText = @"未授权（第 4 步处理）"; axColor = NSColor.systemOrangeColor; }
    else if ([ax isEqualToString:@"keychain-missing"]) { axText = @"已授权，但钥匙串没密码"; axColor = NSColor.systemOrangeColor; }
    else if ([ax isEqualToString:@"error"]) { axText = @"自检失败，看日志"; axColor = NSColor.systemRedColor; }
    [self addRow:[self dotRow:@"辅助功能" value:axText color:axColor] to:s];

    if (foreign) {
        NSBox *box = [[NSBox alloc] initWithFrame:NSZeroRect];
        box.boxType = NSBoxCustom;
        box.fillColor = [NSColor.systemYellowColor colorWithAlphaComponent:0.12];
        box.borderColor = [NSColor.systemYellowColor colorWithAlphaComponent:0.5];
        box.borderWidth = 1;
        box.cornerRadius = 6;
        box.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField *t = L([NSString stringWithFormat:
            @"检测到本机已有一套解锁安装，指向：\n%@\n\n继续安装只会替换触发器指向，不碰那套程序文件。装完确认能用、再考虑删掉旧的。",
            plistBin], 12, NO, nil);
        [box addSubview:t];
        [NSLayoutConstraint activateConstraints:@[
            [t.topAnchor constraintEqualToAnchor:box.topAnchor constant:10],
            [t.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
            [t.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
            [t.bottomAnchor constraintEqualToAnchor:box.bottomAnchor constant:-10],
        ]];
        [self addRow:box to:s];
        self.oldInstallNote = t;
    }

    // 全绿 = 已经装好且在正常工作，没必要再点五次「下一步」走一遍向导
    BOOL allGreen = hasBin && ours && hasKC && jobLoaded && [ax isEqualToString:@"granted"];
    if (allGreen) {
        [self addText:@"这台机器已经装好了，几项都正常。要改密码、看日志、卸载，直接进控制台就行。"
                    to:s size:12 bold:NO color:[NSColor secondaryLabelColor]];
    }

    NSStackView *row = HStack();
    if (allGreen) [row addArrangedSubview:B(@"直接进控制台", self, @selector(goConsole:))];
    [row addArrangedSubview:B(@"重新体检", self, @selector(reprobe:))];
    // 已经装好了就别再叫「开始安装」——重装会重写配置、要重新授权，说清楚
    BOOL alreadyOurs = [self.state[@"hasBin"] boolValue] && [self.state[@"hasPlist"] boolValue] &&
        [((NSString *)self.state[@"plistBin"] ?: @"") isEqualToString:BinPath()];
    NSString *installTitle = foreign ? @"接管本机并安装" : (alreadyOurs ? @"重新安装（会覆盖现有安装）" : @"开始安装");
    NSButton *install = B(installTitle, self, @selector(goNext:));
    [row addArrangedSubview:install];
    [self addRow:row to:s];

    [self fill:[self wrap:s]];
}

- (void)reprobe:(id)sender {
    self.state = [NSMutableDictionary dictionary];
    [self probeThenShow];
}

- (void)step2 {
    [self setHeader:@"第 2 步 · 安装" subtitle:@"把 App 内置的通用二进制装到固定路径，并加载后台触发器。"];

    NSStackView *s = VStack();
    NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 720, 300)];
    tv.editable = NO;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.string = self.installLog;
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.autoresizingMask = NSViewWidthSizable;
    tv.textContainer.widthTracksTextView = YES;
    tv.minSize = NSMakeSize(0, 0);
    tv.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    self.logView = tv;
    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    sv.documentView = tv;
    [s addArrangedSubview:sv];
    [sv.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;
    [sv.heightAnchor constraintEqualToConstant:300].active = YES;

    self.busyLabel = L(@"", 12, NO, [NSColor secondaryLabelColor]);
    [s addArrangedSubview:self.busyLabel];

    NSStackView *row = HStack();
    NSButton *again = B(@"重新安装", self, @selector(runInstall:));
    [row addArrangedSubview:again];
    [self addRow:row to:s];

    [self fill:[self wrap:s]];
    if (!self.autoRanInstall) {
        self.autoRanInstall = YES;
        [self runInstall:nil];
    }
}

- (void)appendLog:(NSString *)line {
    // 安装跑在后台线程，installLog 只在主线程改，避免边写边读
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.installLog appendFormat:@"%@\n", line];
        self.logView.string = self.installLog;
        [self.logView scrollToEndOfDocument:nil];
    });
}

- (void)runInstall:(id)sender {
    if (self.installing) return;
    self.installing = YES;
    [self.installLog setString:@""];
    self.logView.string = @"";
    self.busyLabel.stringValue = @"安装中…";

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL dry = DryRun();
        BOOL ok = YES;
        NSString *why = @"";
        NSString *uid = [NSString stringWithFormat:@"%u", (unsigned)getuid()];
        NSDictionary *pl = nil;
        NSData *plData = nil;

        [self appendLog:dry ? @"（演练模式：不会真的写文件、不动 launchd）" : @"开始安装"];

        NSString *src = [[NSBundle mainBundle] pathForResource:@"remote-unlock-universal" ofType:nil];
        if (!src) { src = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"remote-unlock-universal"]; }
        [self appendLog:[NSString stringWithFormat:@"内置二进制：%@", src ?: @"（找不到！）"]];

        // 1. 目录
        [self appendLog:[NSString stringWithFormat:@"→ 建目录 %@", SupportDir()]];
        if (!dry) {
            NSError *e = nil;
            if (![fm createDirectoryAtPath:SupportDir() withIntermediateDirectories:YES attributes:nil error:&e]) { ok = NO; why = e.localizedDescription; }
            if (![fm createDirectoryAtPath:BackupDir() withIntermediateDirectories:YES attributes:nil error:&e]) { ok = NO; why = e.localizedDescription; }
            if (![fm createDirectoryAtPath:TriggerDir() withIntermediateDirectories:YES attributes:nil error:&e]) { ok = NO; why = e.localizedDescription; }
        }
        if (!ok) { [self appendLog:[NSString stringWithFormat:@"✗ %@", why]]; goto done; }

        // 2. 备份旧 plist
        if ([fm fileExistsAtPath:PlistPath()]) {
            NSDateFormatter *df = [NSDateFormatter new];
            df.dateFormat = @"yyyyMMdd-HHmmss";
            NSString *base = [NSString stringWithFormat:@"plist-%@", [df stringFromDate:[NSDate date]]];
            NSString *dst = [BackupDir() stringByAppendingPathComponent:[base stringByAppendingString:@".plist"]];
            for (int n = 2; [fm fileExistsAtPath:dst] && n < 100; n++) {
                dst = [BackupDir() stringByAppendingPathComponent:
                       [NSString stringWithFormat:@"%@-%d.plist", base, n]];
            }
            [self appendLog:[NSString stringWithFormat:@"→ 备份旧配置 → %@", dst]];
            if (!dry) {
                if (![fm copyItemAtPath:PlistPath() toPath:dst error:NULL]) {
                    [self appendLog:@"✗ 备份失败，已中止（不覆盖没有备份的配置）"];
                    ok = NO; why = @"backup failed"; goto done;
                }
            }
        } else {
            [self appendLog:@"→ 没有旧配置，跳过备份"];
        }

        // 3. 装二进制
        [self appendLog:[NSString stringWithFormat:@"→ 装二进制 → %@", BinPath()]];
        if (!dry) {
            if (!src) { ok = NO; why = @"内置二进制缺失"; goto done; }
            // 先写 .new 再替换：拷贝失败也不会把已装的那份弄没
            NSString *newBin = [BinPath() stringByAppendingString:@".new"];
            [fm removeItemAtPath:newBin error:NULL];
            if (![fm copyItemAtPath:src toPath:newBin error:NULL]) { ok = NO; why = @"复制二进制失败"; goto done; }
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:newBin error:NULL];
            NSError *replErr = nil;
            BOOL placed = [fm replaceItemAtURL:[NSURL fileURLWithPath:BinPath()]
                                  withItemAtURL:[NSURL fileURLWithPath:newBin]
                                 backupItemName:nil options:0 resultingItemURL:NULL error:&replErr];
            if (!placed) {
                // 目标原本不存在时 replaceItemAtURL 会失败，退化成直接搬
                if (![fm moveItemAtPath:newBin toPath:BinPath() error:&replErr]) {
                    ok = NO; why = [NSString stringWithFormat:@"安装二进制失败：%@", replErr.localizedDescription]; goto done;
                }
            }
        }

        // 4. 写 plist
        pl = @{
            @"Label": kLabel,
            @"ProgramArguments": @[BinPath()],
            @"WatchPaths": @[TriggerPath()],
            @"RunAtLoad": @YES,
            @"StandardOutPath": LogPath(),
            @"StandardErrorPath": LogPath(),
        };
        plData = [NSPropertyListSerialization dataWithPropertyList:pl format:NSPropertyListXMLFormat_v1_0 options:0 error:NULL];
        [self appendLog:[NSString stringWithFormat:@"→ 写配置 → %@", PlistPath()]];
        if (!dry) {
            if (![plData writeToFile:PlistPath() atomically:YES]) { ok = NO; why = @"写 plist 失败"; goto done; }
            [fm setAttributes:@{NSFilePosixPermissions: @(0644)} ofItemAtPath:PlistPath() error:NULL];
        }

        // 5. 触发器文件
        [self appendLog:[NSString stringWithFormat:@"→ 准备触发文件 → %@", TriggerPath()]];
        if (!dry) {
            if (!TouchTrigger()) {
                ok = NO; why = [NSString stringWithFormat:@"建触发文件失败：%@", TriggerPath()]; goto done;
            }
        }

        // 6. 加载 launchd
        [self appendLog:@"→ 重启后台触发器（launchctl bootout / bootstrap）"];
        if (!dry) {
            NSDictionary *bo = RunCmd(@"/bin/launchctl", @[@"bootout", [NSString stringWithFormat:@"gui/%@/%@", uid, kLabel]], nil);
            if ([bo[@"rc"] intValue] != 0)
                [self appendLog:[NSString stringWithFormat:@"  （bootout 返回 %@，通常是原来没加载，不影响）", bo[@"rc"]]];
            NSDictionary *br = RunCmd(@"/bin/launchctl", @[@"bootstrap", [NSString stringWithFormat:@"gui/%@", uid], PlistPath()], nil);
            if ([br[@"rc"] intValue] != 0) {
                [self appendLog:[NSString stringWithFormat:@"  bootstrap 返回 %@：%@", (NSString *)br[@"rc"], Trim((NSString *)br[@"err"])]];
            }
            usleep(900 * 1000);
            NSDictionary *pr = RunCmd(@"/bin/launchctl", @[@"print", [NSString stringWithFormat:@"gui/%@/%@", uid, kLabel]], nil);
            if ([pr[@"rc"] intValue] == 0) {
                [self appendLog:@"✓ 触发器已加载"];
            } else {
                [self appendLog:@"✗ 触发器没登记上，请把这段输出发给 AI"];
                ok = NO; why = @"launchctl print 失败";
            }
        }

    done:
        // 放在 done: 里，才不会被中途的 goto done 跳过（日志里必须能看到失败原因）
        if (ok && dry) [self appendLog:@"✓ 演练完成（没有真的写文件、没有改 launchd）"];
        else [self appendLog:ok ? @"✓ 安装完成" : [NSString stringWithFormat:@"✗ 安装失败：%@", why ?: @"未知原因"]];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.installing = NO;
            if (self.busyLabel) {
                self.busyLabel.stringValue = ok ? (dry ? @"✓ 演练完成（未真正生效），下一步存密码。" : @"✓ 安装完成，下一步存密码。") : @"✗ 安装失败，看上面的输出。";
                self.busyLabel.textColor = ok ? NSColor.systemGreenColor : NSColor.systemRedColor;
            }
            [self probeSilently];
        });
    });
}

- (void)step3 {
    [self setHeader:@"第 3 步 · 存登录密码" subtitle:@"密码只写进系统钥匙串，App 不保存、不写日志、不放进命令行参数。"];

    NSStackView *s = VStack();
    [self addText:@"这一步是整条链路的命门：后台解锁时要用这个密码去敲登录窗。"
               to:s size:13 bold:NO color:nil];
    [self addText:@"⚠ 必须和这台机器的登录密码完全一致。连错 10 次 macOS 会锁账户，本工具最多只试 2 次。"
               to:s size:12 bold:YES color:NSColor.systemRedColor];

    self.passField = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    self.passField.placeholderString = @"登录密码";
    self.passField.translatesAutoresizingMaskIntoConstraints = NO;
    self.passField.font = [NSFont systemFontOfSize:14];
    [s addArrangedSubview:self.passField];
    [self.passField.widthAnchor constraintEqualToAnchor:s.widthAnchor constant:-120].active = YES;
    [self.passField.heightAnchor constraintEqualToConstant:28].active = YES;

    NSStackView *row = HStack();
    [row addArrangedSubview:B(@"保存到钥匙串", self, @selector(savePassword:))];
    [row addArrangedSubview:B(@"稍后再存", self, @selector(skipPassword:))];
    [self addRow:row to:s];

    self.passStatus = L([self.state[@"hasKeychain"] boolValue] ? @"钥匙串里已有条目，可以覆盖更新。" : @"钥匙串里还没有条目。",
                        12, NO, [NSColor secondaryLabelColor]);
    [s addArrangedSubview:self.passStatus];
    [self.passStatus.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;

    [self addText:@"为什么不让 App 自己写钥匙串：钥匙串条目的访问权限记在「创建它的程序」名下。走系统自带的 security 命令，它苹果签名、指纹恒定，后台程序读的时候才不会被弹窗拦住。"
               to:s size:11 bold:NO color:[NSColor tertiaryLabelColor]];

    [self fill:[self wrap:s]];
}

- (void)savePassword:(id)sender {
    NSString *pw = self.passField.stringValue;
    if (pw.length == 0) { self.passStatus.stringValue = @"先输入密码。"; return; }
    self.passStatus.stringValue = @"保存中…";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *in = [[NSString stringWithFormat:@"%@\n%@\n", pw, pw] dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *r;
        if (DryRun()) {
            r = @{@"rc": @0, @"out": @"", @"err": @"（演练模式，未真的写入）"};
        } else {
            r = RunCmdT(@"/usr/bin/security",
                        @[@"add-generic-password", @"-U", @"-a", NSUserName(), @"-s", kService, @"-w"],
                        in, 30);
        }
        BOOL ok = ([r[@"rc"] intValue] == 0);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                self.passField.stringValue = @"";
                self.passStatus.stringValue = [NSString stringWithFormat:@"✓ 已存入钥匙串（%@ 位）。", @(pw.length)];
                self.passStatus.textColor = NSColor.systemGreenColor;
            } else {
                self.passStatus.stringValue = [NSString stringWithFormat:@"✗ 保存失败：%@", Trim((NSString *)r[@"err"])];
                self.passStatus.textColor = NSColor.systemRedColor;
            }
        });
    });
}

- (void)skipPassword:(id)sender {
    self.passStatus.stringValue = @"已跳过。没密码时解锁会失败，随时回来补。";
    self.passStatus.textColor = NSColor.systemOrangeColor;
}

- (void)step4 {
    [self setHeader:@"第 4 步 · 辅助功能授权" subtitle:@"这一步只能你亲手做：macOS 不允许任何程序给自己授权。"];

    NSStackView *s = VStack();
    [self addText:@"要让程序能模拟键盘，必须在 系统设置 → 隐私与安全性 → 辅助功能 里勾选它。"
               to:s size:13 bold:NO color:nil];
    [self addText:[NSString stringWithFormat:@"要授权的文件：\n%@", BinPath()]
               to:s size:12 bold:NO color:[NSColor secondaryLabelColor]];

    NSStackView *row = HStack();
    [row addArrangedSubview:B(@"让系统弹出授权提示", self, @selector(requestAccess:))];
    [row addArrangedSubview:B(@"打开辅助功能设置", self, @selector(openAXPane:))];
    [row addArrangedSubview:B(@"在访达中显示", self, @selector(revealBin:))];
    [row addArrangedSubview:B(@"再问一次", self, @selector(recheckAX:))];
    [self addRow:row to:s];

    self.axStatus = L(@"", 13, YES, [NSColor secondaryLabelColor]);
    [s addArrangedSubview:self.axStatus];
    [self.axStatus.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;

    [self addText:@"提示：如果列表里还留着一条指向旧路径的死条目，把它删掉（−），只勾选新路径那一条。"
               to:s size:11 bold:NO color:[NSColor tertiaryLabelColor]];

    [self fill:[self wrap:s]];
    [self refreshAX];
    self.pollAX = YES;
    [self scheduleAXPoll];
}

- (void)requestAccess:(id)sender {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        if (!DryRun() && BinIsOurVersion(BinPath())) RunCmd(BinPath(), @[@"--request-access"], nil);
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshAX]; });
    });
}

- (void)openAXPane:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

- (void)revealBin:(id)sender {
    [[NSWorkspace sharedWorkspace] selectFile:BinPath() inFileViewerRootedAtPath:@""];
}

static NSString *AXStateName(NSInteger r) {
    switch (r) {
        case 1: return @"granted";
        case 2: return @"denied";
        case 3: return @"keychain-missing";
        default: return @"unknown";
    }
}

// 唯一可信的辅助功能判据：让 launchd 真跑一次那个二进制，看它自己报不报「未获得辅助功能」。
//
// 为什么不能直接 `remote-unlock --check`：TCC 把授权算在「责任进程」头上，子进程的请求
// 会归到拉起它的 App（或终端）名下。App 自己或启动它的终端被信任时，子进程会谎报 granted
// ——实测：辅助功能里两条 remote-unlock 都关着，App 的 --check 依然返回 accessibility=granted。
// 而 launchd 拉起的那个进程没有这种爹，它说的话才算数。
//
// 返回：1=已授权 2=未授权 3=已授权但钥匙串里没密码 0=问不出来
- (NSInteger)probeAXByLaunchd {
    if (DryRun()) return 0;
    // 屏幕锁着的时候绝不触发：那会真去注入密码，而探针可能在打字打到一半就退出，
    // 键盘上会留下半截密码，还绕过二进制自己的「最多试两次」防锁账户。
    if (ScreenLocked()) return 0;
    // 版本不对就什么都别问：旧二进制不认识 --check，被 launchd 拉起会走正常解锁流程真注入。
    if (!BinIsOurVersion(BinPath())) return 0;

    NSFileManager *fm = NSFileManager.defaultManager;
    NSDictionary *a0 = [fm attributesOfItemAtPath:LogPath() error:NULL];
    unsigned long long off = [a0[NSFileSize] unsignedLongLongValue];
    NSString *uidS = [NSString stringWithFormat:@"%u", (unsigned)getuid()];
    // 不带 -k：-k 会杀掉正在跑的实例。job 没加载时 kickstart 会失败，那就退回 touch。
    NSDictionary *r = RunCmdT(@"/bin/launchctl",
        @[@"kickstart", [NSString stringWithFormat:@"gui/%@/%@", uidS, kLabel]], nil, 8);
    if ([r[@"rc"] intValue] != 0 && !TouchTrigger()) return 0;

    NSData *d = nil;
    for (int i = 0; i < 60; i++) {                  // 最多等 12 秒
        usleep(200 * 1000);
        NSDictionary *a = [fm attributesOfItemAtPath:LogPath() error:NULL];
        if ([a[NSFileSize] unsignedLongLongValue] <= off) continue;
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:LogPath()];
        if (!fh) return 0;
        [fh seekToFileOffset:off];
        d = [fh readDataToEndOfFile];
        [fh closeFile];
        if (d.length && [d rangeOfData:[NSData dataWithBytes:"\n" length:1]
                               options:NSDataSearchBackwards range:NSMakeRange(0, d.length)].location != NSNotFound)
            break;                                   // 等到一整行为止，别读半行
    }
    if (!d.length) return 0;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
    if ([s rangeOfString:@"未获得「辅助功能」授权"].location != NSNotFound) return 2;
    if ([s rangeOfString:@"钥匙串无该条目"].location != NSNotFound) return 3;
    if ([s rangeOfString:@"屏幕本来就没锁"].location != NSNotFound ||
        [s rangeOfString:@"解锁成功"].location != NSNotFound ||
        [s rangeOfString:@"两次注入后屏幕仍锁定"].location != NSNotFound) return 1;
    return 0;
}

- (void)recheckAX:(id)sender {
    if (!self.axStatus) return;
    self.pollAX = YES;
    self.axStatus.stringValue = @"问一下后台任务…";
    self.axStatus.textColor = NSColor.secondaryLabelColor;
    [self refreshAX];
}

- (void)refreshAX {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *st = DryRun() ? @"unknown" : AXStateName([self probeAXByLaunchd]);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.axStatus) return;
            // 「问不出来」和「没授权」必须分开说：否则钥匙串没存密码时，用户勾了也永远看到红字
            if ([st isEqualToString:@"granted"]) {
                self.axStatus.stringValue = @"✓ 辅助功能已授权，可以往下走了。";
                self.axStatus.textColor = NSColor.systemGreenColor;
            } else if ([st isEqualToString:@"keychain-missing"]) {
                self.axStatus.stringValue = @"✓ 辅助功能已授权；但钥匙串里还没有密码（回第 3 步存一下）。";
                self.axStatus.textColor = NSColor.systemBlueColor;
            } else if ([st isEqualToString:@"denied"]) {
                self.axStatus.stringValue = @"● 还没授权，勾上后这里会自动变绿。";
                self.axStatus.textColor = NSColor.systemOrangeColor;
            } else {
                self.axStatus.stringValue = @"？ 问不出来（后台任务没回应）。点「再问一次」，或者看日志。";
                self.axStatus.textColor = NSColor.systemRedColor;
            }
            self.state[@"ax"] = st;
            // 已经确认过就别再每 2 秒 kickstart 一次：每次探针都会往 agent.log 写一行，
            // 停在第 4 屏不动时会把日志刷满，也白白起进程。
            if ([st isEqualToString:@"granted"] || [st isEqualToString:@"keychain-missing"]) self.pollAX = NO;
        });
    });
}

- (void)scheduleAXPoll {
    if (!self.pollAX) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AppDelegate *s = weakSelf;
        if (!s || !s.pollAX || s.step != 4) return;
        [s refreshAX];
        [s scheduleAXPoll];
    });
}

- (void)step5 {
    [self setHeader:@"第 5 步 · 锁屏自测" subtitle:@"真锁一次屏幕，看它能不能自己解开。这是唯一能证明整条链路通了的测试。"];

    NSStackView *s = VStack();
    [self addText:@"流程：你按 ⌃⌘Q 锁屏（或点下面的自动锁屏）→ 屏幕黑掉 → 本窗口在后台等 → 检测到锁定后自动触发解锁 → 解开后回来报结果。"
               to:s size:13 bold:NO color:nil];
    [self addText:@"如果 30 秒内没解开，请手动输入密码。失败原因会记进 agent.log，控制台里能看。"
               to:s size:12 bold:NO color:NSColor.systemOrangeColor];

    NSStackView *row = HStack();
    [row addArrangedSubview:B(@"开始自测（等我锁屏）", self, @selector(startSelfTest:))];
    [row addArrangedSubview:B(@"自动锁屏并自测", self, @selector(autoLockTest:))];
    [self addRow:row to:s];

    self.testStatus = L(@"还没测过。", 13, YES, [NSColor secondaryLabelColor]);
    [s addArrangedSubview:self.testStatus];
    [self.testStatus.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;

    [self fill:[self wrap:s]];
}

- (void)startSelfTest:(id)sender {
    if (self.pollingTest) return;
    self.pollingTest = YES;
    self.testStatus.textColor = NSColor.secondaryLabelColor;
    self.testStatus.stringValue = @"等你锁屏…（60 秒内）";
    __weak typeof(self) weakSelf = self;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
    [self waitLockedThenTrigger:deadline weakSelf:weakSelf];
}

- (void)autoLockTest:(id)sender {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *r = RunCmd(@"/usr/bin/shortcuts", @[@"run", @"锁屏"], nil);
        if ([r[@"rc"] intValue] != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.testStatus.stringValue = @"没有「锁屏」快捷指令，请手动按 ⌃⌘Q。";
                self.testStatus.textColor = NSColor.systemOrangeColor;
            });
        }
    });
    [self startSelfTest:nil];
}

- (void)waitLockedThenTrigger:(NSDate *)deadline weakSelf:(AppDelegate *)ws {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        AppDelegate *s = weakSelf;
        if (!s || !s.pollingTest) return;
        if (ScreenLocked()) {
            s.testStatus.stringValue = @"检测到已锁定 → 正在触发解锁…";
            [s triggerAndWatch];
            return;
        }
        if ([deadline timeIntervalSinceNow] < 0) {
            s.pollingTest = NO;
            s.testStatus.stringValue = @"等锁屏超时。没测到，不算通过。";
            s.testStatus.textColor = NSColor.systemOrangeColor;
            return;
        }
        [s waitLockedThenTrigger:deadline weakSelf:weakSelf];
    });
}

- (void)triggerAndWatch {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL wrote = YES;
        if (!DryRun()) wrote = TouchTrigger();
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:40];
        BOOL unlocked = NO;
        while ([deadline timeIntervalSinceNow] > 0) {
            usleep(500 * 1000);
            if (!ScreenLocked()) { unlocked = YES; break; }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.pollingTest = NO;
            if (!wrote) {   // 触发文件都没写进去，等再久也不会解锁，得说清楚
                self.testStatus.stringValue = [NSString stringWithFormat:@"✗ 触发失败：写不进 %@", TriggerPath()];
                self.testStatus.textColor = NSColor.systemRedColor;
                return;
            }
            self.testStatus.stringValue = unlocked ? @"✓ 通过：屏幕已自动解开。" : @"✗ 没解开。请手动输密码，然后去控制台看日志。";
            self.testStatus.textColor = unlocked ? NSColor.systemGreenColor : NSColor.systemRedColor;
        });
    });
}

- (void)step6 {
    [self setHeader:@"控制台" subtitle:@"平时不常驻；出问题时打开这里看状态、修、卸载。"];

    NSStackView *s = VStack();
    s.spacing = 8;

    BOOL hasBin = [self.state[@"hasBin"] boolValue];
    BOOL hasPlist = [self.state[@"hasPlist"] boolValue];
    BOOL hasKC = [self.state[@"hasKeychain"] boolValue];
    NSString *ax = self.state[@"ax"] ?: @"unknown";

    [self addRow:[self dotRow:@"解锁程序" value:(hasBin ? @"已安装" : @"未安装") color:(hasBin ? NSColor.systemGreenColor : NSColor.systemRedColor)] to:s];
    NSString *plistBin6 = self.state[@"plistBin"] ?: @"";
    BOOL ours6 = hasPlist && [plistBin6 isEqualToString:BinPath()];
    BOOL broken6 = [self.state[@"plistBroken"] boolValue];
    BOOL job6 = [self.state[@"jobLoaded"] boolValue];
    NSString *plistText = broken6 ? @"配置读不出来（文件可能坏了）"
        : (!hasPlist ? @"未配置" : (ours6 ? @"已配置" : @"已配置（指向旧安装）"));
    NSColor *plistColor = broken6 ? NSColor.systemRedColor
        : (!hasPlist ? NSColor.systemRedColor : (ours6 ? NSColor.systemGreenColor : NSColor.systemOrangeColor));
    [self addRow:[self dotRow:@"后台触发器" value:plistText color:plistColor] to:s];
    [self addRow:[self dotRow:@"后台任务" value:(hasPlist ? (job6 ? @"已加载" : @"没加载") : @"—")
                        color:(job6 ? NSColor.systemGreenColor : (hasPlist ? NSColor.systemOrangeColor : NSColor.tertiaryLabelColor))] to:s];
    BOOL kcDenied6 = [self.state[@"kcDenied"] boolValue];
    [self addRow:[self dotRow:@"钥匙串密码" value:(hasKC ? @"已存" : (kcDenied6 ? @"读不到（钥匙串锁着或被系统拦了）" : @"没有"))
                        color:(hasKC ? NSColor.systemGreenColor : (kcDenied6 ? NSColor.systemRedColor : NSColor.systemOrangeColor))] to:s];
    NSString *axTxt = [ax isEqualToString:@"granted"] ? @"已授权" : ([ax isEqualToString:@"denied"] ? @"未授权" : @"未知");
    [self addRow:[self dotRow:@"辅助功能" value:axTxt color:([ax isEqualToString:@"granted"] ? NSColor.systemGreenColor : NSColor.systemOrangeColor)] to:s];

    NSStackView *r1 = HStack();
    [r1 addArrangedSubview:B(@"触发一次解锁（不锁屏）", self, @selector(triggerNow:))];
    [r1 addArrangedSubview:B(@"更新密码", self, @selector(gotoPassword:))];
    [r1 addArrangedSubview:B(@"打开日志", self, @selector(openLog:))];
    [self addRow:r1 to:s];

    NSStackView *r2 = HStack();
    [r2 addArrangedSubview:B(@"远程触发", self, @selector(showRemote:))];
    [r2 addArrangedSubview:B(@"导出诊断", self, @selector(exportDiag:))];
    [r2 addArrangedSubview:B(@"卸载", self, @selector(uninstall:))];
    [self addRow:r2 to:s];

    NSTextField *logTail = Mono([self logTail:20], 11, [NSColor secondaryLabelColor]);
    NSTextField *logTitle = L(@"agent.log 末尾：", 12, YES, nil);
    [s addArrangedSubview:logTitle];
    [s addArrangedSubview:logTail];
    [logTail.widthAnchor constraintEqualToAnchor:s.widthAnchor].active = YES;

    [self fill:[self wrap:s]];
}

- (NSString *)logTail:(NSInteger)n {
    NSString *all = [NSString stringWithContentsOfFile:LogPath() encoding:NSUTF8StringEncoding error:NULL];
    if (!all.length) return @"（没有日志，可能还没跑过）";
    NSArray *lines = [all componentsSeparatedByString:@"\n"];
    NSMutableArray *keep = [NSMutableArray array];
    for (NSInteger i = MAX(0, (NSInteger)lines.count - n); i < (NSInteger)lines.count; i++) {
        if ([lines[i] length]) [keep addObject:lines[i]];
    }
    return [keep componentsJoinedByString:@"\n"];
}

- (void)goConsole:(id)sender {
    [self showStep:6];
}

- (void)triggerNow:(id)sender {
    if (DryRun()) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"演练模式";
        a.informativeText = @"没有真的写触发文件（演练模式不会碰这台机器的解锁链路）。";
        [a runModal];
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL wrote = TouchTrigger();
        usleep(2500 * 1000);
        dispatch_async(dispatch_get_main_queue(), ^{
            NSAlert *a = [NSAlert new];
            if (!wrote) {
                a.messageText = @"触发失败";
                a.informativeText = [NSString stringWithFormat:@"写不进 %@。\n\n检查这个目录还在不在、有没有权限。", TriggerPath()];
                [a runModal];
                return;
            }
            a.messageText = @"已触发一次";
            a.informativeText = [NSString stringWithFormat:@"屏幕当前：%@\n\n日志末尾：\n%@",
                                 ScreenLocked() ? @"仍锁着" : @"未锁", [self logTail:5]];
            [a runModal];
            [self showStep:6];
        });
    });
}

- (void)gotoPassword:(id)sender { [self showStep:3]; }

- (void)openLog:(id)sender {
    if ([[NSFileManager defaultManager] fileExistsAtPath:LogPath()])
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:LogPath()]];
    else
        [[NSWorkspace sharedWorkspace] selectFile:LogPath() inFileViewerRootedAtPath:@""];
}

- (void)showRemote:(id)sender {
    NSString *ip = LocalIP() ?: @"（没拿到 IP）";
    BOOL ssh = SSHPortOpen();
    NSString *cmd = [NSString stringWithFormat:@"ssh %@@%@ \"touch ~/.config/remote-unlock/trigger\"", NSUserName(), ip];

    NSAlert *a = [NSAlert new];
    a.messageText = @"从手机 / 别的电脑触发";
    a.informativeText = [NSString stringWithFormat:
        @"本机 IP：%@\n远程登录(SSH)：%@\n\n手机「快捷指令 → 在 SSH 上运行脚本」里填：\n%@\n\n不在同一局域网？装 Tailscale 后用它的 IP。",
        ip, ssh ? @"已开启" : @"没开（系统设置 → 通用 → 共享 → 远程登录）", cmd];
    [a addButtonWithTitle:@"复制命令"];
    [a addButtonWithTitle:@"关闭"];
    if ([a runModal] == NSAlertFirstButtonReturn) {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:cmd forType:NSPasteboardTypeString];
    }
}

- (void)exportDiag:(id)sender {
    NSMutableString *m = [NSMutableString string];
    [m appendFormat:@"远程解锁诊断 %@\nApp 版本 %@\n\n", [NSDate date], kAppVersion];
    [m appendFormat:@"系统：macOS %@ (%@)\n用户：%@\n主机：%@\n\n",
        self.state[@"os"], self.state[@"arch"], NSUserName(), self.state[@"host"]];
    [m appendFormat:@"二进制：%@ (%@)\n", BinPath(), [self.state[@"hasBin"] boolValue] ? @"存在" : @"缺失"];
    [m appendFormat:@"plist：%@ → %@\n", PlistPath(), self.state[@"plistBin"]];
    [m appendFormat:@"钥匙串：%@\n辅助功能：%@（由 launchd 实跑判定）\n后台任务：%@\n\n",
        [self.state[@"hasKeychain"] boolValue] ? @"有" : @"无", self.state[@"ax"],
        [self.state[@"jobLoaded"] boolValue] ? @"已加载" : @"没加载"];
    [m appendFormat:@"--- agent.log 末尾 40 行 ---\n%@\n", [self logTail:40]];
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    // 演练模式不往桌面写（README 承诺过「不写文件」）
    NSString *dir = DryRun() ? NSTemporaryDirectory() : P(@"Desktop");
    NSString *path = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"远程解锁诊断-%@.txt", [df stringFromDate:[NSDate date]]]];
    NSError *e = nil;
    if ([m writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&e]) {
        [[NSWorkspace sharedWorkspace] selectFile:path inFileViewerRootedAtPath:@""];
        NSAlert *a = [NSAlert new];
        a.messageText = @"诊断已导出";
        a.informativeText = [NSString stringWithFormat:@"%@\n\n（不含密码）", path];
        [a runModal];
    } else {
        NSAlert *a = [NSAlert new];
        a.messageText = @"导出失败";
        a.informativeText = e.localizedDescription ?: @"未知错误";
        [a runModal];
    }
}

#pragma mark - 配置备份工具

// 读一份 plist 里 ProgramArguments[0]；读不出/格式不对返回 nil（绝不裸取下标）
static NSString *PlistProgram(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    if (!d.length) return nil;
    id pl = [NSPropertyListSerialization propertyListWithData:d options:NSPropertyListImmutable format:NULL error:NULL];
    if (![pl isKindOfClass:[NSDictionary class]]) return nil;
    id pa = pl[@"ProgramArguments"];
    if (![pa isKindOfClass:[NSArray class]] || [pa count] == 0) return nil;
    id first = [pa objectAtIndex:0];
    return [first isKindOfClass:[NSString class]] ? first : nil;
}

// 备份文件列表，新的在前
static NSArray<NSString *> *BackupFiles(void) {
    NSArray *all = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:BackupDir() error:NULL] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in [all sortedArrayUsingSelector:@selector(compare:)]) {
        if ([f hasPrefix:@"plist-"] && [f hasSuffix:@".plist"]) [out insertObject:f atIndex:0];
    }
    return out;
}

- (void)uninstall:(id)sender {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *curBin = PlistProgram(PlistPath());
    BOOL ours = [curBin isEqualToString:BinPath()];
    BOOL removePlist = NO;

    // 只有「配置是本 App 写的、且不留任何别的安装」时才连触发目录一起删
    if (ours) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"卸载远程解锁？";
        a.informativeText = @"现在的后台配置是本 App 装的。\n\n会清理：后台触发器、本 App 装的程序。备份目录会留着（里面是每次安装前的配置，真要手工退回就 cp 回去）。";
        [a addButtonWithTitle:@"卸载"];
        [a addButtonWithTitle:@"取消"];
        if ([a runModal] != NSAlertFirstButtonReturn) return;
        removePlist = YES;
    } else {
        NSAlert *a = [NSAlert new];
        a.messageText = @"卸载远程解锁 App？";
        a.informativeText = curBin
            ? [NSString stringWithFormat:
               @"现在的后台配置不是本 App 装的，它指向：\n%@\n\n卸载只删本 App 自己装的程序；这条配置、触发文件、日志都原样不动。", curBin]
            : @"这台机器上没有后台配置，卸载只删本 App 自己装的程序。";
        [a addButtonWithTitle:@"只删本 App 的东西"];
        [a addButtonWithTitle:@"取消"];
        if ([a runModal] != NSAlertFirstButtonReturn) return;
        // 配置不是本 App 装的 → 触发目录留给那条安装用，removePlist 保持 NO
    }

    BOOL dropPw = NO;
    {
        NSAlert *a = [NSAlert new];
        a.messageText = @"钥匙串里那条登录密码呢？";
        a.informativeText = @"这条密码是所有安装共用的——unlock/ 目录里那份旧程序读的也是它。删掉之后旧安装也会失效。";
        [a addButtonWithTitle:@"保留密码"];
        [a addButtonWithTitle:@"连密码一起删"];
        [a addButtonWithTitle:@"取消"];
        NSModalResponse r = [a runModal];
        if (r == NSAlertThirdButtonReturn) return;
        dropPw = (r == NSAlertSecondButtonReturn);
    }

    if (DryRun()) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"演练模式";
        a.informativeText = @"没有真的删任何东西。";
        [a runModal];
        return;
    }

    NSMutableArray<NSString *> *fails = [NSMutableArray array];
    NSString *uid = [NSString stringWithFormat:@"%u", (unsigned)getuid()];
    NSError *e = nil;

    if (removePlist) {
        NSDictionary *bo = RunCmdT(@"/bin/launchctl",
            @[@"bootout", [NSString stringWithFormat:@"gui/%@/%@", uid, kLabel]], nil, 10);
        if ([bo[@"rc"] intValue] != 0) {
            // 非 0 常常是「本来就没加载」（返回 No such process），那不是失败；复查一下再定
            NSDictionary *chk = RunCmdT(@"/bin/launchctl",
                @[@"print", [NSString stringWithFormat:@"gui/%@/%@", uid, kLabel]], nil, 5);
            if ([chk[@"rc"] intValue] == 0)
                [fails addObject:[NSString stringWithFormat:@"停掉后台任务失败（返回 %@）：%@",
                                  bo[@"rc"], Trim((NSString *)(bo[@"err"] ?: @""))]];
        }
        if ([fm fileExistsAtPath:PlistPath()] && ![fm removeItemAtPath:PlistPath() error:&e])
            [fails addObject:[NSString stringWithFormat:@"删配置失败：%@", e.localizedDescription ?: @"未知错误"]];
    }

    // 配置没清干净就别再删二进制了，留着还能用
    if (fails.count == 0) {
        e = nil;
        if ([fm fileExistsAtPath:BinPath()] && ![fm removeItemAtPath:BinPath() error:&e])
            [fails addObject:[NSString stringWithFormat:@"删程序失败：%@", e.localizedDescription ?: @"未知错误"]];
        // 触发目录里有旧安装要用的 trigger / agent.log：
        // 只要还有别的安装（恢复了旧配置，或本来就不是本 App 装的），就不能删它。
        e = nil;
        if (removePlist && [fm fileExistsAtPath:TriggerDir()] && ![fm removeItemAtPath:TriggerDir() error:&e])
            [fails addObject:[NSString stringWithFormat:@"删触发文件失败：%@", e.localizedDescription ?: @"未知错误"]];
    }

    if (dropPw && fails.count) {
        [fails addObject:@"密码没删：前面的步骤有失败，先修好再单独删（这条密码所有安装共用，贸然删会连累别的安装）"];
    } else if (dropPw) {
        NSDictionary *r = RunCmd(@"/usr/bin/security",
                                 @[@"delete-generic-password", @"-a", NSUserName(), @"-s", kService], nil);
        NSString *errText = Trim(r[@"err"] ?: @"");
        BOOL alreadyGone = [errText rangeOfString:@"could not be found"].location != NSNotFound;
        if ([r[@"rc"] intValue] != 0 && !alreadyGone)
            [fails addObject:[NSString stringWithFormat:@"删密码失败（返回 %@）：%@", r[@"rc"], errText]];
    }

    NSAlert *done = [NSAlert new];
    if (fails.count) {
        done.messageText = @"卸载没做完";
        done.informativeText = [NSString stringWithFormat:@"%@\n\n有问题把这段发给 AI。", [fails componentsJoinedByString:@"\n"]];
    } else {
        done.messageText = @"已卸载";
        NSMutableArray *kept = [NSMutableArray array];
        if (!dropPw) [kept addObject:@"钥匙串里的密码（重装时不用再输）"];
        if (!ours && curBin) [kept addObject:@"原来那条后台配置（不是本 App 装的，没动）"];
        if (BackupFiles().count) [kept addObject:[NSString stringWithFormat:@"配置备份（%@）", BackupDir()]];
        done.informativeText = kept.count
            ? [NSString stringWithFormat:@"留着：\n· %@", [kept componentsJoinedByString:@"\n· "]]
            : @"清理干净了。";
    }
    [done runModal];
    [self reprobe:nil];
}

#pragma mark - 导航

- (void)goBack:(id)sender {
    if (self.step > 1) [self showStep:self.step - 1];
}

- (void)goNext:(id)sender {
    if (self.step >= 6) return;
    if (self.step == 1) {
        self.autoRanInstall = NO;
        [self showStep:2];
    } else {
        [self showStep:self.step + 1];
    }
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate *d = [AppDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}
