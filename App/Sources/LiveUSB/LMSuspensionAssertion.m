#import "LMSuspensionAssertion.h"

#include <dlfcn.h>
#include <unistd.h>

// RunningBoardServices is not present in the public iOS SDK. These protocol
// declarations keep the class names out of the link-time symbol table; the classes
// are looked up with NSClassFromString after dlopen.
@protocol LMSuspensionTargetClass <NSObject>
+ (id)targetWithPid:(int)pid;
@end

@protocol LMSuspensionLegacyAttributeClass <NSObject>
+ (id)attributeWithReason:(NSUInteger)reason flags:(NSUInteger)flags;
@end

@protocol LMSuspensionAssertionObject <NSObject>
- (instancetype)initWithExplanation:(NSString *)explanation target:(id)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (void)invalidate;
@end

@implementation LMSuspensionAssertion {
    id<LMSuspensionAssertionObject> _assertion;
}

- (BOOL)isRunning {
    @synchronized(self) { return _assertion != nil; }
}

- (BOOL)start:(NSError **)error {
    @synchronized(self) {
        if (_assertion) return YES;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            // RBSAssertion is normally already loaded through UIKit/FrontBoard. The
            // explicit load keeps this path independent of that implementation detail.
            dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
                   RTLD_LAZY | RTLD_LOCAL);
        });
        Class assertionClass = NSClassFromString(@"RBSAssertion");
        Class targetClass = NSClassFromString(@"RBSTarget");
        Class attributeClass = NSClassFromString(@"RBSLegacyAttribute");
        if (!assertionClass || !targetClass || !attributeClass) {
            if (error) *error = [NSError errorWithDomain:@"LMSuspensionAssertion" code:1
                userInfo:@{NSLocalizedDescriptionKey:@"当前系统没有 RunningBoardServices 后台断言接口"}];
            return NO;
        }
        if (![(id)targetClass respondsToSelector:@selector(targetWithPid:)] ||
            ![(id)attributeClass respondsToSelector:@selector(attributeWithReason:flags:)] ||
            ![assertionClass instancesRespondToSelector:@selector(initWithExplanation:target:attributes:)] ||
            ![assertionClass instancesRespondToSelector:@selector(acquireWithError:)] ||
            ![assertionClass instancesRespondToSelector:@selector(invalidate)]) {
            if (error) *error = [NSError errorWithDomain:@"LMSuspensionAssertion" code:1
                userInfo:@{NSLocalizedDescriptionKey:@"当前系统的 RunningBoardServices 接口与预期不符"}];
            return NO;
        }

        // 10004 = FinishTaskUnbounded, 1 = PreventSuspend. This combination needs
        // com.apple.multitasking.unlimitedassertions in the app's code signature.
        id target = [(id<LMSuspensionTargetClass>)targetClass targetWithPid:(int)getpid()];
        id attribute = [(id<LMSuspensionLegacyAttributeClass>)attributeClass attributeWithReason:10004 flags:1];
        if (!target || !attribute) {
            if (error) *error = [NSError errorWithDomain:@"LMSuspensionAssertion" code:2
                userInfo:@{NSLocalizedDescriptionKey:@"无法创建 RunningBoard 后台断言参数"}];
            return NO;
        }

        id allocated = [assertionClass alloc];
        id<LMSuspensionAssertionObject> assertion =
            [(id<LMSuspensionAssertionObject>)allocated initWithExplanation:@"VCam LiveUSB keeps receiving"
                target:target attributes:@[attribute]];
        if (!assertion) {
            if (error) *error = [NSError errorWithDomain:@"LMSuspensionAssertion" code:3
                userInfo:@{NSLocalizedDescriptionKey:@"无法创建 RunningBoard 后台断言"}];
            return NO;
        }
        NSError *acquireError = nil;
        if (![assertion acquireWithError:&acquireError]) {
            if (error) {
                *error = acquireError ?: [NSError errorWithDomain:@"LMSuspensionAssertion" code:4
                    userInfo:@{NSLocalizedDescriptionKey:@"RunningBoard 拒绝后台断言（请确认应用已签入越狱 entitlement）"}];
            }
            return NO;
        }
        _assertion = assertion;
        return YES;
    }
}

- (void)stop {
    @synchronized(self) {
        [_assertion invalidate];
        _assertion = nil;
    }
}

- (void)dealloc {
    [_assertion invalidate];
}

@end
