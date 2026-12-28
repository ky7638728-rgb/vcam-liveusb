#import "LMReceiverAccount.h"
#import "LMReceiverUpdate.h"
#import <QuartzCore/QuartzCore.h>
#import <math.h>

// Pair secrets and the Bearer session stay in memory. A browser only receives
// the exact one-time user confirmation URL issued by the account portal.
static NSString *const LMOrigin = @"https://123.57.93.78/livemaster";
static NSString *const LMAccountNotice = @"LMReceiverAccountChanged";
static const NSUInteger LMJSONLimit = 128 * 1024;
static const NSUInteger LMPackageLimit = 32 * 1024 * 1024;

static NSDictionary *LMMap(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
static NSString *LMString(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}
static BOOL LMBoolean(id value, BOOL expected) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() &&
        [value boolValue] == expected;
}
static BOOL LMNumber(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID() && isfinite([value doubleValue]);
}
static BOOL LMMatches(id value, NSString *pattern) {
    NSString *text = LMString(value);
    if (!text.length || text.length > 128) return NO;
    NSRange match = [text rangeOfString:pattern options:NSRegularExpressionSearch];
    return match.location == 0 && match.length == text.length;
}
static NSDate *LMDate(id value) {
    NSString *text = LMString(value);
    if (text.length < 20 || text.length > 40) return nil;
    NSISO8601DateFormatter *f = [NSISO8601DateFormatter new];
    f.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSDate *date = [f dateFromString:text];
    if (date) return date;
    f.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    return [f dateFromString:text];
}
static void LMMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

// Keep diagnostics local. Never display error.userInfo, request URLs, bodies or tokens.
static NSString *LMConnectionError(NSInteger status, NSError *error, NSString *rejected) {
    if (rejected.length) return status ? [NSString stringWithFormat:@"%@（HTTP %ld）",rejected,(long)status] : rejected;
    if (status == 429) return @"请求过于频繁，请稍后再试（HTTP 429）";
    if (status && status != 200) return [NSString stringWithFormat:@"官网暂时无法处理请求（HTTP %ld）",(long)status];
    if (!error) return status == 200 ? @"官网返回的数据不完整" : @"没有收到官网响应";
    if (![error.domain isEqualToString:NSURLErrorDomain]) return @"连接未完成，请检查手机网络";
    NSString *cause;
    switch (error.code) {
        case NSURLErrorNotConnectedToInternet:
        case NSURLErrorDataNotAllowed:
            cause = @"App 无法联网。请检查 Wi-Fi 和直播大师的无线数据权限"; break;
        case NSURLErrorTimedOut:
            cause = @"连接官网超时，请换个网络再试"; break;
        case NSURLErrorDNSLookupFailed:
        case NSURLErrorCannotFindHost:
        case NSURLErrorCannotConnectToHost:
            cause = @"无法连接官网，请确认当前网络可访问官网"; break;
        case NSURLErrorNetworkConnectionLost:
            cause = @"与官网的连接已中断"; break;
        case NSURLErrorSecureConnectionFailed:
        case NSURLErrorServerCertificateHasBadDate:
        case NSURLErrorServerCertificateNotYetValid:
        case NSURLErrorServerCertificateUntrusted:
        case NSURLErrorServerCertificateHasUnknownRoot:
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            cause = @"安全连接验证失败，请检查系统日期和网络。请勿忽略证书警告"; break;
        default: cause = @"连接官网失败";
    }
    return [NSString stringWithFormat:@"%@（%ld）",cause,(long)error.code];
}

typedef void (^LMResponse)(NSInteger status, NSDictionary *json, NSData *package,
                           NSString *problem, BOOL confirmedUnsent);
typedef void (^LMSignedResult)(NSDictionary *json, NSData *package, NSString *message);
@interface LMAccountTransfer : NSObject
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic, strong) NSMutableData *bytes;
@property(nonatomic, copy) LMResponse completion;
@property(nonatomic) NSUInteger limit;
@property(nonatomic) NSInteger status;
@property(nonatomic) BOOL binary;
@property(nonatomic) BOOL authenticated;
@property(nonatomic, copy) NSString *rejected;
@property(nonatomic) BOOL checkedMetrics, startedSending;
@end
@implementation LMAccountTransfer
@end

// One immutable session identity per completed pairing, even for re-login
// to the same account. Never treat a previous authorization as an admission.
@interface LMAccountIdentity : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, strong) NSDate *expiration;
@end
@implementation LMAccountIdentity
@end

@interface LMReceiverAccount () <NSURLSessionDataDelegate>
@property(nonatomic, strong) NSURLSession *network;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *,LMAccountTransfer *> *transfers;
@property(nonatomic, strong) LMAccountIdentity *identity;
@property(nonatomic, strong) NSTimer *expiry;
@property(nonatomic) NSUInteger generation;
@property(nonatomic) BOOL pairing;
@property(nonatomic, strong) NSDate *startUncertainUntil;
@property(nonatomic, copy) NSString *startFailure;
- (void)request:(NSString *)path body:(NSDictionary *)body token:(NSString *)token
         binary:(BOOL)binary completion:(LMResponse)completion;
- (void)replaceIdentity:(LMAccountIdentity *)identity;
- (void)revoke:(NSString *)token completion:(void (^)(BOOL))completion;
- (void)expireIfNeeded;
@end

@interface LMAccountSheet : UIViewController <UIAdaptivePresentationControllerDelegate>
@end

