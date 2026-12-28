#pragma once
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN
/// Input events and snapshots are delivered on the main thread.
@interface LMDiagnostics : NSObject
@property(class,nonatomic,readonly) LMDiagnostics *shared;
- (void)beginRoute:(NSString *)transport;
- (void)record:(NSString *)event code:(int)code snapshot:(NSDictionary *)snapshot;
- (void)refreshSnapshot:(NSDictionary *)snapshot;
- (void)stop;
- (UIViewController *)screen;
@end
NS_ASSUME_NONNULL_END
