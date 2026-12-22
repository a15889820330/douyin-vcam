#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/types.h>
#import <sys/wait.h>
#import <sys/sysctl.h>
#import <sys/stat.h>
#import <signal.h>
#import <unistd.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <stdlib.h>
#import <stdarg.h>

#define PERSONA_FLAGS_OVERRIDE 1u

extern char **environ;
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict attr, uid_t persona_id, uint32_t flags);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict attr, uid_t uid);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict attr, gid_t gid);

static NSString *const kTargetBundleID = @"com.ss.iphone.ugc.Aweme";
static NSString *const kPluginName = @"DouyinVCam.dylib";
static NSString *const kDirectLoadPath = @"@executable_path/Frameworks/DouyinVCam.dylib";
static NSString *const kRpathLoadPath = @"@rpath/DouyinVCam.dylib";
static NSString *const kFallbackTeamID = @"3JTPEA4UU7";

static NSString *ToolPath(NSString *name)
{
    NSString *p = [[NSBundle mainBundle] pathForResource:name ofType:nil];
    if (!p) return nil;
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:p]) {
        chmod(p.fileSystemRepresentation, 0755);
    }
    return p;
}

static NSString *CpToolPath(void)
{
    if (@available(iOS 16.0, *)) {
        return ToolPath(@"cp");
    }
    return ToolPath(@"cp-15");
}

static NSData *ReadPipeAll(int fd)
{
    NSMutableData *data = [NSMutableData data];
    char buf[4096];
    ssize_t n;
    while ((n = read(fd, buf, sizeof(buf))) > 0) {
        [data appendBytes:buf length:(NSUInteger)n];
    }
    return data;
}

static int RunRoot(NSString *toolName, NSArray<NSString *> *args, NSString **stdoutOut, NSString **stderrOut)
{
    if (stdoutOut) *stdoutOut = @"";
    if (stderrOut) *stderrOut = @"";

    NSString *tool = ToolPath(toolName);
    if (!tool) {
        if (stderrOut) *stderrOut = [NSString stringWithFormat:@"找不到工具：%@", toolName];
        return -1;
    }

    int outPipe[2] = {-1, -1};
    int errPipe[2] = {-1, -1};
    if (pipe(outPipe) != 0) {
        if (stderrOut) *stderrOut = [NSString stringWithFormat:@"pipe 失败：%s", strerror(errno)];
        return -1;
    }
    if (pipe(errPipe) != 0) {
        int e = errno;
        close(outPipe[0]); close(outPipe[1]);
        if (stderrOut) *stderrOut = [NSString stringWithFormat:@"pipe 失败：%s", strerror(e)];
        return -1;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO);
    posix_spawn_file_actions_addclose(&actions, outPipe[0]);
    posix_spawn_file_actions_addclose(&actions, errPipe[0]);
    posix_spawn_file_actions_addclose(&actions, outPipe[1]);
    posix_spawn_file_actions_addclose(&actions, errPipe[1]);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    int pe1 = posix_spawnattr_set_persona_np(&attr, 99, PERSONA_FLAGS_OVERRIDE);
    int pe2 = posix_spawnattr_set_persona_uid_np(&attr, 0);
    int pe3 = posix_spawnattr_set_persona_gid_np(&attr, 0);

    NSMutableArray<NSString *> *argvList = [NSMutableArray arrayWithObject:tool];
    [argvList addObjectsFromArray:args];
    NSUInteger argc = argvList.count;
    char **argv = calloc(argc + 1, sizeof(char *));
    for (NSUInteger i = 0; i < argc; i++) {
        argv[i] = strdup(argvList[i].UTF8String);
    }
    argv[argc] = NULL;

    pid_t pid = 0;
    int rc = posix_spawn(&pid, tool.fileSystemRepresentation, &actions, &attr, argv, environ);

    for (NSUInteger i = 0; i < argc; i++) free(argv[i]);
    free(argv);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);

    close(outPipe[1]);
    close(errPipe[1]);

    if (rc != 0) {
        close(outPipe[0]);
        close(errPipe[0]);
        if (stderrOut) {
            *stderrOut = [NSString stringWithFormat:@"posix_spawn 失败：%s（persona=%d/%d/%d）", strerror(rc), pe1, pe2, pe3];
        }
        return -1;
    }

    NSData *outData = ReadPipeAll(outPipe[0]);
    NSData *errData = ReadPipeAll(errPipe[0]);
    close(outPipe[0]);
    close(errPipe[0]);

    int status = 0;
    waitpid(pid, &status, 0);
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : -2;

    if (stdoutOut) {
        *stdoutOut = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding] ?: @"";
    }
    if (stderrOut) {
        NSMutableString *s = [[[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding] mutableCopy] ?: [NSMutableString string];
        if (pe1 != 0 || pe2 != 0 || pe3 != 0) {
            [s appendFormat:@"\n[进入 root 的 persona 设置返回：%d/%d/%d]\n", pe1, pe2, pe3];
        }
        *stderrOut = s;
    }
    return code;
}

