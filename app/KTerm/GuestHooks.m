// Guest app runtime hooks for KTerm's IPA launcher.
//
// The bundle, executable path, CFBundle, and data container isolation approach
// is adapted from LiveContainer (AGPL-3.0). The arm64 instruction helpers and
// dyld API hooking follow LiveContainer's LCBootstrap.m and Dyld.m. The symbol
// rebinding helper is litehook (MIT) by Lars Fröder.

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/getsect.h>
#import <mach/mach.h>
#import <dlfcn.h>
#import <ptrauth.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>
#import <sys/mman.h>

#import "GuestHooks.h"
#import "litehook.h"

@interface NSBundle (KTermGuestPrivate)
- (id)_cfBundle;
@end

@interface NSUserDefaults (KTermGuestPrivate)
+ (void)setStandardUserDefaults:(NSUserDefaults *)defaults;
- (void)_setIdentifier:(NSString *)identifier;
- (void)_setContainer:(NSURL *)container;
@end

extern const char **_CFGetProcessPath(void);
extern const char **_CFGetProgname(void);
extern volatile kern_return_t litehook_vm_protect(mach_port_name_t target,
                                                  mach_vm_address_t address,
                                                  mach_vm_size_t size,
                                                  boolean_t set_maximum,
                                                  vm_prot_t new_protection);

// MARK: - Small helpers

static void setError(char *buffer, size_t length, NSString *message) {
    if (buffer == NULL || length == 0) {
        return;
    }
    const char *text = message ? message.UTF8String : NULL;
    if (!text) {
        text = "";
    }
    size_t n = strlen(text);
    if (n >= length) {
        n = length - 1;
    }
    memcpy(buffer, text, n);
    buffer[n] = '\0';
}

static NSString *stringFromC(const char *value) {
    if (!value) {
        return nil;
    }
    return [NSString stringWithUTF8String:value];
}

static uint64_t aarch64_get_tbnz_jump_address(uint32_t instruction, uint64_t pc) {
    if ((instruction & 0xFF000000) != 0x37000000) {
        return 0;
    }
    uint32_t imm = ((instruction >> 5) & 0xFFFF) * 4;
    return imm + pc;
}

static uint64_t aarch64_emulate_adrp(uint32_t instruction, uint64_t pc) {
    if ((instruction & 0x9F000000) != 0x90000000) {
        return 0;
    }
    int32_t imm_hi_lo = (instruction & 0xFFFFE0) >> 3;
    imm_hi_lo |= (instruction & 0x60000000) >> 29;
    if (instruction & 0x800000) {
        imm_hi_lo |= 0xFFE00000;
    }
    int64_t imm = ((int64_t)imm_hi_lo << 12);
    return (pc & ~(0xFFFULL)) + imm;
}

static bool aarch64_emulate_add_imm(uint32_t instruction, uint32_t *dst, uint32_t *src, uint32_t *imm) {
    if ((instruction & 0xFF000000) != 0x91000000) {
        return false;
    }
    int32_t imm12 = (instruction & 0x3FFC00) >> 10;
    uint8_t shift = (instruction & 0xC00000) >> 22;
    switch (shift) {
        case 0:
            *imm = imm12;
            break;
        case 1:
            *imm = imm12 << 12;
            break;
        default:
            return false;
    }
    *dst = instruction & 0x1F;
    *src = (instruction >> 5) & 0x1F;
    return true;
}

static uint64_t aarch64_emulate_adrp_add(uint32_t instruction, uint32_t addInstruction, uint64_t pc) {
    uint64_t adrp_target = aarch64_emulate_adrp(instruction, pc);
    if (!adrp_target) {
        return 0;
    }
    uint32_t addDst, addSrc, addImm;
    if (!aarch64_emulate_add_imm(addInstruction, &addDst, &addSrc, &addImm)) {
        return 0;
    }
    if ((instruction & 0x1F) != addSrc) {
        return 0;
    }
    return adrp_target + (uint64_t)addImm;
}

static uint64_t aarch64_emulate_adrp_ldr(uint32_t instruction, uint32_t ldrInstruction, uint64_t pc) {
    uint64_t adrp_target = aarch64_emulate_adrp(instruction, pc);
    if (!adrp_target) {
        return 0;
    }
    if ((instruction & 0x1F) != ((ldrInstruction >> 5) & 0x1F)) {
        return 0;
    }
    if ((ldrInstruction & 0xFFC00000) != 0xF9400000) {
        return 0;
    }
    uint32_t imm12 = ((ldrInstruction >> 10) & 0xFFF) << 3;
    return adrp_target + (uint64_t)imm12;
}

static kern_return_t kterm_vm_protect(mach_port_name_t task, mach_vm_address_t address,
                                      mach_vm_size_t size, boolean_t set_max, vm_prot_t prot) {
    return litehook_vm_protect(task, address, size, set_max, prot);
}

// MARK: - NSBundle and CFBundle main bundle overrides

static NSBundle *gGuestBundle = nil;
static NSString *gGuestExecutablePath = nil;
static NSString *gGuestBundleIdentifier = nil;
static NSString *gGuestContainerPath = nil;
static NSBundle *gHostBundle = nil;
static IMP gOriginalMainBundleIMP = NULL;
static BOOL gBundleHookActive = NO;
// Keep closed guest objects alive for the life of the process. Dropping the
// last reference to a guest app's windows, delegate, or bundle can run guest
// teardown code; an exception or crash there would take KTerm down with it.
static NSMutableArray *gRetiredGuestObjects = nil;

