#import "NSBundle+YTMU.h"
#import <dlfcn.h>

@implementation NSBundle (YTMusicUltimate)

+ (NSBundle *)ytmu_defaultBundle {
    static NSBundle *bundle = nil;
    static dispatch_once_t onceToken;

    dispatch_once(&onceToken, ^{
        // LiveContainer can load the tweak outside the guest app's bundle.
        Dl_info info = {0};
        if (dladdr(&onceToken, &info) && info.dli_fname) {
            NSString *directory = [NSString stringWithUTF8String:info.dli_fname].stringByDeletingLastPathComponent;
            bundle = [NSBundle bundleWithPath:[directory stringByAppendingPathComponent:@"YTMusicUltimate.bundle"]];
            if (bundle) return;
        }

        NSString *tweakBundlePath = [[NSBundle mainBundle] pathForResource:@"YTMusicUltimate" ofType:@"bundle"];
        NSString *rootlessBundlePath = ROOT_PATH_NS(@"/Library/Application Support/YTMusicUltimate.bundle");

        bundle = [NSBundle bundleWithPath:tweakBundlePath ?: rootlessBundlePath];
    });

    return bundle;
}

@end