static BOOL RunLogged(NSString *tool, NSArray<NSString *> *args, NSMutableString *log)
{
    [log appendFormat:@"\n$ %@ %@\n", tool, [args componentsJoinedByString:@" "]];
    NSString *out = nil;
    NSString *err = nil;
    int code = RunRoot(tool, args, &out, &err);
    if (out.length > 0) {
        [log appendString:out];
        if (![out hasSuffix:@"\n"]) [log appendString:@"\n"];
    }
    if (err.length > 0) {
        [log appendFormat:@"[stderr] %@", err];
        if (![err hasSuffix:@"\n"]) [log appendString:@"\n"];
    }
    [log appendFormat:@"[%@ 退出码 %d]\n", tool, code];
    return code == 0;
}

static NSDictionary *InfoForApp(NSString *app)
{
    NSString *path = [app stringByAppendingPathComponent:@"Info.plist"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    return [plist isKindOfClass:[NSDictionary class]] ? plist : nil;
}

static NSString *MainExecutablePath(NSString *app)
{
    NSDictionary *info = InfoForApp(app);
    NSString *exe = info[@"CFBundleExecutable"];
    if (![exe isKindOfClass:[NSString class]] || exe.length == 0) exe = @"Aweme";
    return [app stringByAppendingPathComponent:exe];
}

static NSString *DylibPathForApp(NSString *app)
{
    return [[app stringByAppendingPathComponent:@"Frameworks"] stringByAppendingPathComponent:kPluginName];
}

static NSString *FindAwemeAppViaLSProxy(void)
{
    dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
    Class cls = NSClassFromString(@"LSApplicationProxy");
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (![cls respondsToSelector:sel]) return nil;
    id (*send1)(id, SEL, id) = (id (*)(id, SEL, id))objc_msgSend;
    id proxy = send1(cls, sel, kTargetBundleID);
    if (!proxy) return nil;
    SEL urlSel = NSSelectorFromString(@"bundleURL");
    if (![proxy respondsToSelector:urlSel]) return nil;
    id (*send0)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id url = send0(proxy, urlSel);
    if ([url isKindOfClass:[NSURL class]]) return [(NSURL *)url path];
    return nil;
}

static NSString *FindAwemeApp(NSString **versionOut)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *base = @"/var/containers/Bundle/Application";
    NSArray<NSString *> *containers = [fm contentsOfDirectoryAtPath:base error:NULL];
    for (NSString *container in containers) {
        NSString *dir = [base stringByAppendingPathComponent:container];
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:NULL];
        for (NSString *item in items) {
            if (![item hasSuffix:@".app"]) continue;
            NSString *app = [dir stringByAppendingPathComponent:item];
            NSDictionary *info = InfoForApp(app);
            if (![info[@"CFBundleIdentifier"] isEqualToString:kTargetBundleID]) continue;
            if (versionOut) {
                *versionOut = [NSString stringWithFormat:@"%@ (%@)", info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
            }
            return app;
        }
    }

    NSString *fallback = FindAwemeAppViaLSProxy();
    if (fallback) {
        NSDictionary *info = InfoForApp(fallback);
        if (versionOut) {
            *versionOut = [NSString stringWithFormat:@"%@ (%@)", info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleVersion"] ?: @"?"];
        }
        return fallback;
    }
    return nil;
}

static NSArray<NSString *> *LoadedPluginPaths(NSData *data)
{
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (!data || data.length < 32) return result;

    const uint8_t *p = data.bytes;
    uint32_t magic = 0;
    memcpy(&magic, p, sizeof(magic));
    if (magic != 0xFEEDFACF) return result; // thin 64-bit, little-endian

    uint32_t ncmds = 0;
    memcpy(&ncmds, p + 16, sizeof(ncmds));
    NSUInteger off = 32;
    NSUInteger length = data.length;

    for (uint32_t i = 0; i < ncmds; i++) {
        if (off + 8 > length) break;
        uint32_t cmd = 0;
        uint32_t cmdsize = 0;
        memcpy(&cmd, p + off, sizeof(cmd));
        memcpy(&cmdsize, p + off + 4, sizeof(cmdsize));
        if (cmdsize < 8 || off + cmdsize > length) break;

        BOOL isDylib = (cmd == 0x0C) || (cmd == 0x80000018) || (cmd == 0x8000001F) || (cmd == 0x20) || (cmd == 0x8000002F);
        if (isDylib) {
            uint32_t nameOff = 0;
            memcpy(&nameOff, p + off + 8, sizeof(nameOff));
            if (nameOff < cmdsize) {
                const char *s = (const char *)(p + off + nameOff);
                size_t maxLen = cmdsize - nameOff;
                size_t len = strnlen(s, maxLen);
                if (len < maxLen) {
                    NSString *name = [[NSString alloc] initWithBytes:s length:len encoding:NSUTF8StringEncoding];
                    if ([name isEqualToString:kDirectLoadPath] || [name isEqualToString:kRpathLoadPath]) {
                        if (![result containsObject:name]) [result addObject:name];
                    }
                }
            }
        }
        off += cmdsize;
    }
    return result;
}

static NSInteger InjectionState(NSString *app, BOOL *fileOut, BOOL *cmdOut)
{
    NSString *mainPath = MainExecutablePath(app);
    NSData *data = [NSData dataWithContentsOfFile:mainPath];
    BOOL hasCmd = LoadedPluginPaths(data).count > 0;
    BOOL hasFile = [[NSFileManager defaultManager] fileExistsAtPath:DylibPathForApp(app)];
    if (fileOut) *fileOut = hasFile;
    if (cmdOut) *cmdOut = hasCmd;
    if (hasCmd && hasFile) return 1;
    if (!hasCmd && !hasFile) return 0;
    return 2;
}

static NSString *TempDirectory(void)
{
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"douyinswitch"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    return dir;
}

static BOOL SaveEntitlements(NSString *mainPath, NSString *outPath, NSMutableString *log, NSString **teamIDOut)
{
    if (teamIDOut) *teamIDOut = kFallbackTeamID;
    NSString *out = nil;
    NSString *err = nil;
    int code = RunRoot(@"ldid", @[@"-e", mainPath], &out, &err);

    if (code == 0 && out.length > 0 && [out rangeOfString:@"<plist"].location != NSNotFound) {
        [out writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        NSData *data = [out dataUsingEncoding:NSUTF8StringEncoding];
        id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            NSString *tid = plist[@"com.apple.developer.team-identifier"];
            if ([tid isKindOfClass:[NSString class]] && tid.length > 0 && teamIDOut) {
                *teamIDOut = tid;
            } else {
                [log appendString:@"ldid -e 没有读到 team-identifier，使用兜底 3JTPEA4UU7\n"];
            }
        }
        [log appendFormat:@"已读取 entitlements（%lu 字节），teamID=%@\n", (unsigned long)out.length, teamIDOut ? *teamIDOut : kFallbackTeamID];
        return YES;
    }

    [log appendFormat:@"ldid -e 没有读到 entitlements（退出码 %d）%s\n", code, err.length > 0 ? "" : "，将不带 entitlements 重签"];
    if (err.length > 0) [log appendFormat:@"%@\n", err];
    return NO;
}

static BOOL SignMain(NSString *mainPath, BOOL hasEnt, NSString *entPath, NSString *teamID, NSMutableString *log)
{
    if (hasEnt) {
        if (!RunLogged(@"ldid", @[[@"-S" stringByAppendingString:entPath], mainPath], log)) return NO;
    } else {
        if (!RunLogged(@"ldid", @[@"-S", mainPath], log)) return NO;
    }
    return RunLogged(@"ct_bypass", @[@"-r", @"-i", mainPath, @"-t", teamID], log);
}

static int KillAweme(void)
{
    __block int count = 0;

    static int maxArgSize = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        size_t valSize = sizeof(maxArgSize);
        if (sysctl((int[]){CTL_KERN, KERN_ARGMAX}, 2, &maxArgSize, &valSize, NULL, 0) < 0) {
            maxArgSize = 4096;
        }
    });

    size_t procInfoLength = 0;
    if (sysctl((int[]){CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0}, 3, NULL, &procInfoLength, NULL, 0) < 0) return 0;
    struct kinfo_proc *procInfo = (struct kinfo_proc *)calloc(1, procInfoLength + 1);
    if (!procInfo) return 0;
    if (sysctl((int[]){CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0}, 3, procInfo, &procInfoLength, NULL, 0) < 0) {
        free(procInfo);
        return 0;
    }

    int procInfoCnt = (int)(procInfoLength / sizeof(struct kinfo_proc));
    for (int i = 0; i < procInfoCnt; i++) {
        pid_t pid = procInfo[i].kp_proc.p_pid;
        if (pid <= 1) continue;

        size_t argSize = (size_t)maxArgSize;
        if (sysctl((int[]){CTL_KERN, KERN_PROCARGS2, pid, 0}, 3, NULL, &argSize, NULL, 0) < 0) continue;
        char *argBuffer = (char *)calloc(1, argSize + 1);
        if (!argBuffer) continue;
        if (sysctl((int[]){CTL_KERN, KERN_PROCARGS2, pid, 0}, 3, argBuffer, &argSize, NULL, 0) < 0) {
            free(argBuffer);
            continue;
        }
        @autoreleasepool {
            NSString *path = [NSString stringWithUTF8String:(argBuffer + sizeof(int))];
            if ([path containsString:@"/Aweme.app/Aweme"]) {
                if (kill(pid, SIGTERM) == 0) count++;
            }
        }
        free(argBuffer);
    }
    free(procInfo);
    return count;
}

