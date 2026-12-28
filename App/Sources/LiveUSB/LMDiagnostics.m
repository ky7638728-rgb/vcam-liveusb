#import "LMDiagnostics.h"
#import "LMReceiverAccount.h"
#import <CommonCrypto/CommonDigest.h>
#import <QuartzCore/QuartzCore.h>
#include <errno.h>
#include <math.h>

static NSString *const LMLogDidChange=@"LMDiagnosticsChanged";
static const NSUInteger LMLogLimit=240;
static NSString *LMNewID(void){return NSUUID.UUID.UUIDString.lowercaseString;}
static long long LMNowMS(void){return (long long)(NSDate.date.timeIntervalSince1970*1000);}
static long long LMCount(id n){
    if(![n isKindOfClass:NSNumber.class])return 0;
    return MAX(0LL,MIN([n longLongValue],9007199254740991LL));
}
static BOOL LMValidID(id s){return [s isKindOfClass:NSString.class] && [s length]==36 && [[NSUUID alloc] initWithUUIDString:s]!=nil;}
static BOOL LMTransport(id s){return [s isEqual:@"usb"]||[s isEqual:@"wifi"];}
static NSDictionary *LMEventNames(void){
    static NSDictionary *names;
    static dispatch_once_t once;
    dispatch_once(&once,^{names=@{
        @"start":@"开始接收",@"waiting":@"等待 OBS 连接",@"listening":@"已开始监听",
        @"connected":@"已连接，等待节目数据",@"stream":@"已识别节目流",@"video":@"已收到视频帧",
        @"audio":@"已收到音频包",@"video_lost":@"视频信号中断",@"audio_lost":@"音频信号中断",
        @"disconnected":@"连接已断开",@"retry":@"等待重新连接",@"stopped":@"已停止接收",
        @"open_error":@"连接失败",@"demux_error":@"节目流解析失败",@"read_error":@"媒体读取中断",
        @"usb_error":@"USB 连接异常",@"progress":@"接收中"
    };});
    return names;
}
static NSString *LMScopedKey(NSString *account){
    NSData *data=[account dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes,(CC_LONG)data.length,digest);
    NSMutableString *name=[@"studio.receiver.log.v1." mutableCopy];
    for(NSUInteger i=0;i<sizeof(digest);++i)[name appendFormat:@"%02x",digest[i]];
    return name;
}
// Rebuild even persisted rows from the server allowlist. No raw snapshot,
// network endpoint, error text, credential, pairing value or media is stored.
static NSDictionary *LMAllowedRow(NSDictionary *row){
    if(![row isKindOfClass:NSDictionary.class] || !LMValidID(row[@"id"]) ||
       !LMValidID(row[@"traceId"]) || !LMTransport(row[@"transport"]) ||
       ![row[@"event"] isKindOfClass:NSString.class] || !LMEventNames()[row[@"event"]] ||
       ![row[@"code"] isKindOfClass:NSNumber.class] || !LMCount(row[@"build"]) ||
       !LMCount(row[@"sampledAt"]) || LMCount(row[@"sampledAt"])>8640000000000000LL)return nil;
    return @{@"id":row[@"id"],@"traceId":row[@"traceId"],@"transport":row[@"transport"],
             @"event":row[@"event"],@"sampledAt":@(LMCount(row[@"sampledAt"])),@"code":@([row[@"code"] intValue]),
             @"videos":@(LMCount(row[@"videos"])),@"audios":@(LMCount(row[@"audios"])),
             @"retries":@(LMCount(row[@"retries"])),@"build":@(LMCount(row[@"build"]))};
}

@interface LMDiagnosticScreen : UIViewController <UITableViewDataSource>
@end

@interface LMDiagnostics ()
@property(nonatomic,copy) NSDictionary *snapshot;
@property(nonatomic,copy) NSString *account;
@property(nonatomic,copy) NSString *transport;
@property(nonatomic,copy) NSString *trace;
@property(nonatomic,strong) NSMutableArray<NSDictionary *> *rows;
@property(nonatomic) BOOL syncEnabled;
@property(nonatomic) NSUInteger revision;
- (void)changeSync:(BOOL)enabled;
- (void)clearHistory;
- (NSString *)syncStatus;
- (void)planUpload;
@end