static void retireGuestObject(id object) {
    if (object == nil) {
        return;
    }
    if (gRetiredGuestObjects == nil) {
        gRetiredGuestObjects = [[NSMutableArray alloc] init];
    }
    [gRetiredGuestObjects addObject:object];
}

static void **gCFBundleMainSlot = NULL;
static void *gOldCFBundleMain = NULL;

static char *gOldProcessPath = NULL;
static const char **gProgname = NULL;
static char *gOldProgname = NULL;
static char *gOriginalDyldExecutablePath = NULL;
static char *gInjectedExecutablePath = NULL;
static BOOL gProcessPathPatched = NO;
static BOOL gDyldPathPatched = NO;

static char *gSavedHOME = NULL;
static char *gSavedCFFixedHome = NULL;
static char *gSavedTMPDIR = NULL;

static NSUserDefaults *gOldStandardDefaults = nil;
static NSUserDefaults *gGuestStandardDefaults = nil;
static IMP gOriginalStandardDefaultsIMP = NULL;
static BOOL gDefaultsHookActive = NO;
static BOOL gDefaultsUsedSetter = NO;

static NSBundle *kterm_guest_mainBundle(id self, SEL _cmd) {
    if (gBundleHookActive && gGuestBundle != nil) {
        return gGuestBundle;
    }
    if (gOriginalMainBundleIMP == NULL) {
        return nil;
    }
    return ((NSBundle *(*)(id, SEL))gOriginalMainBundleIMP)(self, _cmd);
}

static void patchMainCFBundle(void) {
    if (gGuestBundle == nil || ![gGuestBundle respondsToSelector:@selector(_cfBundle)]) {
        return;
    }
    void *guestCFBundle = (__bridge void *)[gGuestBundle _cfBundle];
    if (guestCFBundle == NULL) {
        return;
    }

    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = NULL;
    if (@available(iOS 27.0, *)) {
        for (int i = 0; i < 1024; ++i, ++pc) {
            if (((*pc) & 0x7F000000) == 0x36000000) {
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc - 1), *(uint32_t *)(pc + 1), (uint64_t)(pc - 1));
                break;
            }
        }
    } else {
        for (int i = 0; i < 1024; ++i, ++pc) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc - 1), *(uint32_t *)addr, (uint64_t)(pc - 1));
                break;
            }
        }
    }
    if (mainBundleAddr == NULL) {
        return;
    }
    gCFBundleMainSlot = mainBundleAddr;
    gOldCFBundleMain = *mainBundleAddr;
    *mainBundleAddr = guestCFBundle;
}

static void restoreMainCFBundle(void) {
    if (gCFBundleMainSlot != NULL) {
        *gCFBundleMainSlot = gOldCFBundleMain;
    }
    gCFBundleMainSlot = NULL;
    gOldCFBundleMain = NULL;
}

// MARK: - dyld executable path override (LiveContainer approach)

typedef struct {
    void *gap_0x0[2];
    char *mainExecutablePath_old;
    void *gap_0x18;
    char *mainExecutablePath_18_4;
    size_t mainExecutablePathLen_27_0;
} KTermDyldConfig;

typedef struct {
    void *gap_0x0;
    KTermDyldConfig *dyldConfig;
} KTermDyldAPI;

static KTermDyldConfig *gSavedDyldConfig = NULL;
static char **gSavedDyldPathField = NULL;

static int kterm_hook_NSGetExecutablePath(KTermDyldAPI *dyldApiInstancePtr, char *newPath, uint32_t *bufsize) {
    if (dyldApiInstancePtr == NULL || dyldApiInstancePtr->dyldConfig == NULL) {
        return 0;
    }
    KTermDyldConfig *dyldConfig = dyldApiInstancePtr->dyldConfig;
    char **mainExecutablePathPtr = NULL;
    if (dyldConfig->mainExecutablePath_old != NULL && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != NULL && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    }
    if (mainExecutablePathPtr == NULL) {
        return 0;
    }
    gSavedDyldConfig = dyldConfig;
    gSavedDyldPathField = mainExecutablePathPtr;
    kern_return_t ret = kterm_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(*dyldConfig),
                                         false, PROT_READ | PROT_WRITE);
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    if (@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_ro();
    }
    return 0;
}