@implementation LMReceiverAccount
+ (LMReceiverAccount *)shared {
    static LMReceiverAccount *account;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ account = [LMReceiverAccount new]; });
    return account;
}
- (instancetype)init {
    self = [super init];
    if (self) {
        _transfers = [NSMutableDictionary new];
        NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        c.HTTPShouldSetCookies = NO;
        c.HTTPCookieAcceptPolicy = NSHTTPCookieAcceptPolicyNever;
        c.HTTPCookieStorage = nil;
        c.URLCredentialStorage = nil;
        c.URLCache = nil;
        c.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        c.timeoutIntervalForResource = 120;
        _network = [NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:NSOperationQueue.mainQueue];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(checkForeground:)
            name:UIApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}
- (void)checkForeground:(NSNotification *)note { [self expireIfNeeded]; }
- (void)expireIfNeeded {
    if (_identity && _identity.expiration.timeIntervalSinceNow <= 0) [self replaceIdentity:nil];
}
- (NSString *)accountID { return self.signedIn ? _identity.identifier : @""; }
- (NSString *)displayName { return self.signedIn ? _identity.name : @""; }
- (BOOL)signedIn { return _identity && _identity.expiration.timeIntervalSinceNow > 0; }
- (void)replaceIdentity:(LMAccountIdentity *)next {
    if (_identity == next) return;
    _generation++;
    [_expiry invalidate];
    _expiry = nil;
    for (LMAccountTransfer *entry in _transfers.allValues)
        if (entry.authenticated) [entry.task cancel];
    _identity = next;
    if (next) {
        _expiry = [[NSTimer alloc] initWithFireDate:next.expiration interval:0 repeats:NO block:^(NSTimer *t) {
            [self expireIfNeeded];
        }];
        [NSRunLoop.mainRunLoop addTimer:_expiry forMode:NSRunLoopCommonModes];
    }
    [NSNotificationCenter.defaultCenter postNotificationName:LMAccountNotice object:self];
}
- (UIViewController *)accountScreen {
    [self expireIfNeeded];
    LMAccountSheet *sheet = [LMAccountSheet new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:sheet];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.sheetPresentationController.prefersGrabberVisible = YES;
    nav.presentationController.delegate = sheet;
    return nav;
}

#pragma mark - Bounded, cookie-free HTTPS transport

- (void)request:(NSString *)path body:(NSDictionary *)body token:(NSString *)token
         binary:(BOOL)binary completion:(LMResponse)completion {
    NSURL *url = [NSURL URLWithString:[LMOrigin stringByAppendingString:path]];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:binary ? 45 : 15];
    r.HTTPShouldHandleCookies = NO;
    r.HTTPMethod = body ? @"POST" : @"GET";
    [r setValue:(binary ? @"*/*" : @"application/json") forHTTPHeaderField:@"Accept"];
    [r setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
    if (body) {
        if (![NSJSONSerialization isValidJSONObject:body]) { completion(0,nil,nil,@"请求数据无效",YES); return; }
        NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        if (!payload || payload.length > LMJSONLimit) { completion(0,nil,nil,@"请求数据无效",YES); return; }
        [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        r.HTTPBody = payload;
    }
    if (token.length) [r setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    LMAccountTransfer *entry = [LMAccountTransfer new];
    entry.task = [_network dataTaskWithRequest:r];
    entry.binary = binary;
    entry.limit = binary ? LMPackageLimit : LMJSONLimit;
    entry.authenticated = token.length && [_identity.token isEqualToString:token];
    entry.completion = completion;
    entry.bytes = [NSMutableData data];
    _transfers[@(entry.task.taskIdentifier)] = entry;
    [entry.task resume];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    LMAccountTransfer *entry = _transfers[@(task.taskIdentifier)];
    entry.status = response.statusCode;
    entry.rejected = @"官网请求被重定向，已停止连接";
    completionHandler(nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
    completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    LMAccountTransfer *entry = _transfers[@(task.taskIdentifier)];
    if (!entry || entry.rejected || ![response isKindOfClass:NSHTTPURLResponse.class] ||
        ![response.URL isEqual:task.originalRequest.URL]) {
        if (!entry.rejected) entry.rejected = @"官网响应地址不匹配";
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    entry.status = ((NSHTTPURLResponse *)response).statusCode;
    if (entry.status != 200) entry.limit = LMJSONLimit;
    NSString *mime = response.MIMEType.lowercaseString;
    BOOL validType = entry.binary && entry.status == 200 ?
        (mime.length && ![mime hasPrefix:@"text/"] && ![mime isEqualToString:@"application/json"]) :
        [mime isEqualToString:@"application/json"];
    if (!validType || (entry.status >= 300 && entry.status < 400) ||
        response.expectedContentLength > (int64_t)entry.limit) {
        entry.rejected = !validType ? @"官网响应格式不符" : @"官网响应未通过校验";
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    LMAccountTransfer *entry = _transfers[@(task.taskIdentifier)];
    if (!entry || data.length > entry.limit - entry.bytes.length) { entry.rejected = @"官网响应过大"; [task cancel]; return; }
    [entry.bytes appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
    LMAccountTransfer *entry = _transfers[@(task.taskIdentifier)];
    entry.checkedMetrics = metrics.transactionMetrics.count > 0;
    for (NSURLSessionTaskTransactionMetrics *m in metrics.transactionMetrics) {
        if (m.requestStartDate || m.countOfRequestBodyBytesSent != 0 || m.countOfRequestHeaderBytesSent != 0)
            entry.startedSending = YES;
    }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSNumber *key = @(task.taskIdentifier);
    LMAccountTransfer *entry = _transfers[key];
    if (!entry) return;
    [_transfers removeObjectForKey:key];
    NSDictionary *json = nil;
    NSData *package = nil;
    if (!error && !entry.rejected && entry.bytes.length) {
        if (entry.binary && entry.status == 200) package = entry.bytes;
        else json = LMMap([NSJSONSerialization JSONObjectWithData:entry.bytes options:0 error:nil]);
    }
    BOOL unsent = !entry.status && error && !entry.rejected && entry.checkedMetrics &&
        !entry.startedSending && task.countOfBytesSent == 0;
    NSString *issue = (entry.status == 200 && (json || package)) ? nil :
        LMConnectionError(entry.status,error,entry.rejected);
    entry.completion(entry.status,json,package,issue,unsent);
}
- (void)revoke:(NSString *)token completion:(void (^)(BOOL))completion {
    if (!LMMatches(token,@"[A-Za-z0-9_-]{43}")) { if (completion) completion(NO); return; }
    [self request:@"/v1/auth/logout" body:@{} token:token binary:NO
        completion:^(NSInteger status, NSDictionary *reply, NSData *package, NSString *problem, BOOL unsent) {
        if (completion) completion(status == 200 && LMBoolean(reply[@"ok"],YES));
    }];
}

- (void)authenticated:(NSString *)path body:(NSDictionary *)body binary:(BOOL)binary
           completion:(LMSignedResult)completion {
    [self expireIfNeeded];
    LMAccountIdentity *owner = _identity;
    if (!owner) { completion(nil,nil,@"请先登录直播大师账号"); return; }
    [self request:path body:body token:owner.token binary:binary
        completion:^(NSInteger status, NSDictionary *reply, NSData *package, NSString *problem, BOOL unsent) {
        [self expireIfNeeded];
        if (self.identity != owner) { completion(nil,nil,@"账号已变化，请重新操作"); return; }
        NSString *code = LMString(LMMap(reply[@"error"])[@"code"] ?: reply[@"code"]);
        if (status == 401 || (status == 403 && ([code isEqualToString:@"UNAUTHENTICATED"] || [code isEqualToString:@"SESSION_REVOKED"]))) {
            [self replaceIdentity:nil];
            completion(nil,nil,@"登录已失效，请重新登录");
            return;
        }
        if (status == 200 && (binary ? package != nil : reply != nil)) {
            completion(reply,package,@"");
            return;
        }
        NSString *message = problem ?: @"暂时无法连接官网，请检查网络后重试";
        if (status == 403) message = [code isEqualToString:@"MEMBERSHIP_REQUIRED"] ?
            @"设备输出需要有效会员，请到会员中心查看" : @"当前账号没有使用权限";
        else if (status == 429) message = @"操作频繁，请稍后重试";
        else if (status == 404) message = @"官网暂未提供此服务";
        completion(nil,nil,message);
    }];
}

- (void)authorizeOutput:(void (^)(BOOL,NSString *))completion {
    LMMain(^{
        [self authenticated:@"/v1/account/helper/authorize" body:@{@"feature":@"helper-output"} binary:NO
            completion:^(NSDictionary *json, NSData *package, NSString *message) {
            NSDate *checked = LMDate(json[@"checkedAt"]);
            BOOL ok = LMBoolean(json[@"allowed"],YES) && [LMString(json[@"feature"]) isEqualToString:@"helper-output"] &&
                checked && fabs(checked.timeIntervalSinceNow) <= 60;
            completion(ok,ok ? @"" : (message.length ? message : @"会员核验回执无效，请检查系统时间后重试"));
        }];
    });
}

- (void)submitEvents:(NSArray<NSDictionary *> *)events deviceID:(NSString *)deviceID
           accountID:(NSString *)accountID completion:(void (^)(BOOL,BOOL))completion {
    NSString *owner = [accountID copy];
    NSString *device = [deviceID copy];
    NSArray *batch = [events copy];
    LMMain(^{
        if (!self.signedIn || ![self.accountID isEqualToString:owner] ||
            ![batch isKindOfClass:NSArray.class] || batch.count < 1 || batch.count > 16 ||
            ![[NSUUID alloc] initWithUUIDString:LMString(device)]) { completion(NO,NO); return; }
        for (id event in batch) if (!LMMap(event)) { completion(NO,NO); return; }
        [self authenticated:@"/v1/account/receiver/diagnostics"
            body:@{@"deviceId":device,@"events":batch} binary:NO
            completion:^(NSDictionary *reply, NSData *package, NSString *message) {
            NSNumber *count = reply[@"accepted"];
            BOOL enabled = LMBoolean(reply[@"enabled"],YES);
            BOOL valid = [owner isEqualToString:self.accountID] && LMBoolean(reply[@"ok"],YES) &&
                (enabled || LMBoolean(reply[@"enabled"],NO)) && LMNumber(count) &&
                count.doubleValue >= 0 && count.doubleValue <= (enabled ? batch.count : 0) &&
                count.doubleValue == count.integerValue;
            completion(valid,valid && enabled);
        }];
    });
}
- (void)fetchUpdate:(void (^)(NSDictionary *,NSString *))completion {
    LMMain(^{
        [self authenticated:@"/v1/account/receiver/update" body:nil binary:NO
            completion:^(NSDictionary *reply, NSData *package, NSString *message) {
            completion(reply,message);
        }];
    });
}
- (void)fetchPackageForBuild:(NSInteger)build completion:(void (^)(NSData *,NSString *))completion {
    LMMain(^{
        if (build < 1) { completion(nil,@"无效的更新版本"); return; }
        NSString *path = [NSString stringWithFormat:@"/v1/account/receiver/package?build=%ld",(long)build];
        [self authenticated:path body:nil binary:YES
            completion:^(NSDictionary *reply, NSData *package, NSString *message) {
            completion(package,message);
        }];
    });
}
@end

#pragma mark - Foreground website pairing and account sheet

static UIColor *LMInk(unsigned rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 255) / 255.0
                          green:((rgb >> 8) & 255) / 255.0
                           blue:(rgb & 255) / 255.0 alpha:1];
}
static UILabel *LMText(NSString *text, CGFloat size, UIFontWeight weight, unsigned color) {
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textColor = LMInk(color);
    label.text = text;
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    return label;
}
static UIStackView *LMCard(NSArray<UIView *> *items) {
    UIStackView *card = [[UIStackView alloc] initWithArrangedSubviews:items];
    card.axis = UILayoutConstraintAxisVertical;
    card.spacing = 10;
    card.backgroundColor = LMInk(0x0D2330);
    card.layer.cornerRadius = 18;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1;
    card.layer.borderColor = LMInk(0x2C5062).CGColor;
    card.layoutMarginsRelativeArrangement = YES;
    card.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(19,18,19,18);
    return card;
}

@interface LMAccountMark : UIView
@end
@implementation LMAccountMark
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextTranslateCTM(ctx,CGRectGetMidX(self.bounds),CGRectGetMidY(self.bounds));
    CGContextRotateCTM(ctx,-0.50);
    UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-26,-13,52,26)];
    [ring appendPath:[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-19,-8.5,38,17)]];
    ring.usesEvenOddFillRule = YES;
    [UIColor.whiteColor setFill];
    [ring fill];
}
@end

@interface LMAccountBackdrop : UIView
@end
@implementation LMAccountBackdrop
+ (Class)layerClass { return CAGradientLayer.class; }
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        CAGradientLayer *g = (CAGradientLayer *)self.layer;
        g.colors = @[(__bridge id)LMInk(0x0D5753).CGColor,(__bridge id)LMInk(0x073139).CGColor,
                     (__bridge id)LMInk(0x071D27).CGColor];
        g.startPoint = CGPointMake(0.7,0);
        g.endPoint = CGPointMake(0.4,0.85);
        for (int i = 0; i < 2; i++) {
            CALayer *arc = [CALayer layer];
            arc.backgroundColor = [LMInk(0x059A91) colorWithAlphaComponent:0.09].CGColor;
            arc.borderColor = [LMInk(0x56FFE9) colorWithAlphaComponent:0.12].CGColor;
            arc.borderWidth = 1;
            arc.cornerRadius = 145;
            [g addSublayer:arc];
        }
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.layer.sublayers[0].frame = CGRectMake(w-167,h-117,290,290);
    self.layer.sublayers[1].frame = CGRectMake(w-82,h-121,290,290);
}
@end

