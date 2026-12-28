#import <UIKit/UIKit.h>
@interface LMReceiverPanel : UIScrollView
@property(nonatomic,strong) UISegmentedControl *routes;
@property(nonatomic,strong) UIButton *account,*diagnostics,*settings,*addressCopy,*toggle,*collapse;
@property(nonatomic,strong) UISwitch *camera,*sendAudio;
@property(nonatomic,strong) UILabel *audioControlHint;
@property(nonatomic,strong) UILabel *status,*detail,*addressKey,*address,*portKey,*port,*video,*audio,*tip;
- (void)displayRunning:(BOOL)running busy:(BOOL)busy ready:(BOOL)ready;
- (void)statusTitle:(NSString *)title hint:(NSString *)hint state:(NSInteger)state;
@end