static bool performHookDyldApi(const char *functionName, uint32_t adrpOffset, void **origFunction, void *hookFunction) {
    uint32_t *baseAddr = (uint32_t *)dlsym(RTLD_DEFAULT, functionName);
    if (baseAddr == NULL) {
        return false;
    }
    uint32_t *adrpInstPtr = baseAddr + adrpOffset;

    static long adrpExtraOffset = -1;
    if (adrpExtraOffset == -1) {
        uint32_t *end = baseAddr + 200;
        for (uint32_t *cur = adrpInstPtr; cur < end; ++cur) {
            if ((*cur & 0x9f000000) != 0x90000000) continue;
            if ((*(cur + 1) & 0xFFC00000) != 0xF9400000) continue;
            if ((*(cur + 2) & 0xFFC00000) != 0xF9400000) continue;
            adrpExtraOffset = cur - adrpInstPtr;
            break;
        }
        if (adrpExtraOffset == -1) {
            return false;
        }
    }
    adrpInstPtr += adrpExtraOffset;

    void *gdyldPtr = (void *)aarch64_emulate_adrp_ldr(*adrpInstPtr, *(adrpInstPtr + 1), (uint64_t)adrpInstPtr);
    if (gdyldPtr == NULL || *(void **)gdyldPtr == NULL) {
        return false;
    }
    void *vtablePtr = **(void ***)gdyldPtr;
    void *vtableFunctionPtr = NULL;
    uint32_t *movInstPtr = adrpInstPtr + 6;
    if ((*movInstPtr & 0x7F800000) == 0x52800000) {
        uint32_t imm16 = (*movInstPtr & 0x1FFFE0) >> 5;
        vtableFunctionPtr = (char *)vtablePtr + imm16;
    } else if ((*movInstPtr & 0xFFE00C00) == 0xF8400C00) {
        uint32_t imm9 = (*movInstPtr & 0x1FF000) >> 12;
        vtableFunctionPtr = (char *)vtablePtr + imm9;
    } else {
        uint32_t *ldrInstPtr2 = adrpInstPtr + 3;
        if ((*ldrInstPtr2 & 0xBFC00000) != 0xB9400000) {
            return false;
        }
        uint32_t size2 = (*ldrInstPtr2 & 0xC0000000) >> 30;
        uint32_t imm12_2 = (*ldrInstPtr2 & 0x3FFC00) >> 10;
        vtableFunctionPtr = (char *)vtablePtr + (imm12_2 << size2);
    }
    if (vtableFunctionPtr == NULL) {
        return false;
    }
    kern_return_t ret = kterm_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr,
                                         sizeof(uintptr_t), false, PROT_READ | PROT_WRITE | VM_PROT_COPY);
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_rw();
    }
    *origFunction = (void *)*(void **)vtableFunctionPtr;
    *(uint64_t *)vtableFunctionPtr = (uint64_t)hookFunction;
    kterm_vm_protect(mach_task_self(), (mach_vm_address_t)vtableFunctionPtr, sizeof(uintptr_t), false, PROT_READ);
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_ro();
    }
    return true;
}

static bool overwriteExecPath(const char *newExecPath) {
    int (*origNSGetExecutablePath)(void *, char *, uint32_t *) = NULL;
    if (!performHookDyldApi("_NSGetExecutablePath", 2, (void **)&origNSGetExecutablePath,
                            (void *)kterm_hook_NSGetExecutablePath)) {
        return false;
    }
    _NSGetExecutablePath((char *)newExecPath, NULL);
    performHookDyldApi("_NSGetExecutablePath", 2, (void **)&origNSGetExecutablePath,
                       (void *)origNSGetExecutablePath);
    return true;
}

// dyld keeps the pointer we pass to _NSGetExecutablePath, so the string must
// stay alive after the call returns (and after this function returns).
static bool setDyldExecutablePath(const char *path) {
    if (path == NULL) {
        return false;
    }
    char *copy = strdup(path);
    if (copy == NULL) {
        return false;
    }
    gSavedDyldConfig = NULL;
    gSavedDyldPathField = NULL;
    if (!overwriteExecPath(copy)) {
        free(copy);
        return false;
    }
    if (gInjectedExecutablePath != NULL) {
        free(gInjectedExecutablePath);
    }
    gInjectedExecutablePath = copy;
    return true;
}

// Put the host executable path back with a single write instead of patching
// dyld's vtable again while closing the guest.
static void restoreDyldExecutablePath(const char *path) {
    if (path == NULL || gSavedDyldConfig == NULL || gSavedDyldPathField == NULL) {
        return;
    }
    char *copy = strdup(path);
    if (copy == NULL) {
        return;
    }
    KTermDyldConfig *dyldConfig = gSavedDyldConfig;
    char **pathField = gSavedDyldPathField;
    kern_return_t ret = kterm_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(*dyldConfig),
                                         false, PROT_READ | PROT_WRITE);
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_rw();
    }
    *pathField = copy;
    if (@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(copy);
    }
    if (ret != KERN_SUCCESS && os_tpro_is_supported()) {
        os_thread_self_restrict_tpro_to_ro();
    }
    if (gInjectedExecutablePath != NULL) {
        free(gInjectedExecutablePath);
    }
    gInjectedExecutablePath = copy;
    gSavedDyldConfig = NULL;
    gSavedDyldPathField = NULL;
}

// MARK: - Environment and NSUserDefaults isolation

static void saveAndSetEnv(const char *name, const char *value, char **saved) {
    const char *current = getenv(name);
    *saved = current ? strdup(current) : NULL;
    if (value) {
        setenv(name, value, 1);
    } else {
        unsetenv(name);
    }
}

static void restoreEnv(const char *name, char *saved) {
    if (saved) {
        setenv(name, saved, 1);
        free(saved);
    } else {
        unsetenv(name);
    }
}

static NSUserDefaults *kterm_guest_standardDefaults(id self, SEL _cmd) {
    if (gDefaultsHookActive && gGuestStandardDefaults != nil) {
        return gGuestStandardDefaults;
    }
    if (gOriginalStandardDefaultsIMP == NULL) {
        return nil;
    }
    return ((NSUserDefaults *(*)(id, SEL))gOriginalStandardDefaultsIMP)(self, _cmd);
}

static void installDefaultsHook(NSString *bundleID, NSString *containerPath) {
    gOldStandardDefaults = [NSUserDefaults standardUserDefaults];
    gGuestStandardDefaults = [[NSUserDefaults alloc] initWithSuiteName:bundleID];
    if ([gGuestStandardDefaults respondsToSelector:@selector(_setIdentifier:)]) {
        [gGuestStandardDefaults _setIdentifier:bundleID];
    }
    if ([gGuestStandardDefaults respondsToSelector:@selector(_setContainer:)]) {
        [gGuestStandardDefaults _setContainer:[NSURL fileURLWithPath:containerPath isDirectory:YES]];
    }
    Class defaultsClass = [NSUserDefaults class];
    if ([defaultsClass respondsToSelector:@selector(setStandardUserDefaults:)]) {
        [defaultsClass setStandardUserDefaults:gGuestStandardDefaults];
        gDefaultsUsedSetter = YES;
        gDefaultsHookActive = YES;
    } else {
        Method method = class_getClassMethod(defaultsClass, @selector(standardUserDefaults));
        if (method) {
            gOriginalStandardDefaultsIMP = method_setImplementation(method, (IMP)kterm_guest_standardDefaults);
            gDefaultsHookActive = YES;
        }
    }
}

