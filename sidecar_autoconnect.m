#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static const uint32_t kAnchorVendorID  = 0xF00D;
static const uint32_t kAnchorProductID = 0x51DC;
static const uint32_t kAnchorSerialNum = 0x0001;
static const uint32_t kSidecarModelID  = 0x111E;

// Forward declarations for SidecarCore private framework classes
@interface NSObject (SidecarCoreAPI)
+ (instancetype)sharedManager;
+ (BOOL)isSupported;
- (NSArray *)devices;
- (NSArray *)connectedDevices;
- (NSArray *)recentDevices;
- (id)configForDevice:(id)device;
- (void)connectToDevice:(id)device completion:(void (^)(NSError *error))completion;
- (void)connectToDevice:(id)device withConfig:(id)config completion:(void (^)(NSError *error))completion;
- (void)disconnectFromDevice:(id)device completion:(void (^)(NSError *error))completion;
- (NSString *)name;
- (NSUUID *)identifier;
@end

// Typed protocols for CoreGraphics CGVirtualDisplay classes (resolved dynamically via NSClassFromString)
@protocol CGVDModeProto <NSObject>
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

@protocol CGVDSettingsProto <NSObject>
- (void)setHiDPI:(uint32_t)hiDPI;
- (void)setModes:(NSArray *)modes;
@end

@protocol CGVDDescriptorProto <NSObject>
- (void)setVendorID:(uint32_t)vendorID;
- (void)setProductID:(uint32_t)productID;
- (void)setSerialNum:(uint32_t)serialNum;
- (void)setName:(NSString *)name;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setMaxPixelsWide:(uint32_t)w;
- (void)setMaxPixelsHigh:(uint32_t)h;
- (void)setRedPrimary:(CGPoint)p;
- (void)setGreenPrimary:(CGPoint)p;
- (void)setBluePrimary:(CGPoint)p;
- (void)setWhitePoint:(CGPoint)p;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@protocol CGVirtualDisplayProto <NSObject>
- (instancetype)initWithDescriptor:(id<CGVDDescriptorProto>)descriptor;
- (BOOL)applySettings:(id<CGVDSettingsProto>)settings;
- (CGDirectDisplayID)displayID;
@end

typedef CFDictionaryRef (*CoreDisplayCreateInfoFn)(CGDirectDisplayID display);

static void LogMsg(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void LogMsg(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });
    NSString *ts = [fmt stringFromDate:[NSDate date]];
    fprintf(stdout, "[%s] %s\n", [ts UTF8String], [msg UTF8String]);
    fflush(stdout);
}

static NSDictionary *GetCoreDisplayInfo(CGDirectDisplayID d) {
    static CoreDisplayCreateInfoFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *h = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY);
        if (h) {
            fn = (CoreDisplayCreateInfoFn)dlsym(h, "CoreDisplay_DisplayCreateInfoDictionary");
        }
    });
    if (!fn) return nil;
    CFDictionaryRef dictRef = fn(d);
    if (!dictRef) return nil;
    return (__bridge_transfer NSDictionary *)dictRef;
}

static NSString *GetDisplayProductName(CGDirectDisplayID d) {
    NSDictionary *info = GetCoreDisplayInfo(d);
    id prodName = info[@"DisplayProductName"];
    if ([prodName isKindOfClass:[NSString class]]) {
        return prodName;
    }
    if ([prodName isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)prodName;
        if (dict[@"en_US"]) return dict[@"en_US"];
        return [[dict allValues] firstObject];
    }
    return nil;
}

static BOOL IsAnchorDisplay(CGDirectDisplayID d, CGDirectDisplayID knownAnchorID) {
    if (knownAnchorID != 0 && d == knownAnchorID) return YES;
    return (CGDisplayVendorNumber(d) == kAnchorVendorID &&
            CGDisplayModelNumber(d) == kAnchorProductID);
}

