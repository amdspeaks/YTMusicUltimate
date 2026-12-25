#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// Native crossfade preferences checked against YouTube Music 9.31.4 and 9.51.1.
@protocol MusicPreferences
- (BOOL)boolForKey:(NSString *)key;
- (void)setBool:(BOOL)value forKey:(NSString *)key;
- (long long)crossfadeDuration;
- (void)setCrossfadeDuration:(long long)seconds;
- (void)setCrossfadeEnabled:(BOOL)enabled;
@end

static BOOL (*originalEnabled)(id, SEL);
static NSString *const initializedKey = @"LocalCrossfade.Initialized.v1";

static BOOL crossfadeAvailable(id self, SEL cmd) {
    return YES;
}

static BOOL readEnabled(id<MusicPreferences> prefs, SEL cmd) {
    @synchronized (prefs) {
        if (![prefs boolForKey:initializedKey]) {
            // Mark first so a synchronous callback cannot initialize twice.
            [prefs setBool:YES forKey:initializedKey];
            if ([prefs crossfadeDuration] <= 0) {
                [prefs setCrossfadeDuration:5];
            }
            [prefs setCrossfadeEnabled:YES];
        }
    }
    return originalEnabled(prefs, cmd);
}

static Method boolGetter(Class cls, SEL sel) {
    Method method = class_getInstanceMethod(cls, sel);
    char type[8] = {0};
    if (method) method_getReturnType(method, type, sizeof(type));
    return method && method_getNumberOfArguments(method) == 2 &&
           type[0] == @encode(BOOL)[0] ? method : NULL;
}

__attribute__((constructor))
static void enableNativeCrossfade(void) {
    Class config = objc_getClass("YTColdConfig");
    Class prefs = objc_getClass("YTUserDefaults");
    Method appFlag = boolGetter(config, sel_registerName("musicPlaybackClientConfigIosEnableCrossfade"));
    Method playerFlag = boolGetter(config, sel_registerName("iosPlayerClientSharedConfigEnableCrossfade"));
    Method enabled = boolGetter(prefs, sel_registerName("isCrossfadeEnabled"));
    if (!appFlag || !playerFlag || !enabled ||
        !class_getInstanceMethod(prefs, @selector(boolForKey:)) ||
        !class_getInstanceMethod(prefs, @selector(setBool:forKey:)) ||
        !class_getInstanceMethod(prefs, @selector(crossfadeDuration)) ||
        !class_getInstanceMethod(prefs, @selector(setCrossfadeDuration:)) ||
        !class_getInstanceMethod(prefs, @selector(setCrossfadeEnabled:))) return;

    originalEnabled = (BOOL (*)(id, SEL))method_getImplementation(enabled);
    method_setImplementation(enabled, (IMP)readEnabled);
    method_setImplementation(appFlag, (IMP)crossfadeAvailable);
    method_setImplementation(playerFlag, (IMP)crossfadeAvailable);
}