static void uninstallDefaultsHook(void) {
    if (!gDefaultsHookActive) {
        return;
    }
    if (gDefaultsUsedSetter) {
        [[NSUserDefaults class] setStandardUserDefaults:gOldStandardDefaults];
    } else if (gOriginalStandardDefaultsIMP != NULL) {
        Method method = class_getClassMethod([NSUserDefaults class], @selector(standardUserDefaults));
        if (method) {
            method_setImplementation(method, gOriginalStandardDefaultsIMP);
        }
    }
    gDefaultsHookActive = NO;
    gDefaultsUsedSetter = NO;
    gOriginalStandardDefaultsIMP = NULL;
    retireGuestObject(gGuestStandardDefaults);
    gGuestStandardDefaults = nil;
    gOldStandardDefaults = nil;
}

// MARK: - Public hook activation

int kterm_guest_hooks_activate(const char *executablePath,
                               const char *bundlePath,
                               const char *bundleIdentifier,
                               const char *containerPath,
                               char *errorMessage,
                               size_t errorMessageLen) {
    if (errorMessage && errorMessageLen) {
        errorMessage[0] = '\0';
    }
    if (!executablePath || !bundlePath || !bundleIdentifier || !containerPath) {
        setError(errorMessage, errorMessageLen, @"missing guest bundle information");
        return 1;
    }
    if (gBundleHookActive) {
        kterm_guest_hooks_deactivate();
    }

    gHostBundle = [NSBundle mainBundle];
    gGuestBundle = [NSBundle bundleWithPath:stringFromC(bundlePath)];
    if (gGuestBundle == nil) {
        setError(errorMessage, errorMessageLen, @"could not open the guest app bundle");
        return 1;
    }
    gGuestExecutablePath = [stringFromC(executablePath) copy];
    gGuestBundleIdentifier = [stringFromC(bundleIdentifier) copy];
    gGuestContainerPath = [stringFromC(containerPath) copy];

    gBundleHookActive = YES;
    Method mainBundleMethod = class_getClassMethod([NSBundle class], @selector(mainBundle));
    if (mainBundleMethod) {
        if (gOriginalMainBundleIMP == NULL) {
            gOriginalMainBundleIMP = method_getImplementation(mainBundleMethod);
        }
        method_setImplementation(mainBundleMethod, (IMP)kterm_guest_mainBundle);
    }
    patchMainCFBundle();

    const char **processPath = _CFGetProcessPath();
    if (processPath) {
        const char *oldPath = *processPath ? *processPath : "";
        gOldProcessPath = strdup(oldPath);
        *processPath = strdup(executablePath);
        gProcessPathPatched = YES;
    }
    const char **progname = _CFGetProgname();
    if (progname) {
        gProgname = progname;
        const char *oldName = *progname ? *progname : "";
        gOldProgname = strdup(oldName);
        *progname = strdup(gGuestExecutablePath.lastPathComponent.UTF8String ?: "guest");
    }

    if (gHostBundle && gHostBundle.executablePath) {
        gOriginalDyldExecutablePath = strdup(gHostBundle.executablePath.fileSystemRepresentation);
    }
    gDyldPathPatched = setDyldExecutablePath(executablePath);

    saveAndSetEnv("HOME", containerPath, &gSavedHOME);
    saveAndSetEnv("CFFIXED_USER_HOME", containerPath, &gSavedCFFixedHome);
    NSString *tmpPath = [stringFromC(containerPath) stringByAppendingPathComponent:@"tmp"];
    saveAndSetEnv("TMPDIR", tmpPath.UTF8String, &gSavedTMPDIR);
    installDefaultsHook(gGuestBundleIdentifier, gGuestContainerPath);

    @try {
        NSMutableArray *arguments = [[NSProcessInfo processInfo].arguments mutableCopy];
        if (arguments.count > 0) {
            arguments[0] = gGuestExecutablePath;
            [[NSProcessInfo processInfo] performSelector:@selector(setArguments:) withObject:arguments];
        }
        [NSProcessInfo processInfo].processName = gGuestExecutablePath.lastPathComponent;
    } @catch (NSException *exception) {
    }
    return 0;
}

