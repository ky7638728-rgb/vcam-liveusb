#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Public state and callbacks are on the main thread. Sign-in changes post
/// LMReceiverAccountChanged with this singleton as the notification object.
@interface LMReceiverAccount : NSObject
@property(class, nonatomic, readonly) LMReceiverAccount *shared;
@property(nonatomic, readonly, copy) NSString *accountID;
@property(nonatomic, readonly, copy) NSString *displayName;
@property(nonatomic, readonly) BOOL signedIn;

- (UIViewController *)accountScreen;
- (void)authorizeOutput:(void (^)(BOOL allowed, NSString *message))completion;
- (void)submitEvents:(NSArray<NSDictionary *> *)events
            deviceID:(NSString *)deviceID
           accountID:(NSString *)accountID
          completion:(void (^)(BOOL success, BOOL enabled))completion;
- (void)fetchUpdate:(void (^)(NSDictionary * _Nullable info, NSString *message))completion;
- (void)fetchPackageForBuild:(NSInteger)build
                  completion:(void (^)(NSData * _Nullable data, NSString *message))completion;
@end

NS_ASSUME_NONNULL_END
