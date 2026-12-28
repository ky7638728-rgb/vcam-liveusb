#import "LMReceiverPanel.h"

static UIColor *Ink(unsigned c) {
    return [UIColor colorWithRed:((c>>16)&255)/255.0 green:((c>>8)&255)/255.0 blue:(c&255)/255.0 alpha:1];
}
static UIColor *Mint(void){return Ink(0x81e4d9);}
static UILabel *Text(NSString *string,CGFloat size,CGFloat weight,UIColor *color){
    UILabel *l=[UILabel new];l.text=string;l.textColor=color;
    l.font=[UIFont systemFontOfSize:size weight:weight];l.numberOfLines=0;return l;
}
static UIStackView *Group(NSArray *children,BOOL vertical,CGFloat gap) {
    UIStackView *v=[[UIStackView alloc] initWithArrangedSubviews:children];
    v.axis=vertical?UILayoutConstraintAxisVertical:UILayoutConstraintAxisHorizontal;
    v.alignment=vertical?UIStackViewAlignmentFill:UIStackViewAlignmentCenter;
    v.spacing=gap;
    return v;
}
static void Inset(UIStackView *stack,CGFloat x,CGFloat y) {
    stack.layoutMarginsRelativeArrangement=YES;
    stack.insetsLayoutMarginsFromSafeArea=NO;
    stack.layoutMargins=UIEdgeInsetsMake(y,x,y,x);
}
static void Panel(UIView *v) {
    v.backgroundColor=Ink(0x122330);v.layer.cornerRadius=16;v.layer.cornerCurve=kCACornerCurveContinuous;
    v.layer.borderWidth=1;v.layer.borderColor=Ink(0x284859).CGColor;v.clipsToBounds=YES;
}
static UIView *Line(void){
    UIView *v=[UIView new];v.backgroundColor=Ink(0x294350);
    [v.heightAnchor constraintEqualToConstant:1.0/UIScreen.mainScreen.scale].active=YES;
    return v;
}
static UIImage *Symbol(NSString *name,CGFloat size){
    return [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightMedium]];
}
static UIButton *Button(NSString *text,NSString *icon,CGFloat size){
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];b.tintColor=Mint();
    b.titleLabel.font=[UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    b.titleLabel.adjustsFontSizeToFitWidth=YES;b.titleLabel.minimumScaleFactor=.78;
    [b setTitle:text forState:UIControlStateNormal];
    if(icon)[b setImage:Symbol(icon,size-1) forState:UIControlStateNormal];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    return b;
}
static UIView *Flex(void){
    UIView *f=[UIView new];[f setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];return f;
}
static UIStackView *TitleRow(NSString *title,UIButton *b) {
    UILabel *label=Text(title,18,UIFontWeightSemibold,Ink(0xF1F8FC));
    UIStackView *row=Group(b?@[label,Flex(),b]:@[label],NO,4);
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    return row;
}
static UIStackView *Field(UILabel *name,UILabel *value,UIButton *copy){
    value.font=[UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightSemibold];
    value.textAlignment=NSTextAlignmentRight;
    value.numberOfLines=1;value.adjustsFontSizeToFitWidth=YES;value.minimumScaleFactor=.7;
    [name setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [value setContentHuggingPriority:200 forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *row=Group(copy?@[name,value,copy]:@[name,value],NO,8);
    [row.heightAnchor constraintGreaterThanOrEqualToConstant:46].active=YES;
    return row;
}
static UIStackView *Signal(NSString *name,NSString *icon,UILabel *detail) {
    UIImageView *v=[[UIImageView alloc] initWithImage:Symbol(icon,22)];
    v.contentMode=UIViewContentModeScaleAspectFit;v.tintColor=Mint();
    [v.widthAnchor constraintEqualToConstant:28].active=YES;
    UIStackView *group=Group(@[v,Group(@[Text(name,16,UIFontWeightSemibold,UIColor.whiteColor),detail],YES,3)],NO,11);
    Inset(group,14,12);
    return group;
}
static UIImage *TabImage(NSString *title,NSString *icon){
    UIGraphicsImageRenderer *render=[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(116,32)];
    UIImage *img=[render imageWithActions:^(UIGraphicsImageRendererContext *ctx){
        NSDictionary *style=@{NSFontAttributeName:[UIFont systemFontOfSize:16 weight:UIFontWeightSemibold],NSForegroundColorAttributeName:UIColor.blackColor};
        CGSize text=[title sizeWithAttributes:style];
        CGFloat left=(116-text.width-29)/2;
        [(Symbol(icon,17) ?: Symbol(@"cable.connector",17)) drawInRect:CGRectMake(left,7,22,18)];
        [title drawAtPoint:CGPointMake(left+29,(32-text.height)/2) withAttributes:style];
    }];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

@interface LMConnectionArt : UIView
@property(nonatomic) BOOL connected;
@end
@implementation LMConnectionArt
- (void)drawRect:(CGRect)rect {
    CGFloat w=self.bounds.size.width,h=self.bounds.size.height;
    CGContextRef ctx=UIGraphicsGetCurrentContext();
    CGContextSaveGState(ctx);
    CGFloat s=MIN(1,w/305);
    CGContextTranslateCTM(ctx,w*.5,h*.5);
    CGContextScaleCTM(ctx,s,s);
    for(int k=0;k<3;k++){
        [[Mint() colorWithAlphaComponent:.15-.038*k] setStroke];
        for(int side=-1;side<=1;side+=2){
            CGFloat angle=side<0?M_PI:0;
            UIBezierPath *arc=[UIBezierPath bezierPathWithArcCenter:CGPointMake(side*57,0) radius:66+13*k startAngle:angle-.6 endAngle:angle+.6 clockwise:YES];
            arc.lineWidth=1.4;[arc stroke];
        }
    }
    [[Symbol(@"display",56) imageWithTintColor:Ink(0xd1efef) renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:CGRectMake(-102,-29,72,60)];
    [[Symbol(@"waveform",26) imageWithTintColor:Mint() renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:CGRectMake(-79,-15,26,21)];
    [[Symbol(@"iphone",53) imageWithTintColor:Ink(0xd1efef) renderingMode:UIImageRenderingModeAlwaysOriginal] drawInRect:CGRectMake(49,-30,31,60)];
    for(int i=0;i<6;i++){
        [[Mint() colorWithAlphaComponent:_connected?1:.99-.13*i] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(-20+i*11,-5,4.7,4.7)] fill];
    }
    CGContextRestoreGState(ctx);
}
@end

@implementation LMReceiverPanel {
    UIView *_dot;
    LMConnectionArt *_art;
    CAGradientLayer *_fade;
    UIView *_hero;
    NSInteger _actionMode;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if(!(self=[super initWithFrame:frame]))return nil;
    _actionMode=-1;
    self.backgroundColor=Ink(0x09151F);
    self.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;
    self.showsVerticalScrollIndicator=NO;
    self.delaysContentTouches=NO;
    UIColor *white=Ink(0xf0f7fb),*muted=Ink(0xb0c3ce);
    UILabel *title=Text(@"电脑音画",25,UIFontWeightBold,white);
    title.numberOfLines=1;title.adjustsFontSizeToFitWidth=YES;title.minimumScaleFactor=.75;
    UIView *ring=[UIView new];ring.layer.cornerRadius=7.5;ring.layer.borderWidth=3;ring.layer.borderColor=white.CGColor;
    ring.transform=CGAffineTransformMakeRotation(-.51);
    [ring.widthAnchor constraintEqualToConstant:27].active=YES;
    [ring.heightAnchor constraintEqualToConstant:15].active=YES;
    _diagnostics=Button(@"  连接诊断",@"waveform.path.ecg",15);
    _account=Button(@"",@"person.crop.circle",24);_account.accessibilityLabel=@"账户与更新";
    [_account.widthAnchor constraintEqualToConstant:42].active=YES;
    UIStackView *header=Group(@[ring,title,Flex(),_diagnostics,_account],NO,7);

    _routes=[[UISegmentedControl alloc] initWithItems:@[TabImage(@"USB 直连",@"cable.connector"),TabImage(@"局域网",@"wifi")]];
    _routes.selectedSegmentTintColor=Mint();_routes.backgroundColor=Ink(0x152936);
    _routes.selectedSegmentIndex=1;
    _routes.tintColor=white;
    [_routes setTitleTextAttributes:@{NSForegroundColorAttributeName:white} forState:UIControlStateNormal];
    [_routes setTitleTextAttributes:@{NSForegroundColorAttributeName:Ink(0x082029)} forState:UIControlStateSelected];
    [_routes.heightAnchor constraintEqualToConstant:46].active=YES;
    _routes.accessibilityLabel=@"连接方式，左侧 USB 直连，右侧局域网";
    _art=[LMConnectionArt new];_art.backgroundColor=UIColor.clearColor;_art.opaque=NO;
    [_art.heightAnchor constraintEqualToConstant:80].active=YES;
    _dot=[UIView new];_dot.layer.cornerRadius=5;
    [_dot.widthAnchor constraintEqualToConstant:10].active=YES;
    [_dot.heightAnchor constraintEqualToConstant:10].active=YES;
    _status=Text(@"",21,UIFontWeightBold,white);_status.textAlignment=NSTextAlignmentCenter;
    _detail=Text(@"",14,UIFontWeightRegular,muted);_detail.textAlignment=NSTextAlignmentCenter;
    UIView *left=Flex(),*right=Flex();
    UIStackView *statusRow=Group(@[left,_dot,_status,right],NO,8);
    [left.widthAnchor constraintEqualToAnchor:right.widthAnchor].active=YES;
    UIStackView *hero=Group(@[_art,statusRow,_detail],YES,7);_hero=hero;
    Panel(hero);Inset(hero,14,15);
    _fade=[CAGradientLayer layer];_fade.colors=@[(id)Ink(0x103F44).CGColor,(id)Ink(0x10232f).CGColor];
    _fade.startPoint=CGPointMake(0,0);_fade.endPoint=CGPointMake(.95,1);
    [hero.layer insertSublayer:_fade atIndex:0];
    _settings=Button(@"  设置",@"slider.horizontal.3",15);
    UIStackView *linkHeader=TitleRow(@"连接信息",_settings);
    _addressKey=Text(@"手机 IP",16,UIFontWeightRegular,white);
    _address=Text(@"",16,UIFontWeightSemibold,white);
    _portKey=Text(@"SRT 端口",16,UIFontWeightRegular,white);
    _port=Text(@"9000",16,UIFontWeightSemibold,white);
    _addressCopy=Button(@"",@"doc.on.doc",17);_addressCopy.accessibilityLabel=@"复制地址";
    [_addressCopy.widthAnchor constraintEqualToConstant:34].active=YES;
    UIStackView *link=Group(@[Field(_addressKey,_address,_addressCopy),Line(),Field(_portKey,_port,nil)],YES,0);
    Inset(link,16,0);Panel(link);
    _video=Text(@"未收到",14,UIFontWeightRegular,muted);
    _audio=Text(@"未收到",14,UIFontWeightRegular,muted);
    UIStackView *signals=Group(@[Signal(@"画面",@"video",_video),Signal(@"声音",@"speaker.wave.2",_audio)],NO,0);
    signals.distribution=UIStackViewDistributionFillEqually;
    UIView *split=[UIView new];split.backgroundColor=Ink(0x294350);[signals addSubview:split];
    split.translatesAutoresizingMaskIntoConstraints=NO;
    [NSLayoutConstraint activateConstraints:@[[split.centerXAnchor constraintEqualToAnchor:signals.centerXAnchor],[split.widthAnchor constraintEqualToConstant:1],[split.topAnchor constraintEqualToAnchor:signals.topAnchor constant:12],[split.bottomAnchor constraintEqualToAnchor:signals.bottomAnchor constant:-12]]];
    _camera=[UISwitch new];_camera.onTintColor=Mint();_camera.accessibilityLabel=@"系统虚拟摄像头";
    UIStackView *cam=Group(@[Text(@"系统虚拟摄像头",16,UIFontWeightRegular,white),Flex(),_camera],NO,5);
    Inset(cam,16,10);
    _sendAudio=[UISwitch new];_sendAudio.onTintColor=Mint();
    _sendAudio.accessibilityLabel=@"传输声音";
    _sendAudio.accessibilityHint=@"控制电脑转发器是否向手机发送声音，画面继续传输";
    _audioControlHint=Text(@"连接电脑转发器后生效",13,UIFontWeightRegular,muted);
    UIStackView *soundText=Group(@[Text(@"传输声音",16,UIFontWeightRegular,white),_audioControlHint],YES,3);
    [soundText setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [_sendAudio setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *sound=Group(@[soundText,_sendAudio],NO,12);
    Inset(sound,16,10);
    UIStackView *av=Group(@[signals,Line(),sound,Line(),cam],YES,0);Panel(av);
    _toggle=Button(@"开始接收",nil,17);_collapse=Button(@"  收起面板",@"chevron.down",17);
    for(UIButton *b in @[_toggle,_collapse]){
        b.layer.cornerRadius=13;b.layer.cornerCurve=kCACornerCurveContinuous;
        [b.heightAnchor constraintEqualToConstant:51].active=YES;
    }
    _collapse.backgroundColor=Mint();_collapse.tintColor=Ink(0x062127);
    UIStackView *actions=Group(@[_toggle,_collapse],NO,11);
    actions.distribution=UIStackViewDistributionFillEqually;
    _tip=Text(@"",13,UIFontWeightRegular,muted);_tip.textAlignment=NSTextAlignmentCenter;
    UIStackView *sigHeader=TitleRow(@"音画状态",nil);
    UIStackView *stack=Group(@[header,_routes,hero,linkHeader,link,sigHeader,av,actions,_tip],YES,10);
    [stack setCustomSpacing:14 afterView:_routes];[stack setCustomSpacing:3 afterView:linkHeader];
    [stack setCustomSpacing:3 afterView:sigHeader];[stack setCustomSpacing:16 afterView:av];
    [self addSubview:stack];stack.translatesAutoresizingMaskIntoConstraints=NO;
    NSLayoutConstraint *width=[stack.widthAnchor constraintEqualToAnchor:self.frameLayoutGuide.widthAnchor constant:-34];width.priority=999;
    [NSLayoutConstraint activateConstraints:@[
        [self.contentLayoutGuide.widthAnchor constraintEqualToAnchor:self.frameLayoutGuide.widthAnchor],
        [stack.centerXAnchor constraintEqualToAnchor:self.contentLayoutGuide.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.contentLayoutGuide.topAnchor constant:6],
        [stack.bottomAnchor constraintEqualToAnchor:self.contentLayoutGuide.bottomAnchor constant:-15],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:530],width]];
    [self displayRunning:NO busy:NO ready:NO];
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];[CATransaction setDisableActions:YES];_fade.frame=_hero.bounds;[CATransaction commit];
}
- (void)displayRunning:(BOOL)running busy:(BOOL)busy ready:(BOOL)ready {
    NSInteger mode=running?3:(busy?2:(ready?1:0));if(_actionMode==mode)return;_actionMode=mode;
    _routes.enabled=!busy;_settings.enabled=!busy;_toggle.enabled=!busy;
    _collapse.hidden=!running;
    [_toggle setImage:Symbol(running?@"stop.fill":@"play.fill",14) forState:UIControlStateNormal];
    [_toggle setTitle:running?@"  停止接收":busy?@"  正在核验会员…":ready?@"  开始接收":@"  登录直播大师" forState:UIControlStateNormal];
    _toggle.backgroundColor=running?Ink(0x34242e):Mint();
    _toggle.tintColor=running?Ink(0xff8688):Ink(0x062127);
    _toggle.layer.borderWidth=running?1:0;_toggle.layer.borderColor=Ink(0x77505B).CGColor;
    _tip.text=running?@"三指长按 0.7 秒可再次打开面板":@"点右上角头像管理会员和检查更新";
}
- (void)statusTitle:(NSString *)title hint:(NSString *)hint state:(NSInteger)state {
    _status.text=title;_detail.text=hint;
    _dot.backgroundColor=state==2?Mint():state==3?Ink(0xff8888):state==1?Ink(0xffb34e):Ink(0x93a9b8);
    if(_art.connected!=(state==2)){_art.connected=state==2;[_art setNeedsDisplay];}
}
@end
