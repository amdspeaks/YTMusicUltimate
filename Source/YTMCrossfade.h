#import <Foundation/Foundation.h>

BOOL YTMUCrossfadeAvailable(void);
BOOL YTMUCrossfadeEnabled(void);
NSInteger YTMUCrossfadeDuration(void);
void YTMUSetCrossfadeEnabled(BOOL enabled);
void YTMUSetCrossfadeDuration(NSInteger seconds);
BOOL YTMUCrossfadeQueueEnabled(void);
NSString *YTMUCrossfadeStatus(void);
void YTMURefreshQueueAfterFadeOff(void);

NSString *YTMUCrossfadeReport(void);
