#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Mode specification passed to CGVirtualDisplay.
@interface SPVirtualDisplayModeSpec : NSObject
@property (nonatomic, assign) NSUInteger width;
@property (nonatomic, assign) NSUInteger height;
@property (nonatomic, assign) double refreshRate;
- (instancetype)initWithWidth:(NSUInteger)width
                       height:(NSUInteger)height
                  refreshRate:(double)refreshRate;
@end

/// Runtime-loaded wrapper around macOS private CGVirtualDisplay APIs.
/// Uses NSClassFromString so linking never depends on private SDK headers
/// and fails gracefully if a future macOS release removes these classes.
@interface SPVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) BOOL isActive;

/// Returns YES if CoreGraphics exposes the private CGVirtualDisplay classes at runtime.
+ (BOOL)isSupportedOnCurrentMacOS;

/// Creates a new virtual display registered with WindowServer / System Settings > Displays.
- (nullable instancetype)initWithName:(NSString *)name
                             maxWidth:(NSUInteger)maxWidth
                            maxHeight:(NSUInteger)maxHeight
                        physicalWidth:(double)physicalWidthMM
                       physicalHeight:(double)physicalHeightMM
                                hiDPI:(BOOL)hiDPI
                                modes:(NSArray<SPVirtualDisplayModeSpec *> *)modes
                   terminationHandler:(nullable void (^)(void))terminationHandler
                                error:(NSError * _Nullable * _Nullable)error;

/// Reconfigures the active mode list (e.g., on phone rotation or refresh-rate change).
- (BOOL)applyModes:(NSArray<SPVirtualDisplayModeSpec *> *)modes
             hiDPI:(BOOL)hiDPI
             error:(NSError * _Nullable * _Nullable)error;

/// Destroys the virtual display and removes it from System Settings > Displays.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