@implementation LMDiagnostics {
    NSString *_storageKey,*_device;
    NSMutableSet<NSString *> *_pending;
    NSUInteger _epoch,_timerID,_failures;
    long long _earliestMS,_build;
    BOOL _sending,_scheduled,_remotePaused;
    double _lastProgress;
    NSInteger _videoState,_audioState;
}
+ (LMDiagnostics *)shared {
    static LMDiagnostics *s;
    static dispatch_once_t once;
    dispatch_once(&once,^{s=[LMDiagnostics new];});
    return s;
}
- (instancetype)init {
    if((self=[super init])){
        _build=MAX(1LL,[[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] longLongValue]);
        NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(accountChanged:) name:@"LMReceiverAccountChanged" object:nil];
        [center addObserver:self selector:@selector(accountChanged:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [self accountChanged:nil];
    }
    return self;
}
- (void)changed {
    [NSNotificationCenter.defaultCenter postNotificationName:LMLogDidChange object:self];
}
- (void)persist {
    if(!_storageKey)return;
    // Small, bounded property list, asynchronously flushed by iOS. The random
    // device identifier is specific to this account on this installation.
    [NSUserDefaults.standardUserDefaults setObject:@{@"device":_device,@"rows":[_rows copy],
        @"pending":_pending.allObjects,@"sync":@(_syncEnabled),@"earliestMS":@(_earliestMS)}
        forKey:_storageKey];
}
- (void)accountChanged:(NSNotification *)note {
    LMReceiverAccount *auth=LMReceiverAccount.shared;
    NSString *account=auth.signedIn?auth.accountID:@"";
    if([_account isEqualToString:account]){[self planUpload];return;}
    if(_trace)[self stop];
    ++_epoch;++_timerID;++_revision;
    _account=[account copy];_storageKey=account.length?LMScopedKey(account):nil;
    _rows=[NSMutableArray new];_pending=[NSMutableSet new];
    _snapshot=@{};_trace=nil;_transport=nil;
    _sending=_scheduled=_remotePaused=NO;_failures=0;
    NSDictionary *saved=_storageKey?[NSUserDefaults.standardUserDefaults dictionaryForKey:_storageKey]:nil;
    _syncEnabled=account.length && (![saved[@"sync"] isKindOfClass:NSNumber.class] || [saved[@"sync"] boolValue]);
    _device=LMValidID(saved[@"device"])?saved[@"device"]:LMNewID();
    _earliestMS=MIN(LMNowMS()+300000,LMCount(saved[@"earliestMS"]));
    NSArray *items=[saved[@"rows"] isKindOfClass:NSArray.class]?saved[@"rows"]:@[];
    NSArray *pending=[saved[@"pending"] isKindOfClass:NSArray.class]?saved[@"pending"]:@[];
    NSMutableSet *seen=[NSMutableSet new];
    for(id item in items.reverseObjectEnumerator){
        NSDictionary *row=LMAllowedRow(item);
        if(!row || [seen containsObject:row[@"id"]])continue;
        [seen addObject:row[@"id"]];
        [_rows insertObject:row atIndex:0];
        if([pending containsObject:row[@"id"]])[_pending addObject:row[@"id"]];
        if(_rows.count>=LMLogLimit)break;
    }
    [self planUpload];[self changed];
}
- (BOOL)currentAccount {
    LMReceiverAccount *auth=LMReceiverAccount.shared;
    return _account.length && auth.signedIn && [_account isEqualToString:auth.accountID];
}
- (void)append:(NSString *)event code:(int)code {
    if(!_trace || !LMEventNames()[event] || !_storageKey)return;
    NSDictionary *row=LMAllowedRow(@{@"id":LMNewID(),@"traceId":_trace,@"transport":_transport,
        @"sampledAt":@(LMNowMS()),@"event":event,@"code":@(code),@"build":@(_build),
        @"videos":@(LMCount(_snapshot[@"videos"])),@"audios":@(LMCount(_snapshot[@"audios"])),
        @"retries":@(LMCount(_snapshot[@"retries"]))});
    if(!row)return;
    [_rows addObject:row];++_revision;
    if(_syncEnabled)[_pending addObject:row[@"id"]];
    if(_rows.count>LMLogLimit){
        [_pending removeObject:_rows.firstObject[@"id"]];
        [_rows removeObjectAtIndex:0];
    }
    [self persist];[self planUpload];[self changed];
}
- (void)beginRoute:(NSString *)transport {
    if(!LMTransport(transport))return;
    [self accountChanged:nil];
    if(![self currentAccount])return;
    [self stop];
    _transport=[transport copy];_trace=LMNewID();_snapshot=@{@"phase":@"waiting"};
    _videoState=_audioState=0;_lastProgress=CACurrentMediaTime();
    [self append:@"start" code:0];
}
- (void)stop {
    if(!_trace)return;
    [self append:@"stopped" code:0];
    _trace=nil;_transport=nil;_snapshot=@{};
    [self changed];
}
- (void)signal:(BOOL)video present:(BOOL)present {
    NSInteger *state=video?&_videoState:&_audioState;
    if(present){
        if(*state==1)return;
        *state=1;
        [self append:video?@"video":@"audio" code:0];
    }else if(*state==1){
        *state=-1;
        [self append:video?@"video_lost":@"audio_lost" code:0];
    }
}
- (void)record:(NSString *)event code:(int)code snapshot:(NSDictionary *)snapshot {
    if(!_trace || ![self currentAccount] || !LMEventNames()[event])return;
    _snapshot=[snapshot copy]?:@{};
    if([event isEqual:@"waiting"] || [event isEqual:@"disconnected"] || [event isEqual:@"retry"]){
        _videoState=_audioState=0;
        _lastProgress=CACurrentMediaTime();
    }
    if([event isEqual:@"video"] || [event isEqual:@"video_lost"]){
        [self signal:YES present:[event isEqual:@"video"]];return;
    }
    if([event isEqual:@"audio"] || [event isEqual:@"audio_lost"]){
        if([snapshot[@"audioEnabled"] isEqual:@NO]){_audioState=0;return;}
        [self signal:NO present:[event isEqual:@"audio"]];return;
    }
    if([event isEqual:@"stream"])_lastProgress=CACurrentMediaTime();
    [self append:event code:code];
}
- (void)refreshSnapshot:(NSDictionary *)snapshot {
    if(!_trace || ![self currentAccount] || !snapshot)return;
    BOOL changed=![_snapshot isEqual:snapshot];
    _snapshot=[snapshot copy];
    BOOL receiving=[snapshot[@"phase"] isEqual:@"receiving"];
    if(receiving || [snapshot[@"phase"] isEqual:@"stream"]){
        BOOL video=[snapshot[@"video"] boolValue],audio=[snapshot[@"audio"] boolValue];
        [self signal:YES present:video];
        if([snapshot[@"audioEnabled"] isEqual:@NO])_audioState=0;
        else [self signal:NO present:audio];
        double now=CACurrentMediaTime();
        if(receiving && (video||audio) && now-_lastProgress>=30){
            _lastProgress=now;[self append:@"progress" code:0];
        }
    }
    if(changed)[self changed];
}
- (void)clearHistory {
    if(![self currentAccount])return;
    ++_epoch;++_timerID;++_revision;
    [_rows removeAllObjects];[_pending removeAllObjects];
    _scheduled=_sending=NO;_failures=0;
    [self persist];[self changed];
}
- (void)changeSync:(BOOL)enabled {
    if(![self currentAccount])return;
    _syncEnabled=enabled;
    ++_timerID;_scheduled=NO;
    [self persist];[self planUpload];[self changed];
}
- (NSString *)syncStatus {
    if(!_account.length)return @"登录后查看当前账号的诊断记录";
    if(!_syncEnabled)return @"已关闭，新记录仅保留在本机";
    if(_remotePaused)return @"服务器已暂停同步，本机继续记录";
    if(_sending)return @"正在同步诊断状态，不上传音画";
    if(_pending.count)return [NSString stringWithFormat:@"%@ · %lu 条待同步",_failures?@"稍后重试":@"本机已保存",(unsigned long)_pending.count];
    return @"自动同步状态和计数，不上传音画";
}
- (void)planUpload {
    if(_sending || _scheduled || !_syncEnabled || !_pending.count || ![self currentAccount])return;
    _scheduled=YES;
    NSUInteger token=++_timerID;
    double delay=MAX(1.2,(_earliestMS-LMNowMS())/1000.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        if(token!=self->_timerID)return;
        self->_scheduled=NO;
        [self upload];
    });
}
- (void)upload {
    if(_sending || !_pending.count || !_syncEnabled || ![self currentAccount])return;
    if(LMNowMS()<_earliestMS){[self planUpload];return;}
    NSMutableArray *batch=[NSMutableArray new];
    for(NSDictionary *row in _rows){
        if([_pending containsObject:row[@"id"]])[batch addObject:row];
        if(batch.count==16)break;
    }
    if(!batch.count)return;
    // A 10.5 s gap gives at most 6 batches / 60 s. Reserve before submission,
    // including retries and re-entry after account changes or process restarts.
    _sending=YES;_earliestMS=LMNowMS()+10500;
    [self persist];[self changed];
    NSUInteger epoch=_epoch;
    NSString *account=_account;
    [LMReceiverAccount.shared submitEvents:[batch copy] deviceID:_device accountID:account completion:^(BOOL success,BOOL enabled){
        if(epoch!=self->_epoch || ![self->_account isEqual:account])return;
        self->_sending=NO;
        if(success && enabled){
            for(NSDictionary *row in batch)[self->_pending removeObject:row[@"id"]];
            self->_failures=0;self->_remotePaused=NO;
        }else{
            self->_remotePaused=success && !enabled;
            self->_failures=MIN(self->_failures+1,(NSUInteger)5);
            long long delay=self->_remotePaused?300000:(10000LL<<self->_failures);
            self->_earliestMS=MAX(self->_earliestMS,LMNowMS()+delay);
        }
        [self persist];[self planUpload];[self changed];
    }];
}
- (UIViewController *)screen {
    [self accountChanged:nil];
    UINavigationController *nav=[[UINavigationController alloc] initWithRootViewController:[LMDiagnosticScreen new]];
    nav.modalPresentationStyle=UIModalPresentationFullScreen;
    nav.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
    return nav;
}
@end