void kterm_guest_hooks_deactivate(void) {
    @try {
        if (gHostBundle && gHostBundle.executablePath && gHostBundle.executablePath.length > 0) {
            [[NSProcessInfo processInfo] performSelector:@selector(setArguments:)
                                               withObject:@[gHostBundle.executablePath]];
            [NSProcessInfo processInfo].processName = gHostBundle.executablePath.lastPathComponent;
        }
    } @catch (NSException *exception) {
    }

    @try {
        uninstallDefaultsHook();
    } @catch (NSException *exception) {
    }
    restoreEnv("TMPDIR", gSavedTMPDIR); gSavedTMPDIR = NULL;
    restoreEnv("CFFIXED_USER_HOME", gSavedCFFixedHome); gSavedCFFixedHome = NULL;
    restoreEnv("HOME", gSavedHOME); gSavedHOME = NULL;

    if (gDyldPathPatched && gOriginalDyldExecutablePath) {
        restoreDyldExecutablePath(gOriginalDyldExecutablePath);
    }
    gDyldPathPatched = NO;
    if (gOriginalDyldExecutablePath) {
        free(gOriginalDyldExecutablePath);
        gOriginalDyldExecutablePath = NULL;
    }
    gSavedDyldConfig = NULL;
    gSavedDyldPathField = NULL;

    if (gProgname) {
        *gProgname = gOldProgname;
    }
    gProgname = NULL;
    gOldProgname = NULL;
    if (gProcessPathPatched) {
        const char **processPath = _CFGetProcessPath();
        if (processPath) {
            *processPath = gOldProcessPath;
        }
    }
    gOldProcessPath = NULL;
    gProcessPathPatched = NO;

    @try {
        restoreMainCFBundle();
        if (gBundleHookActive && gOriginalMainBundleIMP != NULL) {
            Method mainBundleMethod = class_getClassMethod([NSBundle class], @selector(mainBundle));
            if (mainBundleMethod) {
                method_setImplementation(mainBundleMethod, gOriginalMainBundleIMP);
            }
        }
    } @catch (NSException *exception) {
    }
    gBundleHookActive = NO;
    retireGuestObject(gGuestBundle);
    retireGuestObject(gHostBundle);
    gGuestBundle = nil;
    gGuestExecutablePath = nil;
    gGuestBundleIdentifier = nil;
    gGuestContainerPath = nil;
    gHostBundle = nil;
}

// MARK: - Guest main / UIApplicationMain capture

static int kterm_guest_ui_application_main(int argc, char **argv, const void *principal, const void *delegate);

typedef int (*KTermUIMainFunction)(int, char **, const void *, const void *);
static KTermUIMainFunction gRealUIMain = NULL;
static BOOL gCaptureUIMain = NO;
static NSString *gCapturedDelegateName = nil;
static NSString *gCapturedPrincipalName = nil;

static int kterm_guest_ui_application_main(int argc, char **argv, const void *principal, const void *delegate) {
    if (gCaptureUIMain) {
        gCapturedPrincipalName = principal ? [((__bridge NSString *)principal) copy] : nil;
        gCapturedDelegateName = delegate ? [((__bridge NSString *)delegate) copy] : nil;
        gCaptureUIMain = NO;
        return 0;
    }
    if (gRealUIMain) {
        return gRealUIMain(argc, argv, principal, delegate);
    }
    return 0;
}

static void *stripPointer(void *pointer) {
#if __arm64__
    return (void *)ptrauth_strip(pointer, ptrauth_key_function_pointer);
#else
    return pointer;
#endif
}

static BOOL guestImageBindsFunction(const void *headerPointer, void *target) {
    if (!headerPointer || !target) {
        return NO;
    }
    const struct mach_header_64 *header = (const struct mach_header_64 *)headerPointer;
    if (header->magic != MH_MAGIC_64) {
        return NO;
    }
    uintptr_t textVM = 0;
    uintptr_t slide = 0;
    const uint8_t *cursor = (const uint8_t *)header + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)cursor;
            if (strncmp(segment->segname, "__TEXT", 16) == 0) {
                textVM = (uintptr_t)segment->vmaddr;
                slide = (uintptr_t)header - textVM;
                break;
            }
        }
        cursor += command->cmdsize;
    }
    cursor = (const uint8_t *)header + sizeof(struct mach_header_64);
    void *strippedTarget = stripPointer(target);
    for (uint32_t i = 0; i < header->ncmds; ++i) {
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)cursor;
            BOOL relevant = strncmp(segment->segname, "__DATA_CONST", 16) == 0
                || strncmp(segment->segname, "__DATA", 16) == 0
                || strncmp(segment->segname, "__AUTH_CONST", 16) == 0;
            if (relevant) {
                const struct section_64 *sections = (const struct section_64 *)(cursor + sizeof(struct segment_command_64));
                for (uint32_t j = 0; j < segment->nsects; ++j) {
                    uint32_t type = sections[j].flags & SECTION_TYPE;
                    if (type != S_NON_LAZY_SYMBOL_POINTERS && type != S_LAZY_SYMBOL_POINTERS) {
                        continue;
                    }
                    uintptr_t start = slide + (uintptr_t)sections[j].addr;
                    size_t count = (size_t)(sections[j].size / sizeof(void *));
                    for (size_t k = 0; k < count; ++k) {
                        void *slot = ((void **)start)[k];
                        if (!slot) continue;
                        if (slot == target || stripPointer(slot) == strippedTarget) {
                            return YES;
                        }
                    }
                }
            }
        }
        cursor += command->cmdsize;
    }
    return NO;
}

static NSString *scanGuestDelegateClass(const char *executablePath) {
    NSString *guestPath = [stringFromC(executablePath) stringByStandardizingPath];
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) {
        return nil;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) {
        return nil;
    }
    count = objc_getClassList(classes, count);
    NSString *best = nil;
    int bestScore = -1;
    for (int i = 0; i < count; ++i) {
        Class cls = classes[i];
        const char *imageName = class_getImageName(cls);
        if (!imageName) continue;
        NSString *imagePath = [stringFromC(imageName) stringByStandardizingPath];
        if (![imagePath isEqualToString:guestPath]) {
            continue;
        }
        BOOL conforms = class_conformsToProtocol(cls, @protocol(UIApplicationDelegate));
        BOOL hasMethod = class_getInstanceMethod(cls, @selector(application:didFinishLaunchingWithOptions:)) != NULL;
        if (!conforms && !hasMethod) {
            continue;
        }
        NSString *name = NSStringFromClass(cls);
        int score = conforms ? 1 : 0;
        if ([name containsString:@"AppDelegate"]) score += 2;
        if (score > bestScore) {
            bestScore = score;
            best = name;
        }
    }
    free(classes);
    return best;
}

