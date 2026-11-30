// remote-unlock v4.1 —— 锁屏远程解锁工具（钥匙串版，带显示唤醒等待与结果验证）
// v4.1（2026-11-30）新增三个只读/无副作用开关，供「远程解锁.app」安装器自检用：
//   --version          打印版本后退出
//   --check            只体检不注入：退出码 0=全通 / 2=无辅助功能 / 3=钥匙串无条目
//   --check-ax         只查辅助功能（不读钥匙串）：0=已授权 / 2=未授权
//   --request-access   弹出系统「辅助功能」授权提示（会把自己加进列表），不注入
//   ⚠ 本机 11-14 编译的旧二进制没有这些开关；对它传未知参数会走正常解锁流程。
//     所以 App 只对「自己装的那份」执行 --check，绝不对未知二进制跑。
// remote-unlock v4 —— 锁屏远程解锁工具（钥匙串版，带显示唤醒等待与结果验证）
// 链路：唤醒显示器 → 轮询直到屏幕真正点亮 → 前导键吃掉唤醒输入 → 逐字符注入密码 → 回车
//      → 读 CGSession 的 ScreenIsLocked 验证；仍锁着则最多再试一次（防账户锁定，上限 2 次）。
// v4 变更（2026-11-14，v3 实测 3/10 首试失败、二试即中 → 判定唤醒边缘丢前导字符）：
//   ① 屏亮后先按一次 Shift（不产生字符）作为"牺牲键"吸收被吞掉的唤醒输入；
//   ② 屏亮后总等待 600ms → 1200ms；
//   ③ 密码由单事件整串注入改为逐字符注入（每字符 30ms），避免整段丢失。
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>

static NSString *const kService = @"remote-unlock";

static void wakeDisplay(void) {
    static IOPMAssertionID aid = 0;
    IOPMAssertionDeclareUserActivity((__bridge CFStringRef)kService, kIOPMUserActiveLocal, &aid);
    if (aid) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ IOPMAssertionRelease(aid); });
    }
}

// 等待主显示器退出睡眠（最多 timeoutSec 秒）。黑屏唤醒比想象中慢，这是 v2 失败根因。
static BOOL waitDisplayAwake(int timeoutSec) {
    for (int i = 0; i < timeoutSec * 4; i++) {
        if (!CGDisplayIsAsleep(CGMainDisplayID())) return YES;
        usleep(250 * 1000);
    }
    return !CGDisplayIsAsleep(CGMainDisplayID());
}

static BOOL screenIsLocked(void) {
    CFDictionaryRef d = CGSessionCopyCurrentDictionary();
    if (!d) return NO;  // 读不到（不在 GUI 会话）时按"未锁"处理，交给注入结果判断
    CFBooleanRef v = CFDictionaryGetValue(d, CFSTR("CGSSessionScreenIsLocked"));
    BOOL locked = (v && CFBooleanGetValue(v));
    CFRelease(d);
    return locked;
}

static void nudgeMouse(void) {
    CGEventRef move = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(400, 300), kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, move);
    CFRelease(move);
}

// 逐字符注入：每个 UniChar 单独成事件对，间隔 30ms。
// 整串单事件在 loginwindow 就绪边缘期容易整段丢失（v3 首试失败根因之一）。
static void typeString(NSString *str) {
    CFStringRef cf = (__bridge CFStringRef)str;
    CFIndex len = CFStringGetLength(cf);
    for (CFIndex i = 0; i < len; i++) {
        UniChar ch = CFStringGetCharacterAtIndex(cf, i);
        CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)0, true);
        CGEventKeyboardSetUnicodeString(down, 1, &ch);
        CGEventPost(kCGSessionEventTap, down);
        usleep(30 * 1000);
        CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)0, false);
        CGEventKeyboardSetUnicodeString(up, 1, &ch);
        CGEventPost(kCGSessionEventTap, up);
        usleep(30 * 1000);
        CFRelease(down); CFRelease(up);
    }
}

// 前导"牺牲键"：按一次 Shift（keycode 56），不产生任何字符，
// 专门吸收锁屏界面把首个输入当作"唤醒/展开"消费掉的行为。
static void pressLeadKey(void) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)56, true);
    CGEventPost(kCGSessionEventTap, down);
    usleep(50 * 1000);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)56, false);
    CGEventPost(kCGSessionEventTap, up);
    CFRelease(down); CFRelease(up);
}

static void pressReturn(void) {
    CGEventRef down = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)36, true);
    CGEventPost(kCGSessionEventTap, down);
    usleep(60 * 1000);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL, (CGKeyCode)36, false);
    CGEventPost(kCGSessionEventTap, up);
    CFRelease(down); CFRelease(up);
}