static BOOL IsSidecarDisplay(CGDirectDisplayID d, CGDirectDisplayID knownAnchorID) {
    if (IsAnchorDisplay(d, knownAnchorID)) return NO;
    if (CGDisplayIsBuiltin(d)) return NO;
    if (CGDisplayModelNumber(d) == kSidecarModelID) return YES;

    NSDictionary *info = GetCoreDisplayInfo(d);
    NSString *name = GetDisplayProductName(d);
    if (name) {
        if ([name rangeOfString:@"Sidecar" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [name rangeOfString:@"iPad" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    if ([info[@"kCGDisplayIsVirtualDevice"] boolValue]) {
        uint32_t vendor = CGDisplayVendorNumber(d);
        // Apple virtual display vendor IDs used by Sidecar
        if (vendor == 0x0610 || vendor == 0x756E6B6E) {
            return YES;
        }
    }
    return NO;
}

static BOOL IsPhysicalDisplay(CGDirectDisplayID d, CGDirectDisplayID knownAnchorID) {
    if (CGDisplayPixelsWide(d) <= 1 && CGDisplayPixelsHigh(d) <= 1) return NO;
    if (IsAnchorDisplay(d, knownAnchorID)) return NO;
    if (IsSidecarDisplay(d, knownAnchorID)) return NO;
    return YES;
}

static void WakeDisplaySubsystem(void) {
    IOPMAssertionID assertionID = kIOPMNullAssertionID;
    IOReturn ret = IOPMAssertionDeclareUserActivity(
        CFSTR("SidecarAutoConnect Display Wake"),
        kIOPMUserActiveLocal,
        &assertionID
    );
    (void)ret;
}

static BOOL IsIOEntryIPad(io_service_t dev) {
    io_name_t entryName = {0};
    if (IORegistryEntryGetName(dev, entryName) == KERN_SUCCESS) {
        NSString *nameStr = [NSString stringWithUTF8String:entryName];
        if ([nameStr rangeOfString:@"iPad" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    CFTypeRef prodRef = IORegistryEntryCreateCFProperty(dev, CFSTR("USB Product Name"), kCFAllocatorDefault, 0);
    if (prodRef) {
        BOOL match = NO;
        if (CFGetTypeID(prodRef) == CFStringGetTypeID()) {
            NSString *prodStr = (__bridge NSString *)prodRef;
            if ([prodStr rangeOfString:@"iPad" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                match = YES;
            }
        }
        CFRelease(prodRef);
        if (match) return YES;
    }
    return NO;
}

static BOOL IsAnyIPadConnectedViaUSB(void) {
    CFMutableDictionaryRef matching = IOServiceMatching("IOUSBHostDevice");
    if (!matching) return NO;
    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
        return NO;
    }
    BOOL found = NO;
    io_service_t dev;
    while ((dev = IOIteratorNext(iter)) != 0) {
        if (IsIOEntryIPad(dev)) {
            found = YES;
        }
        IOObjectRelease(dev);
        if (found) break;
    }
    if (iter) IOObjectRelease(iter);
    return found;
}

@interface SidecarAutoController : NSObject
@property (nonatomic, strong) id displayManager;
@property (nonatomic, strong) id<CGVirtualDisplayProto> headlessVirtualDisplay;
@property (nonatomic, copy) NSString *preferredDeviceName;
@property (nonatomic, assign) BOOL forceMirror;
@property (nonatomic, strong) dispatch_source_t retryTimer;
@property (nonatomic, assign) NSInteger attemptCount;
@property (nonatomic, assign) NSInteger maxAttempts;
@property (nonatomic, assign) BOOL isConnecting;
@property (nonatomic, strong) NSDate *connectStartDate;
@property (nonatomic, assign) BOOL hadPhysicalDisplay;
@property (nonatomic, assign) BOOL isConfiguringTopology;
@end

static void DisplayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo);

@implementation SidecarAutoController

- (instancetype)initWithDeviceName:(NSString *)deviceName forceMirror:(BOOL)forceMirror {
    self = [super init];
    if (self) {
        void *handle = dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_NOW);
        if (!handle) {
            LogMsg(@"ERROR: Failed to load SidecarCore.framework: %s", dlerror());
            return nil;
        }
        Class mgrClass = NSClassFromString(@"SidecarDisplayManager");
        if (!mgrClass || ![mgrClass isSupported]) {
            LogMsg(@"ERROR: SidecarDisplayManager is not available or not supported on this Mac.");
            return nil;
        }
        _displayManager = [mgrClass sharedManager];
        _preferredDeviceName = [deviceName copy];
        _forceMirror = forceMirror;
        _hadPhysicalDisplay = ([self countPhysicalDisplays] > 0);
    }
    return self;
}

- (CGDirectDisplayID)currentAnchorDisplayID {
    if (!self.headlessVirtualDisplay) return 0;
    return [self.headlessVirtualDisplay displayID];
}

- (uint32_t)countPhysicalDisplays {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    CGDirectDisplayID anchorID = [self currentAnchorDisplayID];
    uint32_t phys = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (IsPhysicalDisplay(displays[i], anchorID)) {
            phys++;
        }
    }
    return phys;
}

- (CGDirectDisplayID)findSidecarDisplayID {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    CGDirectDisplayID anchorID = [self currentAnchorDisplayID];
    for (uint32_t i = 0; i < count; i++) {
        if (IsSidecarDisplay(displays[i], anchorID)) {
            return displays[i];
        }
    }
    return 0;
}

- (CGDirectDisplayID)findAnchorDisplayIDInOnlineList {
    uint32_t count = 0;
    CGDirectDisplayID displays[16];
    if (CGGetOnlineDisplayList(16, displays, &count) != kCGErrorSuccess) {
        return 0;
    }
    CGDirectDisplayID anchorID = [self currentAnchorDisplayID];
    for (uint32_t i = 0; i < count; i++) {
        if (IsAnchorDisplay(displays[i], anchorID)) {
            return displays[i];
        }
    }
    return 0;
}

- (BOOL)ensureHeadlessAnchorDisplay {
    if ([self countPhysicalDisplays] > 0) {
        return YES;
    }
    if (self.headlessVirtualDisplay && [self findAnchorDisplayIDInOnlineList] != 0) {
        return YES;
    }

    WakeDisplaySubsystem();

    Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
    Class vdCls = NSClassFromString(@"CGVirtualDisplay");
    if (!descCls || !settingsCls || !modeCls || !vdCls) {
        LogMsg(@"ERROR: CGVirtualDisplay classes unavailable in CoreGraphics.");
        return NO;
    }

    id<CGVDDescriptorProto> desc = [[descCls alloc] init];
    [desc setVendorID:kAnchorVendorID];
    [desc setProductID:kAnchorProductID];
    [desc setSerialNum:kAnchorSerialNum];
    [desc setName:@"Mac Headless Anchor"];
    [desc setMaxPixelsWide:3840];
    [desc setMaxPixelsHigh:2400];
    [desc setSizeInMillimeters:CGSizeMake(240.0, 168.0)];
    [desc setRedPrimary:CGPointMake(0.6797, 0.3203)];
    [desc setGreenPrimary:CGPointMake(0.2646, 0.6904)];
    [desc setBluePrimary:CGPointMake(0.1503, 0.0605)];
    [desc setWhitePoint:CGPointMake(0.3127, 0.3290)];
    [desc setDispatchQueue:dispatch_get_main_queue()];

    id<CGVirtualDisplayProto> vd = [(id<CGVirtualDisplayProto>)[vdCls alloc] initWithDescriptor:desc];
    if (!vd) {
        LogMsg(@"ERROR: Failed to instantiate CGVirtualDisplay.");
        return NO;
    }

    // Provide 2x + 1x mode pairs for common iPad Sidecar & 16:9 Retina resolutions
    const uint32_t resPairs[][2] = {
        {2360, 1640}, {1180,  820}, // iPad Air 10.9"/11" full screen @2x
        {2204, 1484}, {1102,  742}, // iPad Air 10.9"/11" with Sidebar + Touch Bar @2x
        {2204, 1640}, {1102,  820}, // iPad Air with Sidebar only @2x
        {2360, 1484}, {1180,  742}, // iPad Air with Touch Bar only @2x
        {2420, 1668}, {1210,  834}, // iPad Pro 11" (M4) @2x
        {2388, 1668}, {1194,  834}, // iPad Pro 11" @2x
        {2732, 2048}, {1366, 1024}, // iPad Pro 12.9" @2x
        {3840, 2160}, {1920, 1080}, // 1080p HiDPI fallback (remote desktop)
    };
    NSMutableArray *modes = [NSMutableArray array];
    size_t numModes = sizeof(resPairs) / sizeof(resPairs[0]);
    for (size_t i = 0; i < numModes; i++) {
        id m = [(id<CGVDModeProto>)[modeCls alloc] initWithWidth:resPairs[i][0] height:resPairs[i][1] refreshRate:60.0];
        if (m) [modes addObject:m];
    }

    id<CGVDSettingsProto> settings = [[settingsCls alloc] init];
    [settings setHiDPI:1];
    [settings setModes:modes];
    BOOL applied = [vd applySettings:settings];

    self.headlessVirtualDisplay = vd;
    CGDirectDisplayID vdID = [vd displayID];
    LogMsg(@"Created headless virtual display (ID=%u, applySettings=%s) to anchor Sidecar without external monitor.",
           vdID, applied ? "YES" : "NO");
    return (vdID != 0);
}

- (void)releaseHeadlessAnchorIfPhysicalPresent {
    if (self.headlessVirtualDisplay && [self countPhysicalDisplays] > 0) {
        CGDirectDisplayID oldID = [self.headlessVirtualDisplay displayID];
        self.headlessVirtualDisplay = nil;
        LogMsg(@"Physical display detected; released headless virtual display (ID=%u).", oldID);
    }
}

- (void)configureDisplayTopology {
    if (self.isConfiguringTopology) return;
    self.isConfiguringTopology = YES;

    uint32_t physCount = [self countPhysicalDisplays];
    CGDirectDisplayID sidecarID = [self findSidecarDisplayID];
    CGDirectDisplayID anchorID = [self findAnchorDisplayIDInOnlineList];

    if (physCount == 0) {
        // Headless + iPad mode: mirror the invisible anchor display onto the Sidecar iPad display
        // (making Sidecar the master display -> "Optimize for iPad" single-screen native resolution)
        if (anchorID != 0 && sidecarID != 0) {
            CGDirectDisplayID currentMaster = CGDisplayMirrorsDisplay(anchorID);
            if (currentMaster != sidecarID) {
                CGDisplayConfigRef configRef = NULL;
                if (CGBeginDisplayConfiguration(&configRef) == kCGErrorSuccess) {
                    CGConfigureDisplayMirrorOfDisplay(configRef, anchorID, sidecarID);
                    CGError err = CGCompleteDisplayConfiguration(configRef, kCGConfigureForSession);
                    if (err == kCGErrorSuccess) {
                        LogMsg(@"Mirrored headless anchor (%u) -> Sidecar iPad (%u) [Optimize for iPad, single screen].",
                               anchorID, sidecarID);
                    } else {
                        LogMsg(@"WARN: CGCompleteDisplayConfiguration returned %d while mirroring anchor -> Sidecar.", err);
                    }
                }
            }
        }
    } else {
        // Physical monitor is online: release headless anchor and apply user's mirror/extend preference
        [self releaseHeadlessAnchorIfPhysicalPresent];
        if (self.forceMirror && sidecarID != 0) {
            // Find first physical display to act as master
            uint32_t count = 0;
            CGDirectDisplayID displays[16];
            CGDirectDisplayID physMaster = 0;
            if (CGGetOnlineDisplayList(16, displays, &count) == kCGErrorSuccess) {
                for (uint32_t i = 0; i < count; i++) {
                    if (IsPhysicalDisplay(displays[i], 0)) {
                        physMaster = displays[i];
                        break;
                    }
                }
            }
            if (physMaster != 0 && CGDisplayMirrorsDisplay(sidecarID) != physMaster) {
                CGDisplayConfigRef configRef = NULL;
                if (CGBeginDisplayConfiguration(&configRef) == kCGErrorSuccess) {
                    CGConfigureDisplayMirrorOfDisplay(configRef, sidecarID, physMaster);
                    CGCompleteDisplayConfiguration(configRef, kCGConfigureForSession);
                    LogMsg(@"Mirrored Sidecar (%u) -> physical display (%u).", sidecarID, physMaster);
                }
            }
        }
    }

    self.isConfiguringTopology = NO;
}

- (void)handleDisplayReconfigurationWithFlags:(CGDisplayChangeSummaryFlags)flags {
    if (flags & kCGDisplayBeginConfigurationFlag) {
        return;
    }
    BOOL hasPhysNow = ([self countPhysicalDisplays] > 0);
    BOOL lostPhys = (self.hadPhysicalDisplay && !hasPhysNow);
    self.hadPhysicalDisplay = hasPhysNow;

    if (!hasPhysNow) {
        [self ensureHeadlessAnchorDisplay];
        if (lostPhys && IsAnyIPadConnectedViaUSB()) {
            LogMsg(@"External monitor turned off/disconnected while iPad is on USB; ensuring Sidecar stays connected.");
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                if (![strongSelf isAlreadyConnected] || [strongSelf findSidecarDisplayID] == 0) {
                    [strongSelf startConnectRetryWithReason:@"external display turned off"
                                                maxAttempts:20
                                                   interval:3.0
                                               initialDelay:0.5];
                } else {
                    [strongSelf configureDisplayTopology];
                }
            });
            return;
        }
    } else {
        // Debounce physical display arrival slightly before releasing anchor
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf configureDisplayTopology];
        });
        return;
    }

    if ([self findSidecarDisplayID] != 0) {
        [self configureDisplayTopology];
    }
}