static BOOL InjectPlugin(NSString *app, NSMutableString *log)
{
    NSString *mainPath = MainExecutablePath(app);
    NSString *frameworks = [app stringByAppendingPathComponent:@"Frameworks"];
    NSString *dylibPath = DylibPathForApp(app);
    NSString *entPath = [TempDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"entitlements-%@.plist", [[NSUUID UUID] UUIDString]]];
    NSString *teamID = nil;

    BOOL hasEnt = SaveEntitlements(mainPath, entPath, log, &teamID);
    if (!teamID) teamID = kFallbackTeamID;

    if (![[NSFileManager defaultManager] fileExistsAtPath:frameworks]) {
        NSError *error = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:frameworks withIntermediateDirectories:YES attributes:nil error:&error]) {
            [log appendFormat:@"创建 Frameworks 失败：%@\n", error.localizedDescription];
            return NO;
        }
    }

    NSString *srcDylib = [[NSBundle mainBundle] pathForResource:@"DouyinVCam" ofType:@"dylib"];
    if (!srcDylib) {
        [log appendString:@"错误：App 内置的 DouyinVCam.dylib 不存在\n"];
        return NO;
    }
    NSString *cpTool = CpToolPath();
    if (!cpTool) {
        [log appendString:@"错误：找不到 cp 工具\n"];
        return NO;
    }
    if (!RunLogged(cpTool, @[@"-rfp", srcDylib, dylibPath], log)) return NO;

    NSData *mainData = [NSData dataWithContentsOfFile:mainPath];
    NSArray<NSString *> *existing = LoadedPluginPaths(mainData);
    if (existing.count == 0) {
        if (!RunLogged(@"insert_dylib", @[kDirectLoadPath, mainPath, @"--inplace", @"--overwrite", @"--no-strip-codesig", @"--all-yes", @"--weak"], log)) {
            return NO;
        }
    } else {
        [log appendFormat:@"主二进制已有加载命令：%@\n", [existing componentsJoinedByString:@", "]];
    }

    if (!SignMain(mainPath, hasEnt, entPath, teamID, log)) return NO;
    if (!RunLogged(@"ldid", @[@"-S", dylibPath], log)) return NO;
    if (!RunLogged(@"ct_bypass", @[@"-r", @"-i", dylibPath, @"-t", teamID], log)) return NO;

    if (!RunLogged(@"chown", @[@"33:33", mainPath, dylibPath], log)) {
        [log appendString:@"警告：chown 失败，但文件已写入\n"];
    }
    chmod(mainPath.fileSystemRepresentation, 0755);
    chmod(dylibPath.fileSystemRepresentation, 0755);

    int killed = KillAweme();
    [log appendFormat:@"已关闭抖音进程：%d 个\n", killed];
    return YES;
}