static NSString *fetchPassword(void) {
    NSString *account = NSUserName();
    if ([account isEqualToString:@"root"]) {
        // root 下拿不到"这个用户"，用环境变量指定（例如 sudo REMOTE_UNLOCK_ACCOUNT=alice ...）
        NSString *env = NSProcessInfo.processInfo.environment[@"REMOTE_UNLOCK_ACCOUNT"];
        if (env.length) {
            account = env;
        } else {
            fprintf(stderr, "✗ 以 root 运行时请用 REMOTE_UNLOCK_ACCOUNT=<用户名> 指定钥匙串账号。\n");
            return nil;
        }
    }
    NSTask *task = [NSTask new];
    task.launchPath = @"/usr/bin/security";
    task.arguments = @[@"find-generic-password", @"-a", account, @"-s", kService, @"-w"];
    NSPipe *outPipe = [NSPipe pipe];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;
    @try { [task launch]; [task waitUntilExit]; }
    @catch (NSException *e) { fprintf(stderr, "✗ 调用 security 失败: %s\n", e.reason.UTF8String); return nil; }
    if (task.terminationStatus != 0) {
        fprintf(stderr, "✗ 钥匙串无该条目或访问被拒。请先执行：\n   security add-generic-password -a %s -s %s -w\n",
                account.UTF8String, kService.UTF8String);
        return nil;
    }
    NSData *d = [outPipe.fileHandleForReading readDataToEndOfFile];
    NSString *pass = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!pass) { fprintf(stderr, "✗ 密码解码失败\n"); return nil; }
    pass = [pass stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    if (pass.length == 0) { fprintf(stderr, "✗ 取到的密码为空\n"); return nil; }
    return pass;
}

static void attemptUnlock(NSString *pass) {
    wakeDisplay();
    if (!waitDisplayAwake(8)) {
        fprintf(stderr, "⚠ 等待 8 秒显示器仍未醒，仍尝试注入。\n");
    }
    usleep(1200 * 1000);       // v4：屏亮后再给 loginwindow 更多就绪时间（v3 为 600ms，不够）
    nudgeMouse();
    pressLeadKey();            // v4：牺牲键，吸收被当作"唤醒"消费掉的首个输入
    usleep(400 * 1000);
    typeString(pass);          // v4：逐字符注入
    usleep(200 * 1000);
    pressReturn();
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL testOnly = (argc > 1 && strcmp(argv[1], "--test") == 0);
        BOOL checkOnly = (argc > 1 && strcmp(argv[1], "--check") == 0);
        BOOL requestAccess = (argc > 1 && strcmp(argv[1], "--request-access") == 0);
        BOOL versionOnly = (argc > 1 && strcmp(argv[1], "--version") == 0);
        BOOL checkAXOnly = (argc > 1 && strcmp(argv[1], "--check-ax") == 0);

        if (versionOnly) {
            printf("remote-unlock 4.1\n");
            return 0;
        }

        // 只弹系统授权提示，不注入、不读钥匙串。
        if (requestAccess) {
            NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt: @YES};
            BOOL ok = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            printf("accessibility=%s\n", ok ? "granted" : "denied");
            return ok ? 0 : 2;
        }

        // 只查辅助功能：不碰钥匙串（安装器第 4 步每 2 秒轮询用这个，
        // 钥匙串锁着时读它会反复弹框）。退出码 0=已授权 / 2=未授权。
        if (checkAXOnly) {
            BOOL ax = AXIsProcessTrusted();
            printf("accessibility=%s\n", ax ? "granted" : "denied");
            return ax ? 0 : 2;
        }

        // 只体检：不唤醒屏幕、不注入。退出码给安装器区分故障类型。
        if (checkOnly) {
            BOOL ax = AXIsProcessTrusted();
            NSString *p = fetchPassword();
            if (!ax) {
                printf("accessibility=denied keychain=%s\n", p ? "ok" : "missing");
                return 2;
            }
            if (!p) {
                printf("accessibility=granted keychain=missing\n");
                return 3;
            }
            printf("accessibility=granted keychain=ok length=%lu locked=%s\n",
                   (unsigned long)p.length, screenIsLocked() ? "yes" : "no");
            return 0;
        }

        if (!AXIsProcessTrusted()) {
            fprintf(stderr, "✗ 未获得「辅助功能」授权，注入会被丢弃。\n");
            fprintf(stderr, "  系统设置 → 隐私与安全性 → 辅助功能 → 添加并勾选本程序。\n");
            return 1;
        }
        NSString *pass = fetchPassword();
        if (!pass) return 1;

        if (testOnly) {
            printf("[test] 前置条件全部通过：辅助功能 ✓ 钥匙串读取 ✓（%lu 位）。屏幕锁定状态：%s\n",
                   (unsigned long)pass.length, screenIsLocked() ? "锁着" : "未锁");
            return 0;
        }

        if (!screenIsLocked()) {
            printf("ℹ 屏幕本来就没锁，无需操作。\n");
            return 0;
        }

        // 第 1 次尝试
        attemptUnlock(pass);
        for (int i = 0; i < 12; i++) {            // 最多等 6 秒确认结果
            usleep(500 * 1000);
            if (!screenIsLocked()) { printf("✓ 解锁成功（第 1 次尝试）。\n"); return 0; }
        }

        // 第 2 次尝试（可能第一次撞上显示器唤醒慢/事件丢失）
        fprintf(stderr, "⚠ 第 1 次注入后仍锁定，重试一次…\n");
        attemptUnlock(pass);
        for (int i = 0; i < 12; i++) {
            usleep(500 * 1000);
            if (!screenIsLocked()) { printf("✓ 解锁成功（第 2 次尝试）。\n"); return 0; }
        }

        fprintf(stderr, "✗ 两次注入后屏幕仍锁定。可能原因：密码不对（别再试了，防账户锁定）、"
                        "Secure Input 拦截、或不在 GUI 会话。请手动输密码。\n");
        return 1;
    }
}