- (id)selectTargetDeviceFrom:(NSArray *)devices {
    if (devices.count == 0) return nil;
    if (self.preferredDeviceName.length > 0) {
        for (id d in devices) {
            if ([[d name] caseInsensitiveCompare:self.preferredDeviceName] == NSOrderedSame) {
                return d;
            }
        }
        for (id d in devices) {
            if ([[d name] rangeOfString:self.preferredDeviceName options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return d;
            }
        }
        return nil;
    }
    NSArray *recent = [self.displayManager recentDevices];
    if (recent.count > 0) {
        NSUUID *recentID = [recent.firstObject identifier];
        for (id d in devices) {
            if (recentID && [[d identifier] isEqual:recentID]) {
                return d;
            }
        }
    }
    return devices.firstObject;
}

- (BOOL)isAlreadyConnected {
    NSArray *connected = [self.displayManager connectedDevices];
    if (connected.count == 0) return NO;
    if (self.preferredDeviceName.length > 0) {
        return [self selectTargetDeviceFrom:connected] != nil;
    }
    return YES;
}

- (void)stopRetryTimer {
    if (self.retryTimer) {
        dispatch_source_cancel(self.retryTimer);
        self.retryTimer = nil;
    }
    self.attemptCount = 0;
}

- (void)startConnectRetryWithReason:(NSString *)reason
                        maxAttempts:(NSInteger)maxAttempts
                           interval:(NSTimeInterval)interval
                       initialDelay:(NSTimeInterval)initialDelay {
    [self stopRetryTimer];
    WakeDisplaySubsystem();
    [self ensureHeadlessAnchorDisplay];

    self.maxAttempts = maxAttempts;
    self.attemptCount = 0;

    LogMsg(@"Triggering Sidecar auto-connect (%@) — up to %ld attempts every %.0fs.",
           reason, (long)maxAttempts, interval);

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    self.retryTimer = timer;

    uint64_t startNs = (uint64_t)(initialDelay * NSEC_PER_SEC);
    uint64_t intervalNs = (uint64_t)(interval * NSEC_PER_SEC);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, startNs), intervalNs, (uint64_t)(0.2 * NSEC_PER_SEC));

    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf performRetryTick];
    });
    dispatch_resume(timer);
}

