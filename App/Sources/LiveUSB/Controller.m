#import "include/LiveUSB.h"
#import "Player.h"
#import "LMOBSReceiver.h"
#import "LMBackgroundAudioKeepAlive.h"
#import "LMSuspensionAssertion.h"

@interface LMUSBPlayerViewController ()
- (UIButton *)button:(NSString *)name selector:(SEL)action;
- (void)updateVirtualButton;
- (void)logBackgroundFailure:(NSString *)what error:(NSError *)error;
- (void)stopBackgroundExecution;
- (void)prepareBackgroundExecution;
- (NSString *)backgroundStatus;
- (void)inactive:(NSNotification *)note;
- (void)active:(NSNotification *)note;
- (void)interrupted:(NSNotification *)note;
- (void)pressed:(UILongPressGestureRecognizer *)press;
- (void)hide;
- (void)toggleVirtual;
- (void)toggle;
- (void)updatePanel;
- (void)finish:(NSString *)message;
@end

@implementation LMUSBPlayerViewController {
    LMPlayer *_player;
    UIStackView *_panel;
    UISegmentedControl *_routes;
    UIButton *_obsSetup;
    NSString *_srtSecret;
    NSUInteger _srtPort;
    UILabel *_stats;
    UIButton *_toggle;
    UIButton *_virtualToggle;
    NSTimer *_refresh;
    BOOL _visible;
    BOOL _previousIdle;
    BOOL _virtualOn;
    LMBackgroundAudioKeepAlive *_keepAlive;
    LMSuspensionAssertion *_suspension;
    NSString *_assertionFailure;
    NSString *_keepAliveFailure;
}
- (UIButton *)button:(NSString *)name selector:(SEL)action {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:name forState:UIControlStateNormal];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor=UIColor.blackColor;
    self.overrideUserInterfaceStyle=UIUserInterfaceStyleDark;
    _virtualOn=YES;
    UILongPressGestureRecognizer *press=[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(pressed:)];
    press.numberOfTouchesRequired=3;
    press.minimumPressDuration=0.7;
    press.allowableMovement=24;
    press.cancelsTouchesInView=NO;
    [self.view addGestureRecognizer:press];
    _stats=[UILabel new];_stats.textColor=UIColor.whiteColor;
    _stats.font=[UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
    _stats.numberOfLines=0;_stats.textAlignment=NSTextAlignmentCenter;
    _stats.text=@"选择 OBS 连接方式，再开始接收";
    UILabel *title=[UILabel new];title.text=@"VCamUSB  /  OBS 画面与声音";
    title.font=[UIFont boldSystemFontOfSize:18];title.textAlignment=NSTextAlignmentCenter;title.numberOfLines=0;
    _toggle=[self button:@"开始接收" selector:@selector(toggle)];
    _virtualToggle=[self button:@"" selector:@selector(toggleVirtual)];
    [self updateVirtualButton];
    UIButton *hide=[self button:@"收起 · 三指长按 0.7 秒唤出" selector:@selector(hide)];
    _srtPort=9000;
    _routes=[[UISegmentedControl alloc] initWithItems:@[@"OBS · USB",@"OBS · 局域网"]];
    _routes.selectedSegmentIndex=0;
    [_routes addTarget:self action:@selector(selectRoute) forControlEvents:UIControlEventValueChanged];
    _obsSetup=[self button:@"局域网设置 · 9000" selector:@selector(configureSRT)];
    _panel=[[UIStackView alloc] initWithArrangedSubviews:@[title,_routes,_stats,_obsSetup,_toggle,_virtualToggle,hide]];
    _panel.axis=UILayoutConstraintAxisVertical;_panel.spacing=6;
    _panel.backgroundColor=[UIColor colorWithWhite:0.09 alpha:0.94];
    _panel.layer.cornerRadius=18;
    _panel.layoutMarginsRelativeArrangement=YES;
    _panel.layoutMargins=UIEdgeInsetsMake(18,12,12,12);
    _panel.translatesAutoresizingMaskIntoConstraints=NO;
    [self.view addSubview:_panel];
    NSLayoutConstraint *width=[_panel.widthAnchor constraintEqualToConstant:355];width.priority=UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[width,
        [_panel.widthAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.widthAnchor constant:-24],
        [_panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]]];
    NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(inactive:) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(active:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:self selector:@selector(interrupted:) name:AVAudioSessionInterruptionNotification object:nil];
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if (_refresh) [_refresh invalidate];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews]; _player.display.frame=self.view.bounds;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];_visible=YES;
}
- (void)viewWillDisappear:(BOOL)animated {
    _visible=NO;[self finish:@"已停止"];[super viewWillDisappear:animated];
}
- (void)updateVirtualButton {
    [_virtualToggle setTitle:_virtualOn?@"系统虚拟摄像头：开":@"系统虚拟摄像头：关"
                    forState:UIControlStateNormal];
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
    if (!_player) return;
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
    if (press.state==UIGestureRecognizerStateBegan && _player) _panel.hidden=!_panel.hidden;
}
- (void)hide { if (_player) _panel.hidden=YES; }
- (void)toggleVirtual {
    _virtualOn=!_virtualOn;
    [self updateVirtualButton];
    if (!_player) return;
    _player.virtualCameraEnabled=_virtualOn;
    if (_virtualOn) [self prepareBackgroundExecution];
    else [self stopBackgroundExecution];
    [self updatePanel];
}
- (void)selectRoute {
    if(!_player){
        _stats.text=_routes.selectedSegmentIndex?@"点击开始后等待 OBS 局域网连接":@"点击开始后使用电脑转发器配对";
        return;
    }
    LMOBSReceiver *input=(LMOBSReceiver *)_player.usb;
    [input chooseRoute:_routes.selectedSegmentIndex?LMOBSLAN:LMOBSUSB port:_srtPort password:_srtSecret];
    [self updatePanel];
}
- (void)configureSRT {
    if(_player || self.presentedViewController)return;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"OBS 局域网接收"
        message:@"端口 1024–65535。临时密码可留空，仅在可信网络测试。"
        preferredStyle:UIAlertControllerStyleAlert];
    NSString *port=@(_srtPort).stringValue;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f){
        f.text=port; f.keyboardType=UIKeyboardTypeNumberPad;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *f){
        f.secureTextEntry=YES; f.keyboardType=UIKeyboardTypeASCIICapable;
        f.placeholder=@"临时密码 · 10–79 位英文字母或数字";
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weak=self;
    __weak UIAlertController *dialog=alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action){
        typeof(self) owner=weak;
        if(!owner || owner->_player)return;
        NSString *value=dialog.textFields.firstObject.text;
        NSString *secret=dialog.textFields.lastObject.text;
        NSInteger number=value.integerValue;
        if(number<1024 || number>65535 || ![value isEqualToString:@(number).stringValue] ||
           (secret.length && ![[NSPredicate predicateWithFormat:@"SELF MATCHES %@",@"[a-zA-Z0-9]{10,79}"] evaluateWithObject:secret])){
            owner->_stats.text=@"端口或密码格式有误，已保留原设置";return;
        }
        owner->_srtPort=number; owner->_srtSecret=[secret copy];
        [owner->_obsSetup setTitle:[NSString stringWithFormat:@"局域网设置 · %@ · %@",value,secret.length?@"有密码":@"无密码"]
                           forState:UIControlStateNormal];
        [owner selectRoute];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)toggle {
    if (_player) {[self finish:@"已停止"];return;}
    if (!_visible || UIApplication.sharedApplication.applicationState!=UIApplicationStateActive) return;
    NSError *error=nil;
    AVAudioSession *session=AVAudioSession.sharedInstance;
    // Mixing avoids interrupting the camera/audio app that will be in front while
    // this app is feeding it through the virtual camera.
    if (![session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error] ||
        ![session setActive:YES error:&error]) {
        _stats.text=error.localizedDescription;return;
    }
    _previousIdle=UIApplication.sharedApplication.idleTimerDisabled;
    UIApplication.sharedApplication.idleTimerDisabled=YES;
    _player=[LMPlayer new];
    _obsSetup.hidden=YES;
    [(LMOBSReceiver *)_player.usb chooseRoute:_routes.selectedSegmentIndex?LMOBSLAN:LMOBSUSB
                                         port:_srtPort password:_srtSecret];
    _player.display.frame=self.view.bounds;
    [self.view.layer insertSublayer:_player.display atIndex:0];
    if (![_player start]) {[self finish:_player.failure];return;}
    _player.virtualCameraEnabled=_virtualOn;
    if (_virtualOn) [self prepareBackgroundExecution];
    [_toggle setTitle:@"停止接收" forState:UIControlStateNormal];
    __weak LMUSBPlayerViewController *weak=self;
    _refresh=[NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t){[weak updatePanel];}];
    [self updatePanel];
}
- (void)updatePanel {
    if (!_player)return;
    if (_player.failure.length) {[self finish:_player.failure];return;}
    if (!_player.isVirtualCameraEnabled && _player.display.status==AVQueuedSampleBufferRenderingStatusFailed) {
        [self finish:@"视频渲染失败，请重新连接"];return;
    }
    NSMutableString *text=[[_player statistics] mutableCopy];
    NSString *background=[self backgroundStatus];
    if (background.length) [text appendFormat:@"\n%@",background];
    if (_player.isVirtualCameraEnabled && _player.display.status==AVQueuedSampleBufferRenderingStatusFailed) {
        [text appendString:@"\n前台预览异常，虚拟摄像头通道仍继续接收"];
    }
    _stats.text=text;
}
- (void)finish:(NSString *)message {
    if (!_player)return;
    [_refresh invalidate];_refresh=nil;
    [_player stop];[_player.display removeFromSuperlayer];_player=nil;
    [self stopBackgroundExecution];
    UIApplication.sharedApplication.idleTimerDisabled=_previousIdle;
    [AVAudioSession.sharedInstance setActive:NO withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:NULL];
    _srtSecret=nil;_obsSetup.hidden=NO;
    [_obsSetup setTitle:[NSString stringWithFormat:@"局域网设置 · %lu",(unsigned long)_srtPort] forState:UIControlStateNormal];
    _stats.text=message;_panel.hidden=NO;
    [_toggle setTitle:@"重新接收" forState:UIControlStateNormal];
}
@end