static BOOL EjectPlugin(NSString *app, NSMutableString *log)
{
    NSString *mainPath = MainExecutablePath(app);
    NSString *dylibPath = DylibPathForApp(app);
    NSString *entPath = [TempDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"entitlements-%@.plist", [[NSUUID UUID] UUIDString]]];
    NSString *teamID = nil;

    BOOL hasEnt = SaveEntitlements(mainPath, entPath, log, &teamID);
    if (!teamID) teamID = kFallbackTeamID;

    NSData *mainData = [NSData dataWithContentsOfFile:mainPath];
    NSArray<NSString *> *existing = LoadedPluginPaths(mainData);
    BOOL modifiedMain = NO;
    for (NSString *path in existing) {
        if (!RunLogged(@"optool", @[@"uninstall", @"-p", path, @"-t", mainPath], log)) return NO;
        modifiedMain = YES;
    }
    if (existing.count == 0) {
        [log appendString:@"主二进制没有我们的加载命令，跳过 optool\n"];
    }

    if ([[NSFileManager defaultManager] fileExistsAtPath:dylibPath]) {
        if (!RunLogged(@"rm", @[@"-rf", dylibPath], log)) return NO;
    } else {
        [log appendString:@"Frameworks/DouyinVCam.dylib 不存在，跳过删除\n"];
    }

    if (modifiedMain) {
        if (!SignMain(mainPath, hasEnt, entPath, teamID, log)) return NO;
        if (!RunLogged(@"chown", @[@"33:33", mainPath], log)) {
            [log appendString:@"警告：chown 失败，但主二进制已重签\n"];
        }
        chmod(mainPath.fileSystemRepresentation, 0755);
    }

    int killed = KillAweme();
    [log appendFormat:@"已关闭抖音进程：%d 个\n", killed];
    return YES;
}