@implementation LMAccountSheet {
    LMReceiverAccount *_client;
    UILabel *_name, *_binding, *_output, *_detail, *_notice;
    UIButton *_action, *_secondary, *_manage, *_exit, *_settings;
    NSString *_deviceCode;
    NSURL *_confirmationURL;
    NSDate *_pairExpires;
    NSTimer *_timer, *_pairDeadline, *_cooldown;
    NSTimeInterval _interval, _nextPoll;
    NSUInteger _ticket, _refresh;
    BOOL _ownsPair, _polling, _checking, _closed, _leftForCenter;
}

- (UIButton *)button:(NSString *)label symbol:(NSString *)symbol action:(SEL)action primary:(BOOL)primary {
    UIButtonConfiguration *c = UIButtonConfiguration.filledButtonConfiguration;
    c.title = label;
    c.image = symbol ? [UIImage systemImageNamed:symbol] : nil;
    c.imagePadding = 9;
    c.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    c.baseForegroundColor = LMInk(primary ? 0x0B2024 : 0xECF5FA);
    c.baseBackgroundColor = LMInk(primary ? 0x70F1DD : 0x0D2330);
    UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:48].active = YES;
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    _client = LMReceiverAccount.shared;
    self.title = @"账户与更新";
    self.view.backgroundColor = LMInk(0x05111D);
    UIBarButtonItem *back = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"chevron.left"]
        style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    back.accessibilityLabel = @"关闭";
    self.navigationItem.leftBarButtonItem = back;
    self.navigationController.navigationBar.tintColor = LMInk(0x6CEEDB);
    UINavigationBarAppearance *bar = [UINavigationBarAppearance new];
    [bar configureWithOpaqueBackground];
    bar.backgroundColor = self.view.backgroundColor;
    bar.shadowColor = UIColor.clearColor;
    bar.titleTextAttributes = @{NSForegroundColorAttributeName:UIColor.whiteColor};
    self.navigationItem.standardAppearance = bar;
    self.navigationItem.scrollEdgeAppearance = bar;

    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];
    LMAccountMark *mark = [LMAccountMark new];
    mark.backgroundColor = UIColor.clearColor;
    [mark.widthAnchor constraintEqualToConstant:54].active = YES;
    [mark.heightAnchor constraintEqualToConstant:44].active = YES;
    UIView *line = [UIView new];
    line.backgroundColor = LMInk(0x83A7AF);
    [line.widthAnchor constraintEqualToConstant:1].active = YES;
    [line.heightAnchor constraintEqualToConstant:32].active = YES;
    _name = LMText(@"",21,UIFontWeightSemibold,0xFFFFFF);
    _name.numberOfLines = 2;
    _name.lineBreakMode = NSLineBreakByTruncatingTail;
    _binding = LMText(@"",14,UIFontWeightRegular,0xC3DFE4);
    UIStackView *user = [[UIStackView alloc] initWithArrangedSubviews:@[_name,_binding]];
    user.axis = UILayoutConstraintAxisVertical;
    user.spacing = 3;
    UIImageView *crown = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"crown.fill"]];
    crown.tintColor = LMInk(0xFFD568);
    crown.contentMode = UIViewContentModeScaleAspectFit;
    [crown.widthAnchor constraintEqualToConstant:33].active = YES;
    [crown.heightAnchor constraintEqualToConstant:30].active = YES;
    UIStackView *profile = [[UIStackView alloc] initWithArrangedSubviews:@[mark,line,user,crown]];
    profile.spacing = 12;
    profile.alignment = UIStackViewAlignmentCenter;

    _action = [self button:@"登录直播大师" symbol:nil action:@selector(login) primary:YES];
    _secondary = [self button:@"重新打开官网" symbol:@"safari" action:@selector(openConfirmation) primary:NO];
    _settings = [self button:@"打开 App 设置" symbol:@"gearshape" action:@selector(openNetworkSettings) primary:NO];
    _notice = LMText(@"",14,UIFontWeightRegular,0xFFE2AF);
    _output = LMText(@"",15,UIFontWeightMedium,0xF1F9FB);
    _output.textAlignment = NSTextAlignmentCenter;
    _detail = LMText(@"",14,UIFontWeightRegular,0xBDD4DC);
    _detail.textAlignment = NSTextAlignmentCenter;
    UIStackView *general = LMCard(@[profile,_output,_detail,_notice,_action,_secondary,_settings]);
    [general setCustomSpacing:22 afterView:profile];
    general.backgroundColor = UIColor.clearColor;
    general.layer.borderColor = LMInk(0x165752).CGColor;
    general.clipsToBounds = YES;
    LMAccountBackdrop *backdrop = [LMAccountBackdrop new];
    backdrop.translatesAutoresizingMaskIntoConstraints = NO;
    backdrop.userInteractionEnabled = NO;
    [general insertSubview:backdrop atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [backdrop.topAnchor constraintEqualToAnchor:general.topAnchor],
        [backdrop.bottomAnchor constraintEqualToAnchor:general.bottomAnchor],
        [backdrop.leadingAnchor constraintEqualToAnchor:general.leadingAnchor],
        [backdrop.trailingAnchor constraintEqualToAnchor:general.trailingAnchor]
    ]];

    _manage = [self button:@"管理会员" symbol:@"person" action:@selector(manage) primary:NO];
    _manage.accessibilityHint = @"前往官网管理会员或续费";
    _manage.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    _manage.layer.cornerRadius = 13;
    _manage.layer.borderWidth = 1;
    _manage.layer.borderColor = LMInk(0x2C5062).CGColor;
    _manage.clipsToBounds = YES;
    UIImageView *next = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
    next.tintColor = UIColor.whiteColor;
    next.translatesAutoresizingMaskIntoConstraints = NO;
    [_manage addSubview:next];
    [next.centerYAnchor constraintEqualToAnchor:_manage.centerYAnchor].active = YES;
    [next.trailingAnchor constraintEqualToAnchor:_manage.trailingAnchor constant:-16].active = YES;

    NSString *version = LMString([NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.down.to.line"]];
    icon.tintColor = LMInk(0x70F1DD);
    icon.contentMode = UIViewContentModeScaleAspectFit;
    [icon.widthAnchor constraintEqualToConstant:22].active = YES;
    UILabel *number = LMText(version.length ? version : @"未标明",17,UIFontWeightSemibold,0xF8FAFD);
    number.textAlignment = NSTextAlignmentRight;
    UIStackView *versionLine = [[UIStackView alloc] initWithArrangedSubviews:@[icon,
        LMText(@"当前版本",17,UIFontWeightMedium,0xFFFFFF),number]];
    versionLine.spacing = 12;
    versionLine.alignment = UIStackViewAlignmentCenter;
    UIView *divider = [UIView new];
    divider.backgroundColor = LMInk(0x294651);
    [divider.heightAnchor constraintEqualToConstant:1].active = YES;
    UIButton *check = [self button:@"检查更新" symbol:@"arrow.triangle.2.circlepath"
                            action:@selector(checkUpdate) primary:YES];
    UILabel *help = LMText(@"登录后可检查更新。下载与安装由你确认。",13,UIFontWeightRegular,0xC1D2DE);
    help.textAlignment = NSTextAlignmentCenter;
    UIStackView *update = LMCard(@[versionLine,divider,check,help]);
    update.spacing = 13;
    _exit = [self button:@"退出此账号" symbol:@"rectangle.portrait.and.arrow.right"
                   action:@selector(logout) primary:NO];
    UILabel *privacy = LMText(@"登录信息只保留在本次应用会话中，重启应用后需要重新登录。",13,UIFontWeightRegular,0x8DA2B4);
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[general,
        LMText(@"会员服务",18,UIFontWeightSemibold,0xF8FAFD),_manage,
        LMText(@"软件更新",18,UIFontWeightSemibold,0xF8FAFD),update,_exit,privacy]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 12;
    [content setCustomSpacing:21 afterView:general];
    [content setCustomSpacing:21 afterView:_manage];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:content];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide, *area = scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:area.leadingAnchor constant:16],
        [content.trailingAnchor constraintEqualToAnchor:area.trailingAnchor constant:-16],
        [content.topAnchor constraintEqualToAnchor:area.topAnchor constant:12],
        [content.bottomAnchor constraintEqualToAnchor:area.bottomAnchor constant:-24],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-32]
    ]];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(identityChanged:) name:LMAccountNotice object:_client];
    [center addObserver:self selector:@selector(foreground:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(background:) name:UIApplicationWillResignActiveNotification object:nil];
    [self renderAccount];
}
- (void)checkUpdate {
    if (_closed || _ownsPair) return;
    if (!_client.signedIn) { [self notice:@"请先登录，再检查软件更新"]; return; }
    [LMReceiverUpdate checkFrom:self];
}
- (void)identityChanged:(NSNotification *)note {
    if (!_closed) [self renderAccount];
}
- (void)renderAccount {
    _refresh++;
    _checking = NO;
    _notice.text = @"";
    _notice.hidden = YES;
    _name.text = _client.signedIn ? _client.displayName : @"直播大师";
    _binding.text = _client.signedIn ? @"官网账号已绑定" : @"设备输出会员";
    _exit.hidden = !_client.signedIn;
    _settings.hidden = YES;
    _secondary.hidden = YES;
    _action.enabled = YES;
    _secondary.enabled = YES;
    _detail.hidden = !_client.signedIn;
    _output.textColor = LMInk(0x7CE5D5);
    if (_client.signedIn) {
        [self refreshAccess];
    } else {
        _output.text = @"登录后核验会员权益";
        _output.textColor = UIColor.whiteColor;
        _detail.text = @"";
        [self updateWait];
    }
}
- (void)updateAction:(NSString *)title symbol:(NSString *)name {
    UIButtonConfiguration *c = _action.configuration;
    c.attributedTitle = [[NSAttributedString alloc] initWithString:title attributes:@{NSFontAttributeName:[UIFont boldSystemFontOfSize:17]}];
    c.image = name ? [UIImage systemImageNamed:name] : nil;
    _action.configuration = c;
}
- (void)notice:(NSString *)text {
    _notice.hidden = !text.length;
    _notice.text = text;
}
- (void)refreshAccess {
    if (_closed || _checking || !_client.signedIn) return;
    NSUInteger refresh = ++_refresh;
    _checking = YES;
    _action.enabled = NO;
    [self updateAction:@"正在核验会员权益" symbol:@"clock"];
    _output.text = @"正在核验";
    _detail.text = @"正在向官网查询当前账号的设备输出权限。";
    __weak typeof(self) weak = self;
    [_client authorizeOutput:^(BOOL allowed, NSString *message) {
        LMAccountSheet *page = weak;
        if (!page || page->_closed || refresh != page->_refresh || !page->_client.signedIn) return;
        page->_checking = NO;
        page->_action.enabled = YES;
        [page updateAction:@"刷新会员权益" symbol:@"arrow.clockwise"];
        page->_output.textColor = LMInk(allowed ? 0x7CE5D5 : 0xF4BF7A);
        page->_output.text = allowed ? @"设备输出可用" : ([message containsString:@"有效会员"] ? @"设备输出需要会员" : @"未能确认会员权益");
        page->_detail.text = allowed ? @"每次开始接收时会重新核验。当前传输不受刷新影响。" : message;
    }];
}
- (void)manage {
    if (_ownsPair || _closed) return;
    _leftForCenter = YES;
    __weak typeof(self) weak = self;
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:[LMOrigin stringByAppendingString:@"/account/"]]
        options:@{} completionHandler:^(BOOL ok) {
        LMAccountSheet *page = weak;
        if (page && !ok) { page->_leftForCenter = NO; [page notice:@"无法打开会员中心，请检查浏览器设置"]; }
    }];
}
- (void)logout {
    if (!_client.signedIn) return;
    NSUInteger generation = _client.generation;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"退出当前账号？"
        message:@"本机下次开始接收时需要重新登录。正在接收的音画将继续。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weak = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"退出" style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
        LMAccountSheet *page = weak;
        if (!page || page->_closed || generation != page->_client.generation) return;
        NSString *token = page->_client.identity.token;
        [page->_client replaceIdentity:nil];
        NSUInteger after = page->_client.generation;
        [page->_client revoke:token completion:^(BOOL revoked) {
            LMAccountSheet *p = weak;
            if (p && !revoked && !p->_closed && !p->_ownsPair && p->_client.generation == after)
                [p notice:@"本机已退出，官网会话撤销尚未确认"];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - One pending browser confirmation per app

- (BOOL)current:(NSUInteger)ticket {
    return !_closed && _ownsPair && _ticket == ticket && _client.generation == ticket && !_client.signedIn;
}
- (void)clearPair {
    if (!_ownsPair) return;
    [_timer invalidate];
    _timer = nil;
    _ownsPair = NO;
    [_pairDeadline invalidate];
    _pairDeadline = nil;
    _client.pairing = NO;
    _deviceCode = nil;
    _confirmationURL = nil;
    _pairExpires = nil;
    _polling = NO;
    _manage.enabled = YES;
}
- (void)endPair:(NSString *)message {
    [self clearPair];
    [self renderAccount];
    [self notice:message];
}
- (void)openNetworkSettings {
    if (_closed || _ownsPair) return;
    [UIApplication.sharedApplication openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString]
        options:@{} completionHandler:nil];
}
- (void)updateWait {
    [_cooldown invalidate];
    _cooldown = nil;
    if (_closed || _ownsPair || _client.signedIn) return;
    NSTimeInterval left = _client.startUncertainUntil.timeIntervalSinceNow;
    if (left <= 0) {
        _action.enabled = YES;
        [self updateAction:@"登录直播大师" symbol:nil];
        if (_client.startUncertainUntil) {
            _client.startUncertainUntil = nil;
            _client.startFailure = nil;
            [self notice:@"等待已结束，可重新申请登录。"];
        }
        return;
    }
    _action.enabled = NO;
    [self notice:_client.startFailure ?: @"登录申请尚未确认，等待本次申请过期。"];
    NSInteger seconds = (NSInteger)ceil(left);
    [self updateAction:[NSString stringWithFormat:@"%ld:%02ld 后可重新登录",(long)(seconds/60),(long)(seconds%60)] symbol:@"clock"];
    __weak typeof(self) weak = self;
    _cooldown = [NSTimer scheduledTimerWithTimeInterval:MIN(1.0,left) repeats:NO block:^(NSTimer *timer) {
        [weak updateWait];
    }];
}
- (void)login {
    if (_closed) return;
    if (_ownsPair) {
        [self endPair:_client.startUncertainUntil ? @"已停止等待。官网仍可能收到刚才的申请，请勿重复提交。" : @"已取消本次登录"];
        return;
    }
    [_client expireIfNeeded];
    if (_client.signedIn) { [self refreshAccess]; return; }
    if (_client.pairing) { [self notice:@"另一处登录正在等待确认"]; return; }
    if (_client.startUncertainUntil.timeIntervalSinceNow > 0) {
        [self updateWait]; return;
    }
    _client.pairing = YES;
    _ownsPair = YES;
    _client.generation += 1;
    _ticket = _client.generation;
    NSUInteger ticket = _ticket;
    _manage.enabled = NO;
    _settings.hidden = YES;
    _binding.text = @"正在检查官网连接";
    [self notice:@""];
    [self updateAction:@"取消登录" symbol:@"xmark"];
    __weak typeof(self) weak = self;
    // A read-only check distinguishes an unreachable account service from an
    // ambiguous write. No retry, request logging, or alternate login endpoint.
    [_client request:@"/v1/account/bootstrap" body:nil token:nil binary:NO
        completion:^(NSInteger status, NSDictionary *reply, NSData *package, NSString *problem, BOOL unsent) {
        LMAccountSheet *page = weak;
        if (![page current:ticket]) return;
        if (status != 200 || !LMBoolean(reply[@"enabled"],YES) ||
            ![LMString(reply[@"portalUrl"]) isEqualToString:[LMOrigin stringByAppendingString:@"/account/"]]) {
            NSString *reason = problem ?: @"官网账户服务配置不匹配";
            [page endPair:[reason stringByAppendingString:@"。尚未提交登录申请，可在检查网络后重试。"]];
            page->_settings.hidden = status != 0;
            return;
        }
        if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
            [page endPair:@"已暂停，尚未提交登录申请。请在此页面重新点登录。"];
            return;
        }
        [page createPair:ticket];
    }];
}
- (void)createPair:(NSUInteger)ticket {
    if (![self current:ticket]) return;
    _binding.text = @"正在申请登录";
    __weak typeof(self) weak = self;
    LMReceiverAccount *client = _client;
    // A late reply after cancelling must not take ownership of a new sheet.
    client.startUncertainUntil = [NSDate dateWithTimeIntervalSinceNow:300];
    client.startFailure = @"登录申请已发出，正在等待官网确认。";
    [client request:@"/v1/account/pair/start" body:@{} token:nil binary:NO
        completion:^(NSInteger status, NSDictionary *reply, NSData *package, NSString *problem, BOOL unsent) {
        if (client.generation != ticket) return;
        BOOL uncertain = !unsent && (status == 0 || status >= 500 || (status == 200 && !reply));
        if (uncertain) {
            client.startFailure = [(problem ?: @"官网未确认本次申请") stringByAppendingString:@"。为避免重复申请，请等倒计时结束。"];
            client.startUncertainUntil = [NSDate dateWithTimeIntervalSinceNow:300];
        } else {
            client.startUncertainUntil = nil;
            client.startFailure = nil;
        }
        LMAccountSheet *page = weak;
        if (![page current:ticket]) return;
        NSString *user = LMString(reply[@"userCode"]);
        NSString *expected = [LMOrigin stringByAppendingFormat:@"/account/?pair=%@",user];
        NSDate *expires = LMDate(reply[@"expiresAt"]);
        NSNumber *interval = reply[@"interval"];
        if (status != 200 || !LMMatches(reply[@"deviceCode"],@"[A-Za-z0-9_-]{43}") ||
            !LMMatches(user,@"[0-9A-F]{10}") || ![LMString(reply[@"verificationUri"]) isEqualToString:expected] ||
            expires.timeIntervalSinceNow <= 0 || expires.timeIntervalSinceNow > 900 ||
            !LMNumber(interval) || interval.doubleValue < 1 || interval.doubleValue > 60) {
            NSString *reason = client.startFailure ?: problem;
            if (!reason && expires && (expires.timeIntervalSinceNow <= 0 || expires.timeIntervalSinceNow > 900))
                reason = @"登录时间无效，请核对手机日期和时间";
            [page endPair:reason ?: @"官网登录回执无效，请检查 App 版本"];
            page->_settings.hidden = status != 0;
            return;
        }
        page->_deviceCode = [reply[@"deviceCode"] copy];
        page->_confirmationURL = [NSURL URLWithString:expected];
        page->_pairExpires = expires;
        page->_pairDeadline = [[NSTimer alloc] initWithFireDate:expires interval:0 repeats:NO block:^(NSTimer *timer) {
            LMAccountSheet *active = weak;
            if ([active current:ticket]) [active endPair:@"登录申请已到期，请重新登录"];
        }];
        [NSRunLoop.mainRunLoop addTimer:page->_pairDeadline forMode:NSRunLoopCommonModes];
        page->_interval = MAX(3.0, interval.doubleValue);
        page->_nextPoll = NSProcessInfo.processInfo.systemUptime + page->_interval;
        page->_binding.text = @"等待官网确认";
        [page notice:@"如果只看到网站首页，请先登录官网，再回这里点「重新打开官网」确认绑定。"];
        page->_output.text = @"请在官网确认本次登录";
        page->_secondary.hidden = NO;
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive) [page openConfirmation];
    }];
}
- (void)openConfirmation {
    if (![self current:_ticket] || !_confirmationURL || _polling) return;
    if (_pairExpires.timeIntervalSinceNow <= 0) { [self endPair:@"登录申请已到期，请重新登录"]; return; }
    [_timer invalidate];
    _timer = nil;
    NSUInteger ticket = _ticket;
    __weak typeof(self) weak = self;
    [UIApplication.sharedApplication openURL:_confirmationURL options:@{} completionHandler:^(BOOL ok) {
        LMAccountSheet *page = weak;
        if (![page current:ticket] || ok) return;
        [page notice:@"无法打开官网，请检查浏览器设置后重新打开"];
    }];
}
- (void)background:(NSNotification *)note {
    [_timer invalidate];
    _timer = nil;
}
- (void)foreground:(NSNotification *)note {
    if (_closed) return;
    [_client expireIfNeeded];
    if (_leftForCenter) { _leftForCenter = NO; [self refreshAccess]; }
    if (!_ownsPair && !_client.signedIn && _client.startUncertainUntil) [self updateWait];
    if (_deviceCode) [self schedulePoll];
}
- (void)schedulePoll {
    if (![self current:_ticket] || !_deviceCode || _polling) return;
    [_timer invalidate];
    _timer = nil;
    NSTimeInterval remaining = _pairExpires.timeIntervalSinceNow;
    if (remaining <= 0) { [self endPair:@"登录申请已到期，请重新登录"]; return; }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    NSTimeInterval wait = MAX(0.05,_nextPoll - NSProcessInfo.processInfo.systemUptime);
    __weak typeof(self) weak = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:MIN(wait,remaining) repeats:NO block:^(NSTimer *timer) {
        [weak poll];
    }];
}
- (void)poll {
    if (![self current:_ticket] || !_deviceCode || _polling ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (_pairExpires.timeIntervalSinceNow <= 0) { [self endPair:@"登录申请已到期，请重新登录"]; return; }
    if (_nextPoll > NSProcessInfo.processInfo.systemUptime) { [self schedulePoll]; return; }
    _polling = YES;
    _secondary.enabled = NO;
    NSUInteger ticket = _ticket;
    __weak typeof(self) weak = self;
    LMReceiverAccount *client = _client;
    [client request:@"/v1/account/pair/poll" body:@{@"deviceCode":_deviceCode} token:nil binary:NO
        completion:^(NSInteger status, NSDictionary *reply, NSData *package, NSString *problem, BOOL unsent) {
        LMAccountSheet *page = weak;
        NSString *state = LMString(reply[@"status"]);
        NSDictionary *session = LMMap(reply[@"session"]);
        NSString *token = LMString(session[@"token"]);
        BOOL approved = status == 200 && [state isEqualToString:@"approved"] && LMMatches(token,@"[A-Za-z0-9_-]{43}");
        if (![page current:ticket] || page->_pairExpires.timeIntervalSinceNow <= 0) {
            if (approved) [client revoke:token completion:nil];
            if ([page current:ticket]) [page endPair:@"登录申请已到期，请重新登录"];
            return;
        }
        page->_polling = NO;
        page->_secondary.enabled = YES;
        page->_nextPoll = NSProcessInfo.processInfo.systemUptime + page->_interval;
        if (status == 200 && [state isEqualToString:@"pending"]) {
            [page notice:@"如果官网只显示首页，登录后回这里点「重新打开官网」，再确认绑定。"];
            [page schedulePoll];
            return;
        }
        if (status == 200 && [state isEqualToString:@"expired"]) {
            [page endPair:@"登录申请已过期或已使用，请重新登录"]; return;
        }
        NSDictionary *user = LMMap(session[@"account"]);
        NSDate *expiry = LMDate(session[@"expiresAt"]);
        if (!approved || !LMMatches(user[@"id"],@"[a-zA-Z0-9_-]{1,128}") || expiry.timeIntervalSinceNow <= 0) {
            if (approved) [client revoke:token completion:nil];
            [page endPair:problem ?: @"未取得有效登录回执，请返回官网核对后重新登录"];
            return;
        }
        LMAccountIdentity *identity = [LMAccountIdentity new];
        identity.token = token;
        identity.identifier = user[@"id"];
        NSString *name = [LMString(user[@"name"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        identity.name = name.length && name.length <= 100 ? name : @"直播大师用户";
        identity.expiration = expiry;
        [page clearPair];
        [client replaceIdentity:identity];
    }];
}
- (void)finish {
    _closed = YES;
    [_cooldown invalidate];
    _cooldown = nil;
    [self clearPair];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
- (void)close {
    [self finish];
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)presentationControllerDidDismiss:(UIPresentationController *)presentationController { [self finish]; }
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed || self.isMovingFromParentViewController)
        [self finish];
}
@end