- (void)performRetryTick {
    if (!IsAnyIPadConnectedViaUSB()) {
        LogMsg(@"iPad is no longer attached via USB. Stopping retry loop.");
        [self stopRetryTimer];
        return;
    }

    WakeDisplaySubsystem();
    BOOL newlyCreatedAnchor = ([self countPhysicalDisplays] == 0 && [self findAnchorDisplayIDInOnlineList] == 0);
    [self ensureHeadlessAnchorDisplay];
    if (newlyCreatedAnchor) {
        LogMsg(@"Waiting briefly for headless virtual display to settle before Sidecar connect...");
        return;
    }

    CGDirectDisplayID activeSidecarID = [self findSidecarDisplayID];
    if ([self isAlreadyConnected] && activeSidecarID != 0) {
        NSArray *connected = [self.displayManager connectedDevices];
        LogMsg(@"Sidecar is active on '%@' (CGDisplayID=%u). Auto-connect complete.",
               [[connected.firstObject name] description], activeSidecarID);
        [self configureDisplayTopology];
        [self stopRetryTimer];
        return;
    }

    if (self.isConnecting) {
        NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.connectStartDate];
        if (elapsed < 12.0) {
            return;
        }
        LogMsg(@"Previous connection call timed out after %.0fs; resetting in-flight state.", elapsed);
        self.isConnecting = NO;
    }

    self.attemptCount += 1;
    if (self.attemptCount > self.maxAttempts) {
        LogMsg(@"Reached maximum %ld attempts without stable Sidecar display. Waiting for next event.",
               (long)self.maxAttempts);
        [self stopRetryTimer];
        return;
    }

    NSArray *devices = [self.displayManager devices];
    id target = [self selectTargetDeviceFrom:devices];
    if (!target) {
        LogMsg(@"Attempt %ld/%ld: No matching Sidecar iPad available yet (Sidecar devices count=%lu). Waiting...",
               (long)self.attemptCount, (long)self.maxAttempts, (unsigned long)devices.count);
        return;
    }

    NSString *devName = [target name] ?: @"iPad";
    LogMsg(@"Attempt %ld/%ld: Connecting Sidecar to '%@'...",
           (long)self.attemptCount, (long)self.maxAttempts, devName);

    self.isConnecting = YES;
    self.connectStartDate = [NSDate date];

    __weak typeof(self) weakSelf = self;
    [self.displayManager connectToDevice:target completion:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (error) {
                strongSelf.isConnecting = NO;
                LogMsg(@"Attempt %ld/%ld failed: %@ (ensure iPad is unlocked & trusted).",
                       (long)strongSelf.attemptCount, (long)strongSelf.maxAttempts, error.localizedDescription);
                return;
            }

            LogMsg(@"Sidecar connect request accepted for '%@'; verifying display stays online...", devName);
            // Verify 1.8s later that SidecarDisplayAgent kept the display online (did not abort)
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf) return;
                innerSelf.isConnecting = NO;
                CGDirectDisplayID scID = [innerSelf findSidecarDisplayID];
                if ([innerSelf isAlreadyConnected] && scID != 0) {
                    LogMsg(@"Verified Sidecar display (ID=%u) is live and stable on '%@'!", scID, devName);
                    [innerSelf configureDisplayTopology];
                    [innerSelf stopRetryTimer];
                } else {
                    LogMsg(@"WARN: Sidecar display was not retained after connect (connected=%s, displayID=%u); will retry...",
                           [innerSelf isAlreadyConnected] ? "YES" : "NO", scID);
                }
            });
        });
    }];
}