@interface SwitchViewController : UIViewController
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *infoLabel;
@property (nonatomic, strong) UISwitch *injectSwitch;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UIButton *openButton;
@property (nonatomic, copy) NSString *appPath;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, strong) dispatch_queue_t opQueue;
@end

@implementation SwitchViewController

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"抖音开关";
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.opQueue = dispatch_queue_create("com.a15889820330.douyinswitch.ops", DISPATCH_QUEUE_SERIAL);

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.font = [UIFont boldSystemFontOfSize:22];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.text = @"检查中…";

    self.infoLabel = [[UILabel alloc] init];
    self.infoLabel.font = [UIFont systemFontOfSize:12];
    self.infoLabel.textColor = [UIColor secondaryLabelColor];
    self.infoLabel.numberOfLines = 0;

    UILabel *switchLabel = [[UILabel alloc] init];
    switchLabel.text = @"注入到抖音";
    switchLabel.font = [UIFont boldSystemFontOfSize:16];

    self.injectSwitch = [[UISwitch alloc] init];
    self.injectSwitch.onTintColor = [UIColor systemOrangeColor];
    [self.injectSwitch addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];

    UIStackView *switchRow = [[UIStackView alloc] initWithArrangedSubviews:@[switchLabel, self.injectSwitch]];
    switchRow.axis = UILayoutConstraintAxisHorizontal;
    switchRow.alignment = UIStackViewAlignmentCenter;
    switchRow.distribution = UIStackViewDistributionEqualSpacing;

    self.refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.refreshButton setTitle:@"刷新状态" forState:UIControlStateNormal];
    self.refreshButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self.refreshButton addTarget:self action:@selector(refreshTapped) forControlEvents:UIControlEventTouchUpInside];

    self.openButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.openButton setTitle:@"打开抖音" forState:UIControlStateNormal];
    self.openButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self.openButton addTarget:self action:@selector(openTapped) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *buttonRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.refreshButton, self.openButton]];
    buttonRow.axis = UILayoutConstraintAxisHorizontal;
    buttonRow.alignment = UIStackViewAlignmentCenter;
    buttonRow.distribution = UIStackViewDistributionFillEqually;
    buttonRow.spacing = 12;

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.hidesWhenStopped = YES;
    self.spinner.hidden = YES;

    UILabel *noteLabel = [[UILabel alloc] init];
    noteLabel.font = [UIFont systemFontOfSize:12];
    noteLabel.textColor = [UIColor secondaryLabelColor];
    noteLabel.numberOfLines = 0;
    noteLabel.text = @"只操作抖音（com.ss.iphone.ugc.Aweme）。注入或弹出后会自动关闭抖音，请重新打开生效。dylib 已被加载后，这个开关不能让它“消失”，只能选择注入或弹出。";

    self.logView = [[UITextView alloc] init];
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.scrollEnabled = YES;
    self.logView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    self.logView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.logView.layer.cornerRadius = 8;
    self.logView.clipsToBounds = YES;
    self.logView.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    self.logView.text = @"状态检查和工具输出会显示在这里。";
    [self.logView.heightAnchor constraintEqualToConstant:220].active = YES;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        self.statusLabel,
        self.infoLabel,
        switchRow,
        buttonRow,
        self.spinner,
        noteLabel,
        self.logView
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:guide.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-20],
        [stack.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-20]
    ]];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(didBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    if (!self.busy) [self refreshStatus];
}

