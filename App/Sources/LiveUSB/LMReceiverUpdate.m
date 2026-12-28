#import "LMReceiverUpdate.h"
#import "LMReceiverAccount.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *LMBytesDigest(NSData *bytes) {
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes,(CC_LONG)bytes.length,hash);
    NSMutableString *s=[NSMutableString string];
    for(size_t i=0;i<sizeof(hash);i++) [s appendFormat:@"%02x",hash[i]];
    return s;
}
static BOOL LMMatches(id value, NSString *re) {
    return [value isKindOfClass:NSString.class] && [value length]<=160 &&
        [[NSPredicate predicateWithFormat:@"SELF MATCHES %@",re] evaluateWithObject:value];
}
static BOOL LMIntRange(id value, NSInteger limit) {
    return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value)!=CFBooleanGetTypeID() &&
           [value integerValue]>0 && [value integerValue]<=limit && [value doubleValue]==[value integerValue];
}
static void LMNotice(UIViewController *parent,NSString *title,NSString *message) {
    if(!parent.viewIfLoaded.window || parent.presentedViewController)return;
    UIAlertController *a=[UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
    [parent presentViewController:a animated:YES completion:nil];
}
static UIAlertController *LMBusy(UIViewController *parent,NSString *title) {
    UIAlertController *a=[UIAlertController alertControllerWithTitle:title message:@"请稍候…" preferredStyle:UIAlertControllerStyleAlert];
    [parent presentViewController:a animated:NO completion:nil];
    return a;
}
@implementation LMReceiverUpdate
+ (void)download:(NSDictionary *)info from:(UIViewController *)parent account:(NSString *)account {
    LMReceiverAccount *auth=LMReceiverAccount.shared;
    if(![auth.accountID isEqual:account] || !auth.signedIn || !parent.viewIfLoaded.window)return;
    UIAlertController *busy=LMBusy(parent,@"正在下载更新");
    [auth fetchPackageForBuild:[info[@"build"] integerValue] completion:^(NSData *data, NSString *message){
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY,0),^{
            NSURL *file=nil;
            NSString *error=message.length?message:@"请检查网络后重新检查更新";
            if(data.length){
                error=@"文件大小或校验值不符，已停止更新";
                if(data.length==[info[@"bytes"] unsignedIntegerValue] && data.length>=4 &&
                   !memcmp(data.bytes,"PK\003\004",4) && [LMBytesDigest(data) isEqual:info[@"sha256"]]){
                    NSURL *base=[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
                    NSString *name=[NSString stringWithFormat:@"直播大师-%@-%@.ipa",info[@"version"],NSUUID.UUID.UUIDString];
                    NSURL *url=[base URLByAppendingPathComponent:name];
                    if([data writeToURL:url options:NSDataWritingAtomic|NSDataWritingFileProtectionComplete error:nil]) file=url;
                    else error=@"无法保存更新包，请检查手机存储空间";
                }
            }
            dispatch_async(dispatch_get_main_queue(),^{
                [busy dismissViewControllerAnimated:NO completion:^{
                    if(!parent.viewIfLoaded.window || ![auth.accountID isEqual:account] || !auth.signedIn || parent.presentedViewController){
                        if(file)[NSFileManager.defaultManager removeItemAtURL:file error:nil];
                        return;
                    }
                    if(!file){LMNotice(parent,@"更新未完成",error);return;}
                    UIActivityViewController *share=[[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
                    share.popoverPresentationController.sourceView=parent.view;
                    share.popoverPresentationController.sourceRect=CGRectMake(CGRectGetMidX(parent.view.bounds),CGRectGetMidY(parent.view.bounds),1,1);
                    share.completionWithItemsHandler=^(UIActivityType type,BOOL done,NSArray *items,NSError *err){
                        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
                    };
                    [parent presentViewController:share animated:YES completion:nil];
                }];
            });
        });
    }];
}
+ (void)checkFrom:(UIViewController *)parent {
    if(parent.presentedViewController || !parent.viewIfLoaded.window)return;
    LMReceiverAccount *auth=LMReceiverAccount.shared;
    if(!auth.signedIn){LMNotice(parent,@"请先登录",@"登录直播大师账户后可检查更新");return;}
    NSString *account=auth.accountID;
    UIAlertController *busy=LMBusy(parent,@"正在检查更新");
    [auth fetchUpdate:^(NSDictionary *info,NSString *message){
        [busy dismissViewControllerAnimated:NO completion:^{
            if(!parent.viewIfLoaded.window || parent.presentedViewController)return;
            if(!info || ![auth.accountID isEqual:account]){LMNotice(parent,@"暂时无法检查更新",message);return;}
            NSBundle *b=NSBundle.mainBundle;
            if(![b.bundleIdentifier isEqual:info[@"bundle"]] ||
               !LMIntRange(info[@"build"],INT_MAX) || !LMIntRange(info[@"bytes"],32*1024*1024) ||
               !LMMatches(info[@"version"],@"[0-9]{1,5}[.][0-9]{1,5}[.][0-9]{1,5}") ||
               !LMMatches(info[@"sha256"],@"[a-f0-9]{64}") ||
               ![info[@"notes"] isKindOfClass:NSString.class] || [info[@"notes"] length]>1500) {
                LMNotice(parent,@"更新信息无效",@"请稍后重试");return;
            }
            if([info[@"build"] integerValue]<=[[b objectForInfoDictionaryKey:@"CFBundleVersion"] integerValue] ||
               [info[@"version"] compare:[b objectForInfoDictionaryKey:@"CFBundleShortVersionString"] options:NSNumericSearch]==NSOrderedAscending){
                LMNotice(parent,@"已是最新版本",[b objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);return;
            }
            NSString *body=[NSString stringWithFormat:@"%@\n\n%.1f MB · 下载并校验后，请在分享菜单中选择安装工具。接收期间请先结束本场再更新。",info[@"notes"],[info[@"bytes"] doubleValue]/1048576.0];
            UIAlertController *alert=[UIAlertController alertControllerWithTitle:[@"发现新版本 " stringByAppendingString:info[@"version"]] message:body preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"下载更新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
                dispatch_async(dispatch_get_main_queue(),^{[self download:info from:parent account:account];});
            }]];
            [parent presentViewController:alert animated:YES completion:nil];
        }];
    }];
}
@end