int kterm_guest_capture_delegate(const void *imageHeader,
                                 int (*guestMain)(int, char **),
                                 const char *executablePath,
                                 char *delegateName,
                                 size_t delegateNameLen,
                                 char *errorMessage,
                                 size_t errorMessageLen) {
    if (errorMessage && errorMessageLen) {
        errorMessage[0] = '\0';
    }
    if (delegateName && delegateNameLen) {
        delegateName[0] = '\0';
    }
    if (!imageHeader || !guestMain || !executablePath) {
        setError(errorMessage, errorMessageLen, @"missing guest entry information");
        return 1;
    }

    gCapturedDelegateName = nil;
    gCapturedPrincipalName = nil;
    static BOOL uiMainHookIsGlobal = NO;
    if (!gRealUIMain) {
        gRealUIMain = (KTermUIMainFunction)dlsym(RTLD_DEFAULT, "UIApplicationMain");
        if (gRealUIMain) {
            uint32_t before = gRebindCount;
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL,
                                   (void *)gRealUIMain,
                                   (void *)kterm_guest_ui_application_main,
                                   NULL);
            uiMainHookIsGlobal = gRebindCount > before;
        }
    }
    BOOL uiMainHookReady = uiMainHookIsGlobal;
    if (gRealUIMain && !uiMainHookReady) {
        if (guestImageBindsFunction(imageHeader, (void *)gRealUIMain)) {
            litehook_rebind_symbol((const mach_header_u *)imageHeader,
                                   (void *)gRealUIMain,
                                   (void *)kterm_guest_ui_application_main,
                                   NULL);
            uiMainHookReady = YES;
        } else if (guestImageBindsFunction(imageHeader, (void *)kterm_guest_ui_application_main)) {
            // Re-running a guest whose image was rebound on an earlier launch.
            uiMainHookReady = YES;
        }
    }

    if (uiMainHookReady) {
        @try {
            gCaptureUIMain = YES;
            char *argv[2] = { strdup(executablePath), NULL };
            guestMain(1, argv);
            gCaptureUIMain = NO;
            free(argv[0]);
        } @catch (NSException *exception) {
            gCaptureUIMain = NO;
            NSString *reason = exception.reason ?: @"unknown exception";
            setError(errorMessage, errorMessageLen, [NSString stringWithFormat:@"guest main threw: %@", reason]);
            return 1;
        }
    }

    NSString *delegate = gCapturedDelegateName;
    if (delegate.length == 0) {
        delegate = scanGuestDelegateClass(executablePath);
    }
    if (delegate.length > 0 && delegateName && delegateNameLen > 0) {
        const char *text = delegate.UTF8String;
        size_t n = strlen(text);
        if (n >= delegateNameLen) n = delegateNameLen - 1;
        memcpy(delegateName, text, n);
        delegateName[n] = '\0';
    }
    if (delegate.length == 0) {
        setError(errorMessage, errorMessageLen, @"the guest app has no UIApplicationDelegate class");
        return 1;
    }
    return 0;
}

// MARK: - Guest UIKit lifecycle

static id<UIApplicationDelegate> gGuestDelegate = nil;
static id<UIApplicationDelegate> gOldApplicationDelegate = nil;
static NSArray<UIWindow *> *gOldWindows = nil;
static UIWindow *gOldKeyWindow = nil;
static NSArray<UIWindow *> *gGuestWindows = nil;
static id<UIWindowSceneDelegate> gGuestSceneDelegate = nil;
static UIWindowScene *gGuestWindowScene = nil;
static UISceneConnectionOptions *gStoredConnectionOptions = nil;
static BOOL gGuestUIActive = NO;

void kterm_guest_store_scene_options(const void *options) {
    gStoredConnectionOptions = options ? (__bridge UISceneConnectionOptions *)options : nil;
}

static UIWindowScene *activeWindowScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

static NSArray<UIWindow *> *allApplicationWindows(UIApplication *app) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    for (UIWindow *window in app.windows) {
        if (![windows containsObject:window]) {
            [windows addObject:window];
        }
    }
    for (UIScene *scene in app.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (![windows containsObject:window]) {
                    [windows addObject:window];
                }
            }
        }
    }
    return windows;
}

static NSArray<UIWindow *> *visibleHostWindows(UIApplication *app) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIWindow *window in allApplicationWindows(app)) {
        if (!window.hidden && window.rootViewController != nil) {
            [result addObject:window];
        }
    }
    return result;
}

static NSArray<UIWindow *> *collectNewWindows(UIApplication *app, NSArray<UIWindow *> *oldWindows) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIWindow *window in allApplicationWindows(app)) {
        if (!window.hidden && ![oldWindows containsObject:window] && window.rootViewController != nil) {
            [result addObject:window];
        }
    }
    if (gGuestDelegate.window && ![oldWindows containsObject:gGuestDelegate.window]) {
        if (![result containsObject:gGuestDelegate.window]) {
            [result addObject:gGuestDelegate.window];
        }
    }
    if (gGuestSceneDelegate) {
        @try {
            id window = [(id)gGuestSceneDelegate valueForKey:@"window"];
            if ([window isKindOfClass:[UIWindow class]] && ![oldWindows containsObject:window]) {
                if (![result containsObject:(UIWindow *)window]) {
                    [result addObject:(UIWindow *)window];
                }
            }
        } @catch (NSException *exception) {
        }
    }
    return result;
}

