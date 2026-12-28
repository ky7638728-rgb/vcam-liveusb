#import "LMReceiverPanel.h"
#import "LMReceiverAccount.h"
#import "LMDiagnostics.h"
#import "include/LiveUSB.h"
#import "Player.h"
#import "LMOBSReceiver.h"
#import "LMOBSClock.h"
#import "LMBackgroundAudioKeepAlive.h"
#import "LMSuspensionAssertion.h"
#include <arpa/inet.h>
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

// TN3179: receiving UDP unicast alone need not request Local Network access.
// On a foreground LAN action, connect a temporary datagram socket on the
// local subnet. No payload is sent. Success does not prove user consent.
static NSString *LMPrepareLANAccess(void) {
    if (UIApplication.sharedApplication.applicationState!=UIApplicationStateActive) return nil;
    struct ifaddrs *list=NULL;
    if (getifaddrs(&list)!=0) return @"请检查 Wi-Fi 连接";
    NSString *hint=@"未检测到局域网 IPv4，请检查 Wi-Fi";
    for (const struct ifaddrs *it=list; it; it=it->ifa_next) {
        if (!it->ifa_addr || !it->ifa_netmask || !it->ifa_name ||
            it->ifa_addr->sa_family!=AF_INET || strncmp(it->ifa_name,"en",2)!=0 ||
            !(it->ifa_flags & IFF_UP) || (it->ifa_flags & (IFF_LOOPBACK|IFF_POINTOPOINT))) continue;
        uint32_t local=ntohl(((const struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr);
        uint32_t mask=ntohl(((const struct sockaddr_in *)it->ifa_netmask)->sin_addr.s_addr);
        if (!local || !mask || ~mask<3u) continue;
        uint32_t peer=(local & mask) | ((local & ~mask)==1u ? 2u : 1u);
        struct sockaddr_in dst={0};
        dst.sin_len=sizeof(dst);
        dst.sin_family=AF_INET;
        dst.sin_addr.s_addr=htonl(peer);
        dst.sin_port=htons(9);
        int fd=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP);
        if (fd<0) {hint=@"无法检查本地网络，请重新接收";break;}
        int rc=connect(fd,(const struct sockaddr *)&dst,sizeof(dst));
        int status=rc==0 ? 0 : errno;
        close(fd);
        if (status==EACCES || status==EPERM)
            hint=@"请在设置中允许直播大师访问本地网络";
        else if (status!=0)
            hint=@"请检查 Wi-Fi 和本地网络权限";
        else
            hint=nil;
        break;
    }
    freeifaddrs(list);
    return hint;
}


// Match only an explicitly entered IPv4 peer on the same Wi-Fi subnet.
static NSString *LMIPv4(NSString *peer) {
    struct in_addr target={0};
    if(peer.length && (inet_pton(AF_INET,peer.UTF8String,&target)!=1 || peer.length>15))return nil;
    struct ifaddrs *head=NULL;
    if(getifaddrs(&head)!=0)return nil;
    NSString *result=nil;
    for(const struct ifaddrs *i=head;i;i=i->ifa_next) {
        if(!i->ifa_addr || !i->ifa_netmask || !i->ifa_name || i->ifa_addr->sa_family!=AF_INET ||
           !(i->ifa_flags&IFF_UP) || (i->ifa_flags&(IFF_LOOPBACK|IFF_POINTOPOINT)) || strncmp(i->ifa_name,"en",2))continue;
        struct in_addr a=((const struct sockaddr_in *)i->ifa_addr)->sin_addr;
        uint32_t own=ntohl(a.s_addr),mask=ntohl(((const struct sockaddr_in *)i->ifa_netmask)->sin_addr.s_addr);
        uint32_t dest=ntohl(target.s_addr);
        if(!own || !mask || (peer.length && ((own&mask)!=(dest&mask) || dest==own ||
          !(dest&~mask) || (dest&~mask)==~mask || IN_MULTICAST(dest)))) continue;
        char ip[INET_ADDRSTRLEN];
        if(inet_ntop(AF_INET,&a,ip,sizeof(ip))){result=[NSString stringWithUTF8String:ip];break;}
    }
    freeifaddrs(head);
    return result;
}
@interface LMUSBPlayerViewController ()
- (void)updatePanel;
- (void)finish:(NSString *)message;
- (void)startAuthorized;
@end

@implementation LMUSBPlayerViewController {
    LMPlayer *_player;
    LMReceiverPanel *_panel;
    UISegmentedControl *_routes;
    NSString *_srtSecret,*_lanHint,*_pc,*_ip,*_sessionAccount;
    NSUInteger _srtPort,_generation;
    NSTimer *_refresh;
    BOOL _visible,_previousIdle,_virtualOn,_checking;
    LMBackgroundAudioKeepAlive *_keepAlive;
    LMSuspensionAssertion *_suspension;
    NSString *_assertionFailure,*_keepAliveFailure;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor=UIColor.blackColor;
    self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
    _virtualOn=YES;_srtPort=9000;
    UILongPressGestureRecognizer *press=[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressed:)];
    press.numberOfTouchesRequired=3;press.minimumPressDuration=.7;press.allowableMovement=24;
    press.cancelsTouchesInView=NO;[self.view addGestureRecognizer:press];
    _panel=[[LMReceiverPanel alloc] initWithFrame:CGRectZero];
    _panel.camera.on=_virtualOn;
    NSNumber *savedSound=[NSUserDefaults.standardUserDefaults objectForKey:@"studio.receiver.transmitAudio"];
    _panel.sendAudio.on=savedSound?savedSound.boolValue:YES;
    _panel.translatesAutoresizingMaskIntoConstraints=NO;[self.view addSubview:_panel];
    [NSLayoutConstraint activateConstraints:@[
        [_panel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_panel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_panel.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_panel.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]]];
    _routes=_panel.routes;
    [_routes addTarget:self action:@selector(selectRoute) forControlEvents:UIControlEventValueChanged];
    [_panel.account addTarget:self action:@selector(account) forControlEvents:UIControlEventTouchUpInside];
    [_panel.diagnostics addTarget:self action:@selector(diagnostics) forControlEvents:UIControlEventTouchUpInside];
    [_panel.toggle addTarget:self action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
    [_panel.collapse addTarget:self action:@selector(hide) forControlEvents:UIControlEventTouchUpInside];
    [_panel.settings addTarget:self action:@selector(configureSRT) forControlEvents:UIControlEventTouchUpInside];
    [_panel.addressCopy addTarget:self action:@selector(addressCopy) forControlEvents:UIControlEventTouchUpInside];
    [_panel.camera addTarget:self action:@selector(toggleVirtual) forControlEvents:UIControlEventValueChanged];
    [_panel.sendAudio addTarget:self action:@selector(toggleSound) forControlEvents:UIControlEventValueChanged];
    NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(inactive:) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(active:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(interrupted:) name:AVAudioSessionInterruptionNotification object:nil];
    [center addObserver:self selector:@selector(accountChanged:) name:@"LMReceiverAccountChanged" object:nil];
    [self updatePanel];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_refresh invalidate];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews]; _player.display.frame=self.view.bounds;
    UIEdgeInsets safe=self.view.window?self.view.window.safeAreaInsets:self.view.safeAreaInsets;
    _panel.contentInset=safe;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];_visible=YES;
    [self updatePanel];
}
- (void)viewWillDisappear:(BOOL)animated {
    _visible=NO;
    if(self.isMovingFromParentViewController || self.isBeingDismissed)[self finish:@"已停止"];
    [super viewWillDisappear:animated];
}
- (void)accountChanged:(NSNotification *)note {
    if(_checking){_checking=NO;++_generation;}
    [self updatePanel];
}
- (void)account {
    if(!self.presentedViewController && !_checking)
        [self presentViewController:LMReceiverAccount.shared.accountScreen animated:YES completion:nil];
}
- (void)diagnostics {
    if(!self.presentedViewController && !_checking)
        [self presentViewController:LMDiagnostics.shared.screen animated:YES completion:nil];
}
- (void)note:(NSString *)title detail:(NSString *)message {
    if(self.presentedViewController || !self.view.window)return;
    UIAlertController *a=[UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)logBackgroundFailure:(NSString *)what error:(NSError *)error {
    NSLog(@"[VCamUSB] %@: %@", what, error.localizedDescription ?: @"unknown");
}
- (void)stopBackgroundExecution {
    [_suspension stop];
    _suspension=nil;
    [_keepAlive stop];
    _keepAlive=nil;
    _assertionFailure=nil;
    _keepAliveFailure=nil;
}
- (void)prepareBackgroundExecution {
    if (!_player || !_virtualOn) return;
    if (_suspension.isRunning || _keepAlive.isRunning) return;

    // Best path: an unbounded RunningBoard assertion. On a jailbroken install signed
    // with com.apple.multitasking.unlimitedassertions this keeps the receiver alive
    // regardless of what audio session the foreground camera app uses.
    LMSuspensionAssertion *assertion=[LMSuspensionAssertion new];
    NSError *error=nil;
    if ([assertion start:&error]) {
        _suspension=assertion;
        _assertionFailure=nil;
        _keepAliveFailure=nil;
        [_keepAlive stop];_keepAlive=nil;
        return;
    }
    _assertionFailure=error.localizedDescription ?: @"RunningBoard assertion unavailable";
    [self logBackgroundFailure:@"RunningBoard 后台断言不可用" error:error];

    // Fallback: loop one second of digital silence through AVAudioPlayer. This needs
    // UIBackgroundModes=audio in Info.plist and may end when a foreground app takes
    // the audio route exclusively. The UI reports which mode is active.
    LMBackgroundAudioKeepAlive *keepAlive=[LMBackgroundAudioKeepAlive new];
    NSError *audioError=nil;
    if (![keepAlive start:&audioError]) {
        _keepAlive=nil;
        _keepAliveFailure=audioError.localizedDescription ?: @"音频后台保活启动失败";
        [self logBackgroundFailure:@"音频后台保活不可用" error:audioError];
    } else {
        _keepAlive=keepAlive;
        _keepAliveFailure=nil;
    }
}
- (NSString *)backgroundStatus {
    if (!_player || !_virtualOn) return @"";
    if (_suspension.isRunning) return @"后台保活：RunningBoard";
    if (_keepAlive.isRunning) return _assertionFailure.length?@"后台保活：音频（RunningBoard 不可用）":@"后台保活：音频";
    NSString *reason = _keepAliveFailure.length ? _keepAliveFailure : _assertionFailure;
    return reason.length ? [NSString stringWithFormat:@"后台保活不可用：%@", reason] : @"后台保活不可用";
}
- (void)inactive:(NSNotification *)note {
    if (!_player) return;
    if (_virtualOn) {
        if (!_suspension.isRunning && !_keepAlive.isRunning) [self prepareBackgroundExecution];
        if (_suspension.isRunning || _keepAlive.isRunning) {
            [_player setPreviewActive:NO];
            return;
        }
        [self finish:@"后台保活不可用，接收已停止"];
        return;
    }
    [self finish:@"离开前台，接收已停止"];
}
- (void)active:(NSNotification *)note {
    _ip=nil;
    if (!_player){[self updatePanel];return;}
    if (_routes.selectedSegmentIndex==1 && !_player.usb.authenticated)
        _lanHint=LMPrepareLANAccess();
    if (_virtualOn && !_suspension.isRunning && !_keepAlive.isRunning) [self prepareBackgroundExecution];
    [_player setPreviewActive:YES];
    [self updatePanel];
}
- (void)interrupted:(NSNotification *)note {
    AVAudioSessionInterruptionType type=[note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    dispatch_async(dispatch_get_main_queue(),^{
        if (!self->_player) return;
        if (type==AVAudioSessionInterruptionTypeBegan) {
            // While the virtual camera is on, video reception is the priority. The
            // player drops audio that misses its window instead of terminating USB.
            if (!self->_virtualOn) [self finish:@"音频中断，请重新连接"];
            return;
        }
        if (type==AVAudioSessionInterruptionTypeEnded && self->_virtualOn) {
            // Best effort: get playback and the audio fallback back after a call or
            // another app's exclusive audio session releases the route.
            NSError *error=nil;
            if (![AVAudioSession.sharedInstance setActive:YES error:&error]) {
                [self logBackgroundFailure:@"音频会话恢复失败" error:error];
            }
            if (self->_keepAlive && !self->_keepAlive.isRunning) {
                NSError *restartError=nil;
                if (![self->_keepAlive start:&restartError]) {
                    [self logBackgroundFailure:@"后台音频恢复失败" error:restartError];
                }
            }
        }
    });
}
- (void)pressed:(UILongPressGestureRecognizer *)press {
    if (press.state==UIGestureRecognizerStateBegan && _player && !self.presentedViewController) {
        _panel.hidden=!_panel.hidden;[self updatePanel];
    }
}
- (void)hide { if (_player) _panel.hidden=YES; }
- (void)toggleSound {
    BOOL enabled=_panel.sendAudio.isOn;
    [_player setTransmitAudio:enabled];
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:@"studio.receiver.transmitAudio"];
    [self updatePanel];
}
- (void)toggleVirtual {
    _virtualOn=_panel.camera.isOn;
    if (!_player)return;
    _player.virtualCameraEnabled=_virtualOn;
    if (_virtualOn) [self prepareBackgroundExecution];
    else [self stopBackgroundExecution];
    [self updatePanel];
}
- (BOOL)lan {return _routes.selectedSegmentIndex==1;}
- (void)addressCopy {
    if(!self.lan || !_ip.length)return;
    UIPasteboard.generalPasteboard.string=_pc.length?_pc:_ip;
    [self note:@"已复制" detail:_pc.length?_pc:_ip];
}
- (void)selectRoute {
    if(_checking)return;
    if(_player && ![_sessionAccount isEqual:LMReceiverAccount.shared.accountID]){
        _routes.selectedSegmentIndex=1-_routes.selectedSegmentIndex;
        [self note:@"账户已变化" detail:@"原接收继续运行。如需切换方式，请停止后重新开始。"];return;
    }
    _lanHint=self.lan?LMPrepareLANAccess():nil;
    if(_player){
        if(self.lan && _pc.length && !LMIPv4(_pc)){
            _routes.selectedSegmentIndex=0;
            [self note:@"请核对电脑地址" detail:@"当前网络与保存的电脑地址不在同一网段。"];return;
        }
        [LMDiagnostics.shared beginRoute:self.lan?@"wifi":@"usb"];
        [(LMOBSReceiver *)_player.usb chooseRoute:self.lan?LMOBSLAN:LMOBSUSB port:_srtPort password:_srtSecret];
    }
    [self updatePanel];
}
- (void)configureSRT {
    if(self.presentedViewController || _checking)return;
    if(!self.lan){
        [self note:@"USB 直连" detail:@"用数据线连接并信任电脑。在电脑转发器中输入本页配对码。OBS 使用本机 SRT 地址，混音选择 AAC。配对码仅在当前连接有效。"];return;
    }
    _ip=LMIPv4(_pc);
    NSString *url=[NSString stringWithFormat:@"srt://%@:%lu?mode=%@&transtype=live&latency=%d",_pc.length?_pc:(_ip?:@"手机IP"),(unsigned long)_srtPort,_pc.length?@"listener":@"caller",LMSRTLatencyUS];
    if(_player){
        NSString *hint=[NSString stringWithFormat:@"遥控声音请使用新版电脑转发器。OBS 推到电脑本机\nsrt://127.0.0.1:9100?mode=caller&latency=120000&pkt_size=1316\n\n直接推到手机不支持遥控\n%@\n\n%@\n调整连接方式或端口前，请先停止接收。",url,_srtSecret.length?@"两端须使用同一个临时密码。":@"未设置密码，仅在可信网络使用。"];
        [self note:@"当前连接设置" detail:hint];return;
    }
    UIAlertController *a=[UIAlertController alertControllerWithTitle:@"局域网设置" message:@"使用电脑转发器遥控声音时，第三栏留空。若要手机主动直连 OBS，请填同一局域网的电脑 IPv4，并让 OBS 使用 listener 模式。密码仅保留到停止接收。" preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){
        f.text=@(self->_srtPort).stringValue;f.placeholder=@"SRT 端口 1024–65535";f.keyboardType=UIKeyboardTypeNumberPad;
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){
        f.secureTextEntry=YES;f.keyboardType=UIKeyboardTypeASCIICapable;
        f.text=self->_srtSecret;f.placeholder=@"可选密码 · 10–79 位字母或数字";
    }];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f){
        f.keyboardType=UIKeyboardTypeNumbersAndPunctuation;f.text=self->_pc;f.placeholder=@"电脑 IPv4 · 留空由电脑发起";
    }];
    __weak typeof(self) weak=self;
    __weak UIAlertController *dialog=a;
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
        typeof(self) owner=weak;if(!owner||owner->_player)return;
        NSArray<UITextField *> *fields=dialog.textFields;
        NSString *port=fields[0].text,*secret=fields[1].text,*pc=fields[2].text;
        NSInteger number=port.integerValue;
        if(number<1024 || number>65535 || ![port isEqual:@(number).stringValue] ||
           (secret.length && ![[NSPredicate predicateWithFormat:@"SELF MATCHES %@",@"[a-zA-Z0-9]{10,79}"] evaluateWithObject:secret]) ||
           (pc.length && !LMIPv4(pc))){
            [owner->_panel statusTitle:@"设置未保存" hint:@"请核对端口、密码长度和电脑的同网段 IPv4" state:3];return;
        }
        owner->_srtPort=number;owner->_srtSecret=[secret copy];owner->_pc=[pc copy];
        [owner selectRoute];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}
