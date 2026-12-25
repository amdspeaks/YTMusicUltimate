#import "GOOHUDMessageAction.h"

@interface YTMToastController : NSObject
- (void)showMessage:(NSString *)message;
- (void)showMessage:(NSString *)message action:(id)action infoType:(NSInteger)infoType duration:(NSTimeInterval)duration;
- (void)showMessage:(NSString *)message HUDMessageAction:(GOOHUDMessageAction *)action infoType:(int)infoType duration:(CGFloat)duration;
@end
