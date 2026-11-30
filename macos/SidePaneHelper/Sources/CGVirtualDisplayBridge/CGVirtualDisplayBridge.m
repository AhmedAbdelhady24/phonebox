#import "CGVirtualDisplayBridge.h"
#import <objc/runtime.h>

// Runtime-compatible method declarations for CoreGraphics private CGVirtualDisplay classes.
// Because we instantiate them via NSClassFromString, no private symbols are linked at build time.
@protocol SPCGVirtualDisplayModeProto <NSObject>
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@protocol SPCGVirtualDisplaySettingsProto <NSObject>
@property (nonatomic, assign) unsigned int hiDPI;
@property (nonatomic, copy) NSArray *modes;
@end

@protocol SPCGVirtualDisplayDescriptorProto <NSObject>
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) unsigned int maxPixelsWide;
@property (nonatomic, assign) unsigned int maxPixelsHigh;
@property (nonatomic, assign) CGSize sizeInMillimeters;
@property (nonatomic, assign) unsigned int productID;
@property (nonatomic, assign) unsigned int vendorID;
@property (nonatomic, assign) unsigned int serialNum;
@property (nonatomic, assign) CGPoint redPrimary;
@property (nonatomic, assign) CGPoint greenPrimary;
@property (nonatomic, assign) CGPoint bluePrimary;
@property (nonatomic, assign) CGPoint whitePoint;
@property (nonatomic, copy) void (^terminationHandler)(id, id);
@end

@protocol SPCGVirtualDisplayProto <NSObject>
@property (nonatomic, readonly) CGDirectDisplayID displayID;
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@end

@implementation SPVirtualDisplayModeSpec

- (instancetype)initWithWidth:(NSUInteger)width
                       height:(NSUInteger)height
                  refreshRate:(double)refreshRate {
    self = [super init];
    if (self) {
        _width = width;
        _height = height;
        _refreshRate = refreshRate;
    }
    return self;
}

@end

@interface SPVirtualDisplayHandle ()
@property (nonatomic, strong, nullable) id<SPCGVirtualDisplayProto> virtualDisplay;
@property (nonatomic, strong) dispatch_queue_t eventQueue;
@property (nonatomic, assign, readwrite) CGDirectDisplayID displayID;
@end

@implementation SPVirtualDisplayHandle

+ (BOOL)isSupportedOnCurrentMacOS {
    return NSClassFromString(@"CGVirtualDisplay") != nil
        && NSClassFromString(@"CGVirtualDisplayDescriptor") != nil
        && NSClassFromString(@"CGVirtualDisplaySettings") != nil
        && NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (BOOL)isActive {
    return self.virtualDisplay != nil && self.displayID != kCGNullDirectDisplay;
}

- (nullable instancetype)initWithName:(NSString *)name
                             maxWidth:(NSUInteger)maxWidth
                            maxHeight:(NSUInteger)maxHeight
                        physicalWidth:(double)physicalWidthMM
                       physicalHeight:(double)physicalHeightMM
                                hiDPI:(BOOL)hiDPI
                                modes:(NSArray<SPVirtualDisplayModeSpec *> *)modes
                   terminationHandler:(nullable void (^)(void))terminationHandler
                                error:(NSError * _Nullable * _Nullable)error {
    self = [super init];
    if (!self) {
        return nil;
    }

    if (![SPVirtualDisplayHandle isSupportedOnCurrentMacOS]) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.sidepane.virtualdisplay"
                                         code:1001
                                     userInfo:@{NSLocalizedDescriptionKey: @"Private CGVirtualDisplay classes are unavailable on this macOS version."}];
        }
        return nil;
    }

    _eventQueue = dispatch_queue_create("com.sidepane.virtualdisplay.queue", DISPATCH_QUEUE_SERIAL);

    Class descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");

    id<SPCGVirtualDisplayDescriptorProto> descriptor = [[descClass alloc] init];
    descriptor.queue = _eventQueue;
    descriptor.name = name;
    descriptor.maxPixelsWide = (unsigned int)maxWidth;
    descriptor.maxPixelsHigh = (unsigned int)maxHeight;
    descriptor.sizeInMillimeters = CGSizeMake(physicalWidthMM, physicalHeightMM);
    descriptor.productID = 0x51DE;
    descriptor.vendorID = 0x51DE;
    descriptor.serialNum = 0x0001;
    // Standard sRGB / Rec.709 chromaticity coordinates
    descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
    descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
    descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);

    if (terminationHandler) {
        descriptor.terminationHandler = ^(id _unusedDisplay, id _unusedError) {
            terminationHandler();
        };
    }

    id<SPCGVirtualDisplayProto> display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.sidepane.virtualdisplay"
                                         code:1002
                                     userInfo:@{NSLocalizedDescriptionKey: @"CGVirtualDisplay failed to initialize."}];
        }
        return nil;
    }

    _virtualDisplay = display;
    _displayID = display.displayID;

    if (![self applyModes:modes hiDPI:hiDPI error:error]) {
        [self invalidate];
        return nil;
    }

    return self;
}

- (BOOL)applyModes:(NSArray<SPVirtualDisplayModeSpec *> *)modes
             hiDPI:(BOOL)hiDPI
             error:(NSError * _Nullable * _Nullable)error {
    if (!self.virtualDisplay) {
        if (error) {
            *error = [NSError errorWithDomain:@"com.sidepane.virtualdisplay"
                                         code:1003
                                     userInfo:@{NSLocalizedDescriptionKey: @"Virtual display is not active."}];
        }
        return NO;
    }

    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

    NSMutableArray *cgModes = [NSMutableArray arrayWithCapacity:modes.count];
    for (SPVirtualDisplayModeSpec *spec in modes) {
        id<SPCGVirtualDisplayModeProto> allocMode = (id<SPCGVirtualDisplayModeProto>)[modeClass alloc];
        id<SPCGVirtualDisplayModeProto> mode = [allocMode initWithWidth:(unsigned int)spec.width
                                                                 height:(unsigned int)spec.height
                                                            refreshRate:spec.refreshRate];
        if (mode) {
            [cgModes addObject:mode];
        }
    }

    id<SPCGVirtualDisplaySettingsProto> settings = [[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.modes = cgModes;

    BOOL ok = [self.virtualDisplay applySettings:settings];
    if (!ok && error) {
        *error = [NSError errorWithDomain:@"com.sidepane.virtualdisplay"
                                     code:1004
                                 userInfo:@{NSLocalizedDescriptionKey: @"CGVirtualDisplay applySettings returned NO."}];
    }
    return ok;
}

- (void)invalidate {
    self.virtualDisplay = nil;
    self.displayID = kCGNullDirectDisplay;
}

- (void)dealloc {
    [self invalidate];
}

@end