- (void)toggle {
    if(_player){[self finish:@"已停止接收"];return;}
    if(_checking || !_visible || self.presentedViewController)return;
    if(!LMReceiverAccount.shared.signedIn){[self account];return;}
    if(self.lan && _pc.length && !LMIPv4(_pc)){
        [self note:@"请核对电脑地址" detail:@"请在设置中填写当前同网段的电脑 IPv4，或留空。"];return;
    }
    _checking=YES;NSUInteger generation=++_generation;
    NSString *account=LMReceiverAccount.shared.accountID;
    [self updatePanel];
    __weak typeof(self) weak=self;
    [LMReceiverAccount.shared authorizeOutput:^(BOOL allowed,NSString *message){
        typeof(self) owner=weak;
        if(!owner || owner->_generation!=generation)return;
        owner->_checking=NO;[owner updatePanel];
        if(!owner->_visible||owner.presentedViewController||UIApplication.sharedApplication.applicationState!=UIApplicationStateActive)return;
        if(!allowed || !account.length || ![account isEqual:LMReceiverAccount.shared.accountID]){
            [owner note:@"未能开始接收" detail:message.length?message:@"请重新登录并确认设备输出权益"];return;
        }
        owner->_sessionAccount=account;[owner startAuthorized];
    }];
}
- (void)startAuthorized {
    _lanHint=self.lan?LMPrepareLANAccess():nil;
    NSError *error=nil;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    // Mixing avoids interrupting the camera/audio app that will be in front while
    // this app is feeding it through the virtual camera.
    if (![session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error] ||
        ![session setActive:YES error:&error]) {
        [self note:@"音频启动失败" detail:error.localizedDescription];return;
    }
    _previousIdle=UIApplication.sharedApplication.idleTimerDisabled;
    UIApplication.sharedApplication.idleTimerDisabled=YES;
    _player=[LMPlayer new];
    [_player setTransmitAudio:_panel.sendAudio.isOn];
    LMOBSReceiver *input=(LMOBSReceiver *)_player.usb;
    input.callerAddress=_pc;
    [input chooseRoute:self.lan?LMOBSLAN:LMOBSUSB port:_srtPort password:_srtSecret];
    [LMDiagnostics.shared beginRoute:self.lan?@"wifi":@"usb"];
    __weak LMOBSReceiver *weakInput=input;
    input.onInputEvent=^(NSString *event,int code){
        LMOBSReceiver *live=weakInput;
        if(live)[LMDiagnostics.shared record:event code:code snapshot:live.inputSnapshot];
    };
    _player.display.frame=self.view.bounds;
    [self.view.layer insertSublayer:_player.display atIndex:0];
    if(![_player start]){[self finish:_player.failure];return;}
    _player.virtualCameraEnabled=_virtualOn;
    if(_virtualOn)[self prepareBackgroundExecution];
    __weak typeof(self) weak=self;
    _refresh=[NSTimer scheduledTimerWithTimeInterval:.5 repeats:YES block:^(NSTimer *t){[weak updatePanel];}];
    [self updatePanel];
}
- (void)updatePanel {
    if(!_panel)return;
    if(_player.failure.length){[self finish:_player.failure];return;}
    if(_player && !_player.isVirtualCameraEnabled && _player.display.status==AVQueuedSampleBufferRenderingStatusFailed){
        [self finish:@"视频渲染失败，请重新连接"];return;
    }
    BOOL lan=self.lan,ready=LMReceiverAccount.shared.signedIn;
    LMOBSReceiver *input=(LMOBSReceiver *)_player.usb;
    NSDictionary *data=input.inputSnapshot;
    if(input)[LMDiagnostics.shared refreshSnapshot:data];
    [_panel displayRunning:_player!=nil busy:_checking ready:ready];
    if(_panel.hidden)return;
    if(lan){
        static CFTimeInterval lastAddressCheck;
        if(!_player || CACurrentMediaTime()-lastAddressCheck>=5){_ip=LMIPv4(_pc);lastAddressCheck=CACurrentMediaTime();}
        _panel.addressKey.text=_pc.length?@"电脑 IP":@"手机 IP";
        _panel.address.text=_pc.length?_pc:_ip?:@"未获取";
        _panel.portKey.text=@"SRT 端口";
        _panel.port.text=[NSString stringWithFormat:@"%@%lu",_srtSecret.length?@"有密码 · ":@"",(unsigned long)_srtPort];
        _panel.addressCopy.hidden=!_ip.length;
    }else{
        _panel.addressKey.text=@"连接方式";_panel.address.text=@"USB 数据线";
        _panel.portKey.text=@"配对码";_panel.port.text=input.pairCode.length?input.pairCode:input.authenticated?@"已配对":_player?@"等待配对":@"开始后显示";
        _panel.addressCopy.hidden=YES;
    }
    [_panel.settings setTitle:lan?@"  设置":@"  使用说明" forState:UIControlStateNormal];
    BOOL wantsAudio=_panel.sendAudio.isOn;
    BOOL remote=[data[@"audioRemote"] boolValue];
    BOOL confirmed=[data[@"audioConfirmed"] boolValue];
    BOOL video=[data[@"video"] boolValue],audio=wantsAudio && [data[@"audio"] boolValue];
    BOOL direct=video && !remote;
    _panel.sendAudio.enabled=!_checking;
    if(confirmed)
        _panel.audioControlHint.text=wantsAudio?@"电脑已允许发送声音":@"电脑已停发声音，画面继续";
    else if(remote)
        _panel.audioControlHint.text=wantsAudio?@"等待电脑确认开启":@"手机已静音，等待电脑停发";
    else if(direct)
        _panel.audioControlHint.text=wantsAudio?@"当前连接只支持手机静音，遥控需新版电脑转发器":@"仅手机静音，电脑仍可能发送声音";
    else if(lan && _pc.length)
        _panel.audioControlHint.text=@"遥控需电脑转发器连接手机，请留空电脑 IP";
    else
        _panel.audioControlHint.text=@"连接新版电脑转发器后生效";
    UIColor *muted=[UIColor colorWithRed:.67 green:.76 blue:.81 alpha:1];
    _panel.video.text=video?@"接收中":[data[@"videos"] integerValue]?@"已中断":@"未收到";
    _panel.audio.text=!wantsAudio?(confirmed?@"已停发":@"已静音"):
        audio?@"接收中":remote && !confirmed?@"待确认":[data[@"audios"] integerValue]?@"等待恢复":@"未收到";
    _panel.video.textColor=video?_panel.diagnostics.tintColor:muted;
    _panel.audio.textColor=audio?_panel.diagnostics.tintColor:muted;
    if(!_player){
        NSString *title=_checking?@"正在核验会员":lan?@"OBS 局域网接收":@"OBS USB 直连";
        NSString *hint=lan?(_lanHint?:(_pc.length?@"由手机发起连接，请先在电脑开启 SRT 监听":@"电脑和手机需连接同一局域网")):@"请使用数据线连接电脑，打开 OBS 转发器";
        [_panel statusTitle:title hint:hint state:0];return;
    }
    NSString *phase=data[@"phase"];
    NSString *title=lan?(_pc.length?@"正在连接电脑":@"等待 OBS 连接"):@"等待 USB 配对";
    NSString *hint=lan?(_lanHint?:(_pc.length?@"请确认电脑 OBS 已使用 listener 模式":@"请在电脑 OBS 中点击「开始直播」")):@"请在电脑转发器中输入配对码";
    NSInteger state=1;
    if([phase isEqual:@"connected"]){title=@"OBS 已连接";hint=@"等待 MPEG-TS 节目数据";}
    else if([phase isEqual:@"stream"]){title=@"已收到节目数据";hint=@"等待 H.264 视频关键帧";}
    else if([phase isEqual:@"retry"] || [phase isEqual:@"error"]){
        title=[phase isEqual:@"error"]?@"接收异常":@"正在重新连接";
        hint=[NSString stringWithFormat:@"最近错误 %d · 详情见连接诊断",[data[@"error"] intValue]];state=3;
    }else if([phase isEqual:@"receiving"]){
        title=video?(audio?@"音画接收中":@"已收到画面"):(audio?@"已收到声音":@"信号中断");
        hint=video&&audio?@"正在接收电脑 OBS 的实时画面和声音":video?@"等待 AAC 音频，请检查 OBS 混音轨":@"等待视频恢复";
        if(video && !wantsAudio){
            title=confirmed?@"仅画面传输中":@"画面接收中";
            hint=confirmed?@"电脑已停止向本机发送声音":remote?@"手机已静音，等待电脑确认":@"手机已静音，电脑停发未确认";
        }else if(video && remote && !confirmed && !audio)hint=@"正在确认电脑声音设置";
        if(lan && video && audio && [data[@"playoutMS"] intValue]>0){
            hint=[NSString stringWithFormat:@"音画共用时钟 · 播放缓冲目标 %@ 毫秒",data[@"playoutMS"]];
        }
        state=video && (audio || !wantsAudio)?2:1;
    }else if([data[@"retries"] integerValue]>0){
        hint=[NSString stringWithFormat:@"已重试 %@ 次 · 点「连接诊断」查看详情",data[@"retries"]];
    }
    [_panel statusTitle:title hint:hint state:state];
    NSString *report=_player.statistics;
    if([report containsString:@"系统虚拟摄像头 未启动"])_panel.tip.text=@"系统虚拟摄像头未启动，请检查输出状态";
    else if(_player.display.status==AVQueuedSampleBufferRenderingStatusFailed)_panel.tip.text=@"预览异常，接收仍在继续";
    else if(_virtualOn && !_suspension.isRunning && !_keepAlive.isRunning)_panel.tip.text=@"请保持应用在前台接收";
    else _panel.tip.text=@"三指长按 0.7 秒可再次打开面板";
}
- (void)finish:(NSString *)message {
    if(!_player)return;
    [_refresh invalidate];_refresh=nil;
    [LMDiagnostics.shared stop];
    [_player stop];[_player.display removeFromSuperlayer];_player=nil;
    [self stopBackgroundExecution];
    UIApplication.sharedApplication.idleTimerDisabled=_previousIdle;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
    _srtSecret=nil;_lanHint=nil;_sessionAccount=nil;
    _panel.hidden=NO;[self updatePanel];
    if(message.length)[_panel statusTitle:message hint:@"可在「连接诊断」查看接收记录" state:0];
}
@end