- (void)didBecomeActive
{
    if (!self.busy) [self refreshStatus];
}

- (void)refreshTapped
{
    if (!self.busy) [self refreshStatus];
}

- (void)openTapped
{
    NSArray<NSString *> *schemes = @[@"snssdk1128://", @"aweme://"];
    for (NSString *scheme in schemes) {
        NSURL *url = [NSURL URLWithString:scheme];
        if ([[UIApplication sharedApplication] canOpenURL:url]) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            return;
        }
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"打开失败" message:@"没有找到可用的抖音 URL scheme。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)appendLog:(NSString *)text
{
    if (text.length == 0) return;
    self.logView.text = [self.logView.text stringByAppendingString:text];
    [self.logView scrollRangeToVisible:NSMakeRange(self.logView.text.length, 0)];
}

- (void)refreshStatus
{
    NSString *version = nil;
    NSString *app = FindAwemeApp(&version);
    self.appPath = app;
    if (!app) {
        self.statusLabel.text = @"未找到抖音";
        self.statusLabel.textColor = [UIColor systemRedColor];
        self.infoLabel.text = @"没有找到 bundle id 为 com.ss.iphone.ugc.Aweme 的已安装应用。";
        self.injectSwitch.on = NO;
        self.injectSwitch.enabled = NO;
        return;
    }

    BOOL hasFile = NO;
    BOOL hasCmd = NO;
    NSInteger state = InjectionState(app, &hasFile, &hasCmd);
    self.infoLabel.text = [NSString stringWithFormat:@"版本 %@\n%@", version ?: @"?", app];
    self.injectSwitch.enabled = YES;

    if (state == 1) {
        self.statusLabel.text = @"当前：已注入";
        self.statusLabel.textColor = [UIColor systemGreenColor];
        self.injectSwitch.on = YES;
    } else if (state == 0) {
        self.statusLabel.text = @"当前：未注入";
        self.statusLabel.textColor = [UIColor secondaryLabelColor];
        self.injectSwitch.on = NO;
    } else {
        self.statusLabel.text = @"当前：状态异常";
        self.statusLabel.textColor = [UIColor systemOrangeColor];
        self.injectSwitch.on = hasCmd;
        [self appendLog:[NSString stringWithFormat:@"状态异常：load command=%@, dylib 文件=%@\n", hasCmd ? @"有" : @"无", hasFile ? @"有" : @"无"]];
    }
}

- (void)toggleChanged:(UISwitch *)sender
{
    if (self.busy) return;
    if (!self.appPath) {
        [self refreshStatus];
        return;
    }
    BOOL wantInject = sender.isOn;
    NSString *app = self.appPath;

    self.busy = YES;
    self.injectSwitch.enabled = NO;
    self.refreshButton.enabled = NO;
    self.openButton.enabled = NO;
    self.spinner.hidden = NO;
    [self.spinner startAnimating];
    self.statusLabel.textColor = [UIColor labelColor];
    self.statusLabel.text = wantInject ? @"正在注入…" : @"正在弹出…";

    NSMutableString *log = [NSMutableString string];
    [log appendFormat:@"\n=== %@ ===\n", wantInject ? @"开始注入" : @"开始弹出"];

    dispatch_async(self.opQueue, ^{
        BOOL ok;
        if (wantInject) {
            ok = InjectPlugin(app, log);
        } else {
            ok = EjectPlugin(app, log);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            [self.spinner stopAnimating];
            self.spinner.hidden = YES;
            self.openButton.enabled = YES;
            [self appendLog:log];
            [self refreshStatus];
            self.refreshButton.enabled = YES;

            UIAlertController *alert = [UIAlertController alertControllerWithTitle:(ok ? (wantInject ? @"注入完成" : @"弹出完成") : @"操作失败")
                                                                           message:(ok ? @"抖音已被关闭，请重新打开抖音查看效果。" : @"请查看下方日志。")
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[UINavigationController alloc] initWithRootViewController:[[SwitchViewController alloc] init]];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[])
{
    @autoreleasepool {
        setenv("DISABLE_TWEAKS", "1", 1);
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