@end

static void DisplayReconfigCallback(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *userInfo) {
    (void)display;
    SidecarAutoController *controller = (__bridge SidecarAutoController *)userInfo;
    [controller handleDisplayReconfigurationWithFlags:flags];
}

static void USBDeviceAddedCallback(void *refCon, io_iterator_t iterator) {
    SidecarAutoController *controller = (__bridge SidecarAutoController *)refCon;
    BOOL ipadAdded = NO;
    io_service_t dev;
    while ((dev = IOIteratorNext(iterator)) != 0) {
        if (IsIOEntryIPad(dev)) {
            ipadAdded = YES;
        }
        IOObjectRelease(dev);
    }
    if (ipadAdded) {
        LogMsg(@"USB event: iPad cable connected.");
        [controller startConnectRetryWithReason:@"USB cable plugged in"
                                    maxAttempts:30
                                       interval:3.0
                                   initialDelay:1.5];
    }
}

static void USBDeviceRemovedCallback(void *refCon, io_iterator_t iterator) {
    SidecarAutoController *controller = (__bridge SidecarAutoController *)refCon;
    BOOL ipadRemoved = NO;
    io_service_t dev;
    while ((dev = IOIteratorNext(iterator)) != 0) {
        if (IsIOEntryIPad(dev)) {
            ipadRemoved = YES;
        }
        IOObjectRelease(dev);
    }
    if (ipadRemoved && !IsAnyIPadConnectedViaUSB()) {
        LogMsg(@"USB event: iPad cable disconnected.");
        [controller stopRetryTimer];
    }
}