static NSString *expandInfoPlistClassName(NSString *name) {
    if (name.length == 0) return name;
    NSString *executable = gGuestBundle.infoDictionary[@"CFBundleExecutable"] ?: @"";
    return [[name stringByReplacingOccurrencesOfString:@"$(PRODUCT_MODULE_NAME)" withString:executable]
                  stringByReplacingOccurrencesOfString:@"$(PRODUCT_NAME)" withString:executable];
}

static void showStoryboardWindow(NSString *storyboardName, UIWindowScene *scene) {
    if (storyboardName.length == 0 || gGuestBundle == nil) {
        return;
    }
    @try {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:storyboardName bundle:gGuestBundle];
        UIViewController *root = [storyboard instantiateInitialViewController];
        if (root == nil) {
            return;
        }
        UIWindow *window = nil;
        if (scene) {
            window = [[UIWindow alloc] initWithWindowScene:scene];
        } else {
            window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
        }
        window.rootViewController = root;
        [window makeKeyAndVisible];
    } @catch (NSException *exception) {
    }
}

int kterm_guest_ui_start(const char *delegateNameC,
                         char *errorMessage,
                         size_t errorMessageLen) {
    if (errorMessage && errorMessageLen) {
        errorMessage[0] = '\0';
    }
    if (gGuestBundle == nil) {
        setError(errorMessage, errorMessageLen, @"guest bundle is not active");
        return 1;
    }
    UIApplication *app = [UIApplication sharedApplication];
    gOldApplicationDelegate = app.delegate;
    gOldWindows = visibleHostWindows(app);
    gOldKeyWindow = nil;
    for (UIWindow *window in gOldWindows) {
        if (window.isKeyWindow) {
            gOldKeyWindow = window;
            break;
        }
    }
    if (!gOldKeyWindow) {
        gOldKeyWindow = gOldWindows.firstObject;
    }

    NSString *delegateName = stringFromC(delegateNameC);
    Class delegateClass = delegateName.length > 0 ? NSClassFromString(delegateName) : Nil;
    if (delegateName.length > 0 && delegateClass == Nil) {
        setError(errorMessage, errorMessageLen, [NSString stringWithFormat:@"could not find guest delegate class %@", delegateName]);
        kterm_guest_ui_stop();
        return 1;
    }
    if (delegateClass != Nil) {
        @try {
            gGuestDelegate = [[delegateClass alloc] init];
        } @catch (NSException *exception) {
            setError(errorMessage, errorMessageLen, [NSString stringWithFormat:@"guest delegate init failed: %@", exception.reason ?: @"unknown"]);
            kterm_guest_ui_stop();
            return 1;
        }
    }

    BOOL succeeded = NO;
    @try {
        if (gGuestDelegate) {
            app.delegate = gGuestDelegate;
        }
        NSDictionary *launchOptions = @{};
        if ([gGuestDelegate respondsToSelector:@selector(application:willFinishLaunchingWithOptions:)]) {
            [gGuestDelegate application:app willFinishLaunchingWithOptions:launchOptions];
        }
        if ([gGuestDelegate respondsToSelector:@selector(application:didFinishLaunchingWithOptions:)]) {
            [gGuestDelegate application:app didFinishLaunchingWithOptions:launchOptions];
        }

        NSString *mainStoryboard = gGuestBundle.infoDictionary[@"UIMainStoryboardFile"]
            ?: gGuestBundle.infoDictionary[@"NSMainStoryboardFile"];
        NSArray<UIWindow *> *guestWindows = collectNewWindows(app, gOldWindows);
        if (guestWindows.count == 0 && mainStoryboard.length > 0) {
            showStoryboardWindow(mainStoryboard, activeWindowScene());
            guestWindows = collectNewWindows(app, gOldWindows);
        }

        if (guestWindows.count == 0) {
            UIWindowScene *scene = activeWindowScene();
            if (scene) {
                UISceneSession *session = scene.session;
                UISceneConnectionOptions *options = gStoredConnectionOptions;
                UISceneConfiguration *configuration = nil;
                if ([gGuestDelegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)]) {
                    configuration = [gGuestDelegate application:app
                        configurationForConnectingSceneSession:session
                                                         options:options];
                }
                Class sceneDelegateClass = configuration ? configuration.delegateClass : Nil;
                NSString *sceneStoryboard = nil;
                NSDictionary *sceneManifest = gGuestBundle.infoDictionary[@"UIApplicationSceneManifest"];
                if ([sceneManifest isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *configurations = sceneManifest[@"UISceneConfigurations"];
                    if ([configurations isKindOfClass:[NSDictionary class]]) {
                        NSArray *appConfigs = configurations[@"UIWindowSceneSessionRoleApplication"];
                        if ([appConfigs isKindOfClass:[NSArray class]] && appConfigs.count > 0
                            && [appConfigs[0] isKindOfClass:[NSDictionary class]]) {
                            NSDictionary *dict = appConfigs[0];
                            if (sceneDelegateClass == Nil && [dict[@"UISceneDelegateClassName"] isKindOfClass:[NSString class]]) {
                                NSString *className = expandInfoPlistClassName(dict[@"UISceneDelegateClassName"]);
                                sceneDelegateClass = NSClassFromString(className);
                            }
                            if ([dict[@"UISceneStoryboardFile"] isKindOfClass:[NSString class]]) {
                                sceneStoryboard = dict[@"UISceneStoryboardFile"];
                            }
                        }
                    }
                }
                if (sceneDelegateClass != Nil) {
                    @try {
                        gGuestSceneDelegate = [[sceneDelegateClass alloc] init];
                        if ([gGuestSceneDelegate respondsToSelector:@selector(scene:willConnectToSession:options:)]) {
                            [gGuestSceneDelegate scene:scene willConnectToSession:session options:options];
                        }
                    } @catch (NSException *exception) {
                        setError(errorMessage, errorMessageLen,
                                 [NSString stringWithFormat:@"guest scene setup failed: %@", exception.reason ?: @"unknown"]);
                        gGuestSceneDelegate = nil;
                    }
                }
                if (configuration && configuration.storyboard) {
                    @try {
                        UIViewController *root = [configuration.storyboard instantiateInitialViewController];
                        if (root) {
                            UIWindow *window = [[UIWindow alloc] initWithWindowScene:scene];
                            window.rootViewController = root;
                            [window makeKeyAndVisible];
                        }
                    } @catch (NSException *exception) {
                    }
                }
                if (gGuestSceneDelegate == nil && sceneStoryboard.length > 0) {
                    showStoryboardWindow(sceneStoryboard, scene);
                }
                guestWindows = collectNewWindows(app, gOldWindows);
                if (guestWindows.count == 0 && sceneStoryboard.length > 0) {
                    showStoryboardWindow(sceneStoryboard, scene);
                    guestWindows = collectNewWindows(app, gOldWindows);
                }
            }
        }

        if (guestWindows.count == 0) {
            [NSException raise:@"KTermGuestNoWindow" format:@"the guest app did not create a window"];
        }

        UIWindowScene *scene = activeWindowScene();
        for (UIWindow *window in guestWindows) {
            if (scene && window.windowScene == nil) {
                window.windowScene = scene;
            }
        }
        UIWindow *keyGuestWindow = gGuestDelegate.window ?: guestWindows.lastObject;
        [keyGuestWindow makeKeyAndVisible];
        gGuestWindows = guestWindows;
        gGuestWindowScene = scene;
        for (UIWindow *window in gOldWindows) {
            window.hidden = YES;
        }

        if ([gGuestDelegate respondsToSelector:@selector(applicationDidBecomeActive:)]) {
            [gGuestDelegate applicationDidBecomeActive:app];
        }
        if (gGuestSceneDelegate && [gGuestSceneDelegate respondsToSelector:@selector(sceneDidBecomeActive:)]) {
            [gGuestSceneDelegate sceneDidBecomeActive:scene];
        }
        gGuestUIActive = YES;
        succeeded = YES;
    } @catch (NSException *exception) {
        setError(errorMessage, errorMessageLen,
                 [NSString stringWithFormat:@"guest app launch failed: %@", exception.reason ?: @"unknown"]);
    }

    if (!succeeded) {
        kterm_guest_ui_stop();
        return 1;
    }
    return 0;
}