#pragma mark - Presentation

static UIColor *LMTint(unsigned rgb) {
    return [UIColor colorWithRed:((rgb>>16)&255)/255.0 green:((rgb>>8)&255)/255.0 blue:(rgb&255)/255.0 alpha:1];
}
static UIColor *LMMint(void){return LMTint(0x65f5de);}
static UIColor *LMAmber(void){return LMTint(0xffbf4f);}
static UILabel *LMText(NSString *value,CGFloat size,UIFontWeight weight){
    UILabel *l=[UILabel new];l.text=value;l.numberOfLines=0;
    l.font=[UIFont systemFontOfSize:size weight:weight];l.textColor=LMTint(0xf2f8fd);
    return l;
}
static UIStackView *LMStack(NSArray *items,BOOL vertical,CGFloat gap){
    UIStackView *s=[[UIStackView alloc] initWithArrangedSubviews:items];
    s.axis=vertical?UILayoutConstraintAxisVertical:UILayoutConstraintAxisHorizontal;
    s.spacing=gap;s.alignment=vertical?UIStackViewAlignmentFill:UIStackViewAlignmentCenter;
    return s;
}
static void LMInset(UIView *outer,UIView *inner,CGFloat x,CGFloat y){
    inner.translatesAutoresizingMaskIntoConstraints=NO;
    [outer addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.leadingAnchor constraintEqualToAnchor:outer.leadingAnchor constant:x],
        [inner.trailingAnchor constraintEqualToAnchor:outer.trailingAnchor constant:-x],
        [inner.topAnchor constraintEqualToAnchor:outer.topAnchor constant:y],
        [inner.bottomAnchor constraintEqualToAnchor:outer.bottomAnchor constant:-y]]];
}
static void LMCard(UIView *v,UIColor *border){
    v.backgroundColor=LMTint(0x0c202e);v.clipsToBounds=YES;
    v.layer.cornerRadius=12;v.layer.cornerCurve=kCACornerCurveContinuous;
    v.layer.borderColor=border.CGColor;v.layer.borderWidth=.75;
}
static UIImage *LMIcon(NSString *symbol,CGFloat size){
    return [UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium]];
}
static UIImageView *LMGlyph(NSString *symbol,CGFloat size){
    UIImageView *v=[[UIImageView alloc] initWithImage:LMIcon(symbol,size)];
    v.tintColor=LMMint();v.contentMode=UIViewContentModeScaleAspectFit;
    [v.widthAnchor constraintEqualToConstant:size+7].active=YES;
    [v.heightAnchor constraintEqualToConstant:size+4].active=YES;
    return v;
}
static UIButton *LMAction(NSString *title,id owner,SEL action){
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];b.tintColor=LMMint();
    b.titleLabel.font=[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [b addTarget:owner action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    [b.widthAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    return b;
}
static BOOL LMWarning(NSString *event){
    return [event hasSuffix:@"_error"] || [event hasSuffix:@"_lost"] || [event isEqual:@"disconnected"];
}
static NSString *LMDescription(NSDictionary *row){
    NSString *event=row[@"event"];
    BOOL usb=[row[@"transport"] isEqual:@"usb"];
    int code=[row[@"code"] intValue];
    if([event isEqual:@"start"])return usb?@"开始 USB 接收":@"开始局域网接收";
    if([event isEqual:@"waiting"])return usb?@"等待 USB 配对":@"等待 OBS 连接";
    if([event isEqual:@"connected"])return usb?@"USB 已配对":@"SRT 已连接";
    if([event isEqual:@"video"] && [row[@"videos"] longLongValue]>1)return @"视频信号已恢复";
    if([event isEqual:@"audio"] && [row[@"audios"] longLongValue]>1)return @"音频信号已恢复";
    if([event isEqual:@"progress"])return [NSString stringWithFormat:@"接收中 · %@ 帧 / %@ 包",row[@"videos"],row[@"audios"]];
    NSString *name=LMEventNames()[event];
    if([event isEqual:@"open_error"]&&!usb){
        if(code==-ETIMEDOUT)name=@"SRT 连接超时";
        else if(code==-EADDRINUSE)name=@"本机端口已占用";
        else if(code==-EACCES||code==-EPERM)name=@"网络访问被拒绝";
        else name=@"SRT 连接失败";
    }
    return code && [event hasSuffix:@"_error"]?[NSString stringWithFormat:@"%@（%d）",name,code]:name;
}
static NSString *LMReport(NSArray<NSDictionary *> *rows){
    NSDateFormatter *fmt=[NSDateFormatter new];fmt.dateFormat=@"yyyy-MM-dd HH:mm:ss";
    NSMutableString *text=[@"直播大师 · 连接诊断\n本机时间 · 按发生顺序排列\n" mutableCopy];
    for(NSDictionary *row in rows){
        NSDate *date=[NSDate dateWithTimeIntervalSince1970:[row[@"sampledAt"] doubleValue]/1000];
        [text appendFormat:@"%@  %@  %@  视频 %@ 帧  音频 %@ 包  重连 %@ 次  构建 %@\n",
            [fmt stringFromDate:date],[row[@"transport"] isEqual:@"usb"]?@"USB":@"局域网",LMDescription(row),
            row[@"videos"],row[@"audios"],row[@"retries"],row[@"build"]];
    }
    return text;
}

@interface LMLogHero : UIView
@end
@implementation LMLogHero
- (void)drawRect:(CGRect)rect {
    CGContextRef ctx=UIGraphicsGetCurrentContext();
    CGFloat w=self.bounds.size.width,h=self.bounds.size.height;
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    NSArray *palette=@[(__bridge id)LMTint(0x0e5854).CGColor,(__bridge id)LMTint(0x06212b).CGColor];
    CGGradientRef fill=CGGradientCreateWithColors(rgb,(__bridge CFArrayRef)palette,NULL);
    CGContextDrawLinearGradient(ctx,fill,CGPointZero,CGPointMake(w*.15,h*.78),kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(fill);CGColorSpaceRelease(rgb);
    for(int i=0;i<3;i++){
        CGFloat x=w*(.05+.05*i),y=h*.30,r=w*.092;
        UIBezierPath *p=[UIBezierPath bezierPath];
        [p moveToPoint:CGPointMake(x+r,y-h*.28)];
        [p addCurveToPoint:CGPointMake(x+r,y+h*.28) controlPoint1:CGPointMake(x,y-h*.18) controlPoint2:CGPointMake(x,y+h*.18)];
        [p moveToPoint:CGPointMake(w-x-r,y-h*.28)];
        [p addCurveToPoint:CGPointMake(w-x-r,y+h*.28) controlPoint1:CGPointMake(w-x,y-h*.18) controlPoint2:CGPointMake(w-x,y+h*.18)];
        CGContextSetShadowWithColor(ctx,CGSizeZero,7,LMMint().CGColor);
        [[LMMint() colorWithAlphaComponent:.18-i*.03] setStroke];p.lineWidth=1.3;[p stroke];
    }
}
@end

@interface LMLogCell : UITableViewCell
@property(nonatomic,strong) UILabel *stamp,*message;
@property(nonatomic,strong) UIView *dot,*above,*below;
@end
@implementation LMLogCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)identifier {
    if((self=[super initWithStyle:style reuseIdentifier:identifier])){
        self.backgroundColor=UIColor.clearColor;self.selectionStyle=UITableViewCellSelectionStyleNone;
        _stamp=LMText(@"",13,UIFontWeightSemibold);
        _stamp.font=[UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightSemibold];
        [_stamp.widthAnchor constraintEqualToConstant:68].active=YES;
        _message=LMText(@"",15,UIFontWeightMedium);
        _message.numberOfLines=2;_message.adjustsFontSizeToFitWidth=YES;_message.minimumScaleFactor=.8;
        UIView *track=[UIView new];
        _above=[UIView new];_below=[UIView new];_dot=[UIView new];
        _above.backgroundColor=_below.backgroundColor=LMTint(0x367182);_dot.layer.cornerRadius=4.5;
        for(UIView *v in @[_above,_below,_dot]){
            [track addSubview:v];v.translatesAutoresizingMaskIntoConstraints=NO;
            [v.centerXAnchor constraintEqualToAnchor:track.centerXAnchor].active=YES;
            [v.widthAnchor constraintEqualToConstant:v==_dot?9:1].active=YES;
        }
        [NSLayoutConstraint activateConstraints:@[
            [track.widthAnchor constraintEqualToConstant:14],
            [_above.topAnchor constraintEqualToAnchor:track.topAnchor],
            [_above.bottomAnchor constraintEqualToAnchor:track.centerYAnchor],
            [_below.topAnchor constraintEqualToAnchor:track.centerYAnchor],
            [_below.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
            [_dot.centerYAnchor constraintEqualToAnchor:track.centerYAnchor],
            [_dot.heightAnchor constraintEqualToConstant:9]]];
        LMInset(self.contentView,LMStack(@[_stamp,track,_message],NO,10),15,0);
        [track.heightAnchor constraintEqualToAnchor:self.contentView.heightAnchor].active=YES;
    }
    return self;
}
@end

@implementation LMDiagnosticScreen {
    UILabel *_state,*_syncHint,*_empty;
    UIView *_dot;
    NSArray<UILabel *> *_metrics;
    UIButton *_copy,*_clear;
    UISwitch *_toggle;
    UITableView *_table;
    NSLayoutConstraint *_tableHeight;
    NSDateFormatter *_time,*_day;
    NSString *_owner;
    NSUInteger _revision;
}
- (UIView *)hero {
    LMLogHero *panel=[LMLogHero new];LMCard(panel,LMTint(0x217771));
    panel.contentMode=UIViewContentModeRedraw;
    _state=LMText(@"",20,UIFontWeightBold);_state.textAlignment=NSTextAlignmentCenter;
    _state.adjustsFontSizeToFitWidth=YES;_state.minimumScaleFactor=.74;_state.numberOfLines=1;
    _dot=[UIView new];_dot.layer.cornerRadius=8;
    [_dot.widthAnchor constraintEqualToConstant:16].active=YES;
    [_dot.heightAnchor constraintEqualToConstant:16].active=YES;
    UIStackView *line=LMStack(@[_dot,_state],NO,11);
    UIView *heading=[UIView new];line.translatesAutoresizingMaskIntoConstraints=NO;[heading addSubview:line];
    [NSLayoutConstraint activateConstraints:@[
        [line.centerXAnchor constraintEqualToAnchor:heading.centerXAnchor],
        [line.widthAnchor constraintLessThanOrEqualToAnchor:heading.widthAnchor],
        [line.topAnchor constraintEqualToAnchor:heading.topAnchor],
        [line.bottomAnchor constraintEqualToAnchor:heading.bottomAnchor]]];
    NSMutableArray *values=[NSMutableArray new];
    UIStackView *columns=LMStack(@[],NO,0);columns.distribution=UIStackViewDistributionFillEqually;
    NSArray *names=@[@"视频帧",@"音频包",@"重连"];
    NSArray *icons=@[@"video",@"mic",@"arrow.clockwise"];
    for(NSUInteger i=0;i<3;i++){
        UILabel *label=LMText(names[i],14,UIFontWeightMedium);
        UILabel *number=LMText(@"0",22,UIFontWeightSemibold);
        number.font=[UIFont monospacedDigitSystemFontOfSize:22 weight:UIFontWeightSemibold];
        number.numberOfLines=1;number.minimumScaleFactor=.5;number.adjustsFontSizeToFitWidth=YES;
        label.textAlignment=number.textAlignment=NSTextAlignmentCenter;
        [values addObject:number];
        UIStackView *column=LMStack(@[LMGlyph(icons[i],21),label,number],YES,6);
        column.alignment=UIStackViewAlignmentCenter;
        [columns addArrangedSubview:column];
        [number.widthAnchor constraintLessThanOrEqualToAnchor:column.widthAnchor constant:-4].active=YES;
        if(i){
            UIView *bar=[UIView new];bar.backgroundColor=LMTint(0x326071);bar.translatesAutoresizingMaskIntoConstraints=NO;
            [column addSubview:bar];
            [NSLayoutConstraint activateConstraints:@[
                [bar.leadingAnchor constraintEqualToAnchor:column.leadingAnchor],
                [bar.topAnchor constraintEqualToAnchor:column.topAnchor],
                [bar.bottomAnchor constraintEqualToAnchor:column.bottomAnchor],
                [bar.widthAnchor constraintEqualToConstant:1]]];
        }
    }
    _metrics=[values copy];
    LMInset(panel,LMStack(@[heading,columns],YES,26),10,24);
    return panel;
}
- (UIView *)syncCard {
    UIView *panel=[UIView new];LMCard(panel,LMTint(0x315568));
    _toggle=[UISwitch new];_toggle.onTintColor=LMMint();_toggle.accessibilityLabel=@"同步诊断日志";
    [_toggle addTarget:self action:@selector(change:) forControlEvents:UIControlEventValueChanged];
    [_toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *title=LMText(@"同步诊断日志",17,UIFontWeightSemibold);
    _syncHint=LMText(@"",13,UIFontWeightRegular);_syncHint.textColor=LMTint(0xb5ccd6);
    UIStackView *copy=LMStack(@[title,_syncHint],YES,3);
    LMInset(panel,LMStack(@[LMGlyph(@"icloud.and.arrow.up",22),copy,_toggle],NO,11),14,12);
    return panel;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor=LMTint(0x05101d);
    self.title=@"连接诊断";
    UINavigationBarAppearance *bar=[UINavigationBarAppearance new];[bar configureWithOpaqueBackground];
    bar.backgroundColor=self.view.backgroundColor;bar.shadowColor=UIColor.clearColor;
    bar.titleTextAttributes=@{NSForegroundColorAttributeName:UIColor.whiteColor,
        NSFontAttributeName:[UIFont systemFontOfSize:20 weight:UIFontWeightBold]};
    self.navigationItem.standardAppearance=bar;self.navigationItem.scrollEdgeAppearance=bar;
    self.navigationController.navigationBar.tintColor=LMMint();
    self.navigationItem.leftBarButtonItem=[[UIBarButtonItem alloc] initWithImage:LMIcon(@"chevron.left",20)
        style:UIBarButtonItemStylePlain target:self action:@selector(closePage)];
    self.navigationItem.leftBarButtonItem.accessibilityLabel=@"返回";
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithTitle:@"导出"
        style:UIBarButtonItemStylePlain target:self action:@selector(exportLog)];
    _time=[NSDateFormatter new];_time.dateFormat=@"HH:mm:ss";
    _day=[NSDateFormatter new];_day.dateFormat=@"MM-dd\nHH:mm:ss";
    UILabel *title=LMText(@"接收记录",18,UIFontWeightBold);
    _copy=LMAction(@"复制",self,@selector(copyLog));
    [_copy setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *heading=LMStack(@[title,_copy],NO,8);
    UIView *recordPanel=[UIView new];LMCard(recordPanel,LMTint(0x315568));
    _table=[[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _table.rowHeight=48;_table.backgroundColor=UIColor.clearColor;_table.dataSource=self;
    _table.separatorStyle=UITableViewCellSeparatorStyleNone;
    [_table registerClass:LMLogCell.class forCellReuseIdentifier:@"log"];
    _tableHeight=[_table.heightAnchor constraintEqualToConstant:64];_tableHeight.active=YES;
    _empty=LMText(@"暂无接收记录",15,UIFontWeightRegular);
    _empty.textColor=LMTint(0xa0bccb);_empty.textAlignment=NSTextAlignmentCenter;
    _table.backgroundView=_empty;LMInset(recordPanel,_table,0,6);
    _clear=LMAction(@"清空本机记录",self,@selector(askClear));
    UIColor *red=LMTint(0xff817c);LMCard(_clear,red);_clear.backgroundColor=LMTint(0x191c27);
    _clear.tintColor=red;
    UIButtonConfiguration *cfg=[UIButtonConfiguration plainButtonConfiguration];
    cfg.title=@"清空本机记录";cfg.image=LMIcon(@"trash",17);cfg.imagePadding=10;
    cfg.baseForegroundColor=red;_clear.configuration=cfg;
    [_clear.heightAnchor constraintEqualToConstant:49].active=YES;
    UILabel *note=LMText(@"每个账号在本机保留最近 240 条。同步、复制和导出均不含账号、地址、配对码或音画内容。",12,UIFontWeightRegular);
    note.textColor=LMTint(0x8da9b8);note.textAlignment=NSTextAlignmentCenter;
    UIScrollView *scroll=[UIScrollView new];scroll.alwaysBounceVertical=YES;scroll.translatesAutoresizingMaskIntoConstraints=NO;
    [self.view addSubview:scroll];
    UIStackView *content=LMStack(@[[self hero],[self syncCard],heading,recordPanel,_clear,note],YES,14);
    [content setCustomSpacing:2 afterView:heading];[content setCustomSpacing:20 afterView:recordPanel];
    content.translatesAutoresizingMaskIntoConstraints=NO;[scroll addSubview:content];
    UILayoutGuide *safe=self.view.safeAreaLayoutGuide,*guide=scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],[scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],[scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:guide.topAnchor constant:12],[content.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-20],
        [content.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:14],[content.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-14],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-28]]];
    _owner=LMDiagnostics.shared.account;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(update:) name:LMLogDidChange object:LMDiagnostics.shared];
    _revision=NSNotFound;[self update:nil];
}
- (void)closePage {[self.navigationController dismissViewControllerAnimated:YES completion:nil];}
- (void)change:(UISwitch *)sender {[LMDiagnostics.shared changeSync:sender.on];}
- (void)update:(NSNotification *)note {
    LMDiagnostics *log=LMDiagnostics.shared;
    if(![_owner isEqual:log.account]){
        [self.navigationController.presentingViewController dismissViewControllerAnimated:NO completion:nil];return;
    }
    NSDictionary *s=log.snapshot;
    NSString *phase=s[@"phase"],*status=@"未开始接收";
    BOOL video=[s[@"video"] boolValue],audio=[s[@"audio"] boolValue];
    UIColor *color=LMTint(0x93abb8);
    if(log.trace){
        color=LMAmber();
        if([phase isEqual:@"error"]){status=@"接收已中断";color=LMTint(0xff817c);}
        else if([phase isEqual:@"retry"])status=@"等待重新连接";
        else if([phase isEqual:@"connected"])status=@"等待节目数据";
        else if([phase isEqual:@"stream"])status=@"等待视频关键帧";
        else if([phase isEqual:@"receiving"]){
            if(video && audio){status=@"音画接收中";color=LMMint();}
            else status=video?@"等待声音":audio?@"等待画面":@"等待音画信号";
        }else status=[log.transport isEqual:@"usb"]?@"等待 USB 配对":@"等待 OBS 连接";
    }
    _state.text=status;_dot.backgroundColor=color;
    NSArray *keys=@[@"videos",@"audios",@"retries"];
    for(NSUInteger i=0;i<3;++i)_metrics[i].text=[@(LMCount(s[keys[i]])) stringValue];
    _toggle.enabled=log.account.length>0;_toggle.on=log.syncEnabled;
    _syncHint.text=log.syncStatus;
    if(_revision!=log.revision){
        _revision=log.revision;
        NSUInteger count=log.rows.count;
        _tableHeight.constant=count?MIN(count,(NSUInteger)5)*_table.rowHeight:64;
        _table.scrollEnabled=count>5;
        _empty.text=log.account.length?@"暂无接收记录":@"请先登录直播大师";
        _empty.hidden=count!=0;
        _clear.enabled=_copy.enabled=self.navigationItem.rightBarButtonItem.enabled=count>0;
        _clear.alpha=count?1:.45;
        [_table reloadData];
    }
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)LMDiagnostics.shared.rows.count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)path {
    LMLogCell *cell=[tv dequeueReusableCellWithIdentifier:@"log" forIndexPath:path];
    NSArray *rows=LMDiagnostics.shared.rows;
    if((NSUInteger)path.row>=rows.count)return cell;
    NSDictionary *row=rows[rows.count-1-(NSUInteger)path.row];
    NSDate *date=[NSDate dateWithTimeIntervalSince1970:[row[@"sampledAt"] doubleValue]/1000];
    NSDateFormatter *fmt=[NSCalendar.currentCalendar isDateInToday:date]?_time:_day;
    cell.stamp.text=[fmt stringFromDate:date];cell.message.text=LMDescription(row);
    BOOL warning=LMWarning(row[@"event"]);
    cell.message.textColor=warning?LMAmber():LMTint(0xf2f8fd);
    cell.dot.backgroundColor=warning?LMAmber():LMMint();
    cell.above.hidden=path.row==0;cell.below.hidden=path.row==(NSInteger)rows.count-1;
    return cell;
}
- (BOOL)canAct {
    return _owner.length && [_owner isEqual:LMDiagnostics.shared.account] && [LMDiagnostics.shared currentAccount];
}
- (void)copyLog {
    if(![self canAct])return;
    [UIPasteboard.generalPasteboard setItems:@[@{@"public.utf8-plain-text":LMReport(LMDiagnostics.shared.rows)}]
        options:@{UIPasteboardOptionLocalOnly:@YES,UIPasteboardOptionExpirationDate:[NSDate dateWithTimeIntervalSinceNow:600]}];
    [_copy setTitle:@"已复制" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        [self->_copy setTitle:@"复制" forState:UIControlStateNormal];
    });
}
- (void)exportLog {
    if(![self canAct] || self.presentedViewController)return;
    NSString *name=[NSString stringWithFormat:@"连接诊断-%lld.txt",LMNowMS()];
    NSURL *file=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];
    NSData *data=[LMReport(LMDiagnostics.shared.rows) dataUsingEncoding:NSUTF8StringEncoding];
    if(![data writeToURL:file options:NSDataWritingAtomic|NSDataWritingFileProtectionComplete error:nil]){
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"无法导出记录" message:@"请检查本机可用空间后重试。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];return;
    }
    UIActivityViewController *sheet=[[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
    sheet.popoverPresentationController.barButtonItem=self.navigationItem.rightBarButtonItem;
    sheet.completionWithItemsHandler=^(UIActivityType activity,BOOL completed,NSArray *items,NSError *error){
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
    };
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)askClear {
    if(![self canAct] || self.presentedViewController)return;
    NSString *message=@"将删除本机当前账号的接收记录和待同步记录。已发送的记录、其他账号和正在进行的接收不受影响。";
    UIAlertController *sheet=[UIAlertController alertControllerWithTitle:@"清空本机记录？" message:message preferredStyle:UIAlertControllerStyleAlert];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"清空" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action){
        if([self canAct])[LMDiagnostics.shared clearHistory];
    }]];
    [self presentViewController:sheet animated:YES completion:nil];
}
@end