static int RunStatusMode(SidecarAutoController *controller) {
    for (int i = 0; i < 10; i++) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        if ([[controller.displayManager devices] count] > 0) break;
    }
    BOOL usb = IsAnyIPadConnectedViaUSB();
    uint32_t dispCount = 0;
    CGDirectDisplayID displays[16];
    CGGetOnlineDisplayList(16, displays, &dispCount);

    printf("iPad USB Connected : %s\n", usb ? "YES" : "NO");
    printf("Online Displays    : %u (MainDisplayID=%u)\n", dispCount, CGMainDisplayID());
    for (uint32_t i = 0; i < dispCount; i++) {
        CGDirectDisplayID d = displays[i];
        const char *role = "Physical";
        if (IsAnchorDisplay(d, 0)) role = "HeadlessAnchor";
        else if (IsSidecarDisplay(d, 0)) role = "Sidecar";
        CGDirectDisplayID mirrorMaster = CGDisplayMirrorsDisplay(d);
        NSString *prodName = GetDisplayProductName(d) ?: @"Unknown";
        printf("  - ID=%u [%s] '%s' %zux%zu (active=%s, mirrors=%u)\n",
               d, role, [prodName UTF8String],
               CGDisplayPixelsWide(d), CGDisplayPixelsHigh(d),
               CGDisplayIsActive(d) ? "YES" : "NO",
               mirrorMaster);
    }

    NSArray *devs = [controller.displayManager devices];
    NSArray *conn = [controller.displayManager connectedDevices];
    printf("Sidecar Devices    : %lu\n", (unsigned long)devs.count);
    for (id d in devs) {
        printf("  - %s (%s)\n", [[d name] UTF8String], [[d description] UTF8String]);
    }
    printf("Sidecar Connected  : %lu\n", (unsigned long)conn.count);
    for (id d in conn) {
        printf("  * %s (%s)\n", [[d name] UTF8String], [[d description] UTF8String]);
    }
    return 0;
}