void kterm_guest_ui_stop(void) {
    if (!gGuestUIActive && gGuestDelegate == nil && gGuestWindows == nil && gOldWindows == nil) {
        return;
    }
    UIApplication *app = [UIApplication sharedApplication];
    NSArray<UIWindow *> *oldWindows = gOldWindows;
    UIWindow *oldKeyWindow = gOldKeyWindow;
    gOldWindows = nil;
    gOldKeyWindow = nil;

    @try {
        if (gOldApplicationDelegate) {
            app.delegate = gOldApplicationDelegate;
            retireGuestObject(gOldApplicationDelegate);
        }
    } @catch (NSException *exception) {
    }
    @try {
        for (UIWindow *window in oldWindows) {
            window.hidden = NO;
        }
    } @catch (NSException *exception) {
    }
    @try {
        for (UIWindow *window in gGuestWindows) {
            @try {
                window.hidden = YES;
            } @catch (NSException *exception) {
            }
            retireGuestObject(window);
        }
    } @catch (NSException *exception) {
    }
    retireGuestObject(gGuestSceneDelegate);
    retireGuestObject(gGuestDelegate);
    gGuestWindows = nil;
    gGuestSceneDelegate = nil;
    gGuestWindowScene = nil;
    gGuestDelegate = nil;
    gOldApplicationDelegate = nil;
    gGuestUIActive = NO;

    @try {
        if (app.applicationState == UIApplicationStateActive) {
            if (oldKeyWindow) {
                [oldKeyWindow makeKeyAndVisible];
            } else if (oldWindows.count > 0) {
                [oldWindows.firstObject makeKeyAndVisible];
            }
        }
    } @catch (NSException *exception) {
    }
}

void kterm_guest_scene_forward(int event) {
    if (!gGuestSceneDelegate) {
        return;
    }
    UIWindowScene *scene = activeWindowScene() ?: gGuestWindowScene;
    if (!scene) {
        return;
    }
    @try {
        SEL selector = NULL;
        switch (event) {
            case 0: selector = @selector(sceneWillResignActive:); break;
            case 1: selector = @selector(sceneDidBecomeActive:); break;
            case 2: selector = @selector(sceneWillEnterForeground:); break;
            case 3: selector = @selector(sceneDidEnterBackground:); break;
            case 4: selector = @selector(sceneDidDisconnect:); break;
            default: break;
        }
        if (selector && [gGuestSceneDelegate respondsToSelector:selector]) {
            ((void (*)(id, SEL, UIWindowScene *))objc_msgSend)(gGuestSceneDelegate, selector, scene);
        }
    } @catch (NSException *exception) {
    }
}