static int RunConnectNowMode(SidecarAutoController *controller) {
    for (int i = 0; i < 15; i++) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        if ([[controller.displayManager devices] count] > 0) break;
    }
    if ([controller isAlreadyConnected] && [controller findSidecarDisplayID] != 0) {
        LogMsg(@"Sidecar is already connected (CGDisplayID=%u).", [controller findSidecarDisplayID]);
        [controller configureDisplayTopology];
        return 0;
    }
    if ([controller countPhysicalDisplays] == 0 && [controller findAnchorDisplayIDInOnlineList] == 0) {
        LogMsg(@"WARNING: No physical or anchor display is online. Ensure the sidecar-autoconnect LaunchAgent daemon is running.");
    }
    id target = [controller selectTargetDeviceFrom:[controller.displayManager devices]];
    if (!target) {
        LogMsg(@"ERROR: No Sidecar-capable iPad found. Check Apple Account, Bluetooth, Wi-Fi, and USB trust.");
        return 1;
    }
    __block BOOL done = NO;
    __block NSError *connErr = nil;
    WakeDisplaySubsystem();
    LogMsg(@"Connecting to '%@'...", [target name]);
    [controller.displayManager connectToDevice:target completion:^(NSError *error) {
        connErr = error;
        done = YES;
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:15.0];
    while (!done && [[NSDate date] compare:deadline] == NSOrderedAscending) {
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    if (!done) {
        LogMsg(@"ERROR: Timed out waiting for Sidecar connection.");
        return 2;
    }
    if (connErr) {
        LogMsg(@"ERROR: Sidecar connection failed: %@", connErr.localizedDescription);
        return 1;
    }
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2.0]];
    CGDirectDisplayID scID = [controller findSidecarDisplayID];
    if (scID == 0) {
        LogMsg(@"ERROR: Sidecar connected briefly but display did not stay online.");
        return 3;
    }
    LogMsg(@"Successfully connected to '%@' (CGDisplayID=%u)!", [target name], scID);
    [controller configureDisplayTopology];
    return 0;
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);
        setvbuf(stderr, NULL, _IOLBF, 0);

        NSString *mode = @"daemon";
        NSString *deviceName = nil;
        BOOL forceMirror = NO;

        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg isEqualToString:@"--status"]) {
                mode = @"status";
            } else if ([arg isEqualToString:@"--connect-now"]) {
                mode = @"connect";
            } else if ([arg isEqualToString:@"--daemon"]) {
                mode = @"daemon";
            } else if ([arg isEqualToString:@"--mirror"]) {
                forceMirror = YES;
            } else if ([arg isEqualToString:@"--device"] && i + 1 < argc) {
                deviceName = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--help"] || [arg isEqualToString:@"-h"]) {
                printf("Usage: sidecar-autoconnect [--daemon | --status | --connect-now] [--device <iPadName>] [--mirror]\n");
                return 0;
            }
        }

        SidecarAutoController *controller = [[SidecarAutoController alloc] initWithDeviceName:deviceName
                                                                                  forceMirror:forceMirror];
        if (!controller) {
            return 1;
        }

        if ([mode isEqualToString:@"status"]) {
            return RunStatusMode(controller);
        }
        if ([mode isEqualToString:@"connect"]) {
            return RunConnectNowMode(controller);
        }

        LogMsg(@"Starting sidecar-autoconnect daemon (preferredDevice=%@, forceMirror=%@)...",
               deviceName ?: @"auto", forceMirror ? @"YES" : @"NO");

        // Ensure headless virtual display anchor is ready immediately if no external monitor is on
        [controller ensureHeadlessAnchorDisplay];

        // Register for display hotplug / power-off events
        CGDisplayRegisterReconfigurationCallback(DisplayReconfigCallback, (__bridge void *)controller);

        // Set up clean signal handling
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigTerm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTerm, ^{
            LogMsg(@"Received SIGTERM, exiting cleanly.");
            exit(0);
        });
        dispatch_resume(sigTerm);

        dispatch_source_t sigInt = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigInt, ^{
            LogMsg(@"Received SIGINT, exiting cleanly.");
            exit(0);
        });
        dispatch_resume(sigInt);

        // Set up IOKit USB notifications on main runloop
        IONotificationPortRef notifyPort = IONotificationPortCreate(kIOMainPortDefault);
        CFRunLoopAddSource(CFRunLoopGetMain(),
                           IONotificationPortGetRunLoopSource(notifyPort),
                           kCFRunLoopDefaultMode);

        io_iterator_t addedIter = 0;
        IOServiceAddMatchingNotification(notifyPort,
                                         kIOFirstMatchNotification,
                                         IOServiceMatching("IOUSBHostDevice"),
                                         USBDeviceAddedCallback,
                                         (__bridge void *)controller,
                                         &addedIter);
        BOOL attachedAtStartup = NO;
        io_service_t dev;
        while ((dev = IOIteratorNext(addedIter)) != 0) {
            if (IsIOEntryIPad(dev)) {
                attachedAtStartup = YES;
            }
            IOObjectRelease(dev);
        }

        io_iterator_t removedIter = 0;
        IOServiceAddMatchingNotification(notifyPort,
                                         kIOTerminatedNotification,
                                         IOServiceMatching("IOUSBHostDevice"),
                                         USBDeviceRemovedCallback,
                                         (__bridge void *)controller,
                                         &removedIter);
        while ((dev = IOIteratorNext(removedIter)) != 0) {
            IOObjectRelease(dev);
        }

        // Observe system wake from sleep
        [[[NSWorkspace sharedWorkspace] notificationCenter]
            addObserverForName:NSWorkspaceDidWakeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification * _Nonnull note) {
            (void)note;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [controller ensureHeadlessAnchorDisplay];
                if (IsAnyIPadConnectedViaUSB()) {
                    LogMsg(@"Wake event: Mac woke from sleep with iPad attached via USB.");
                    [controller startConnectRetryWithReason:@"system wake"
                                                maxAttempts:20
                                                   interval:3.0
                                               initialDelay:0.8];
                }
            });
        }];

        if (attachedAtStartup) {
            LogMsg(@"Startup check: iPad is already attached via USB.");
            [controller startConnectRetryWithReason:@"startup with iPad attached"
                                        maxAttempts:40
                                           interval:3.0
                                       initialDelay:1.5];
        } else {
            LogMsg(@"Startup check: No iPad currently on USB. Waiting for cable plug-in...");
        }

        [[NSRunLoop mainRunLoop] run];
        CGDisplayRemoveReconfigurationCallback(DisplayReconfigCallback, (__bridge void *)controller);
        IONotificationPortDestroy(notifyPort);
    }
    return 0;
}
