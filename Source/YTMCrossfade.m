#import "YTMCrossfade.h"
#import <objc/runtime.h>

// Native crossfade preferences checked against YouTube Music 9.31.4 and 9.51.1.
@protocol MusicPreferences
- (BOOL)isCrossfadeEnabled;
- (long long)crossfadeDuration;
- (void)setCrossfadeDuration:(long long)seconds;
- (void)setCrossfadeEnabled:(BOOL)enabled;
@end

static BOOL (*originalEnabled)(id, SEL);
static long long (*originalDuration)(id, SEL);
static NSString *const initializedKey = @"LocalCrossfade.Initialized.v1";
static NSString *const pendingEnabled = @"YTMU.Crossfade.PendingEnabled";
static NSString *const pendingDuration = @"YTMU.Crossfade.PendingDuration";
static NSString *const lastEnabled = @"YTMU.Crossfade.LastEnabled";
static NSString *const lastDuration = @"YTMU.Crossfade.LastDuration";
static __weak id<MusicPreferences> currentPrefs;
static BOOL available;

BOOL YTMUCrossfadeAvailable(void) { return available; }

// Avoid calling the settings dispatcher recursively from a queue decision.
BOOL YTMUCrossfadeQueueEnabled(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *on = [defaults objectForKey:pendingEnabled] ?: [defaults objectForKey:lastEnabled];
    return available && on.boolValue;
}

static BOOL crossfadeAvailable(id self, SEL cmd) {
    return YES;
}

static NSInteger bounded(NSInteger seconds) {
    return seconds <= 0 ? 5 : MIN(seconds, 12);
}

// The native preferences object belongs to the player. Queue edits made
// before its first read, then let both settings screens use native storage.
static void prepare(id<MusicPreferences> prefs) {
    currentPrefs = prefs;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *seconds = [defaults objectForKey:pendingDuration];
    NSNumber *enabled = [defaults objectForKey:pendingEnabled];
    BOOL first = ![defaults boolForKey:initializedKey];
    if (!first && !seconds && !enabled) return;
    if (seconds) [defaults removeObjectForKey:pendingDuration];
    if (first) [defaults setBool:YES forKey:initializedKey];
    if (seconds || (first && originalDuration(prefs, @selector(crossfadeDuration)) <= 0))
        [prefs setCrossfadeDuration:bounded(seconds.integerValue)];
    if (enabled || first) {
        NSNumber *previous = enabled ?: [defaults objectForKey:lastEnabled];
        BOOL next = previous ? previous.boolValue : YES;
        // The setter can synchronously rebuild the active sequence. Publish
        // the requested mode before callbacks evaluate the upcoming item.
        [defaults setBool:next forKey:lastEnabled];
        if (enabled) [defaults removeObjectForKey:pendingEnabled];
        [prefs setCrossfadeEnabled:next];
    }
}

static BOOL readEnabled(id<MusicPreferences> prefs, SEL cmd) {
    @synchronized (prefs) { prepare(prefs); }
    BOOL value = originalEnabled(prefs, cmd);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![[defaults objectForKey:lastEnabled] isEqual:@(value)]) [defaults setBool:value forKey:lastEnabled];
    return value;
}

static long long readDuration(id<MusicPreferences> prefs, SEL cmd) {
    @synchronized (prefs) { prepare(prefs); }
    long long value = originalDuration(prefs, cmd);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if ([defaults integerForKey:lastDuration] != value) [defaults setInteger:value forKey:lastDuration];
    return value;
}

BOOL YTMUCrossfadeEnabled(void) {
    id<MusicPreferences> prefs = currentPrefs;
    if (prefs) return [prefs isCrossfadeEnabled];
    NSNumber *value = [NSUserDefaults.standardUserDefaults objectForKey:pendingEnabled];
    if (!value) value = [NSUserDefaults.standardUserDefaults objectForKey:lastEnabled];
    return value ? value.boolValue : YES;
}

NSInteger YTMUCrossfadeDuration(void) {
    id<MusicPreferences> prefs = currentPrefs;
    if (prefs) return bounded([prefs crossfadeDuration]);
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *value = [defaults objectForKey:pendingDuration] ?: [defaults objectForKey:lastDuration];
    return bounded(value.integerValue);
}

void YTMUSetCrossfadeEnabled(BOOL enabled) {
    BOOL changed = YTMUCrossfadeEnabled() != enabled;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:pendingEnabled];
    id<MusicPreferences> prefs = currentPrefs;
    if (prefs) (void)[prefs isCrossfadeEnabled];
    [NSNotificationCenter.defaultCenter postNotificationName:@"YTMU.Crossfade.Changed" object:nil];
    if (changed && !enabled) YTMURefreshQueueAfterFadeOff();
}

void YTMUSetCrossfadeDuration(NSInteger seconds) {
    [NSUserDefaults.standardUserDefaults setInteger:bounded(seconds) forKey:pendingDuration];
    id<MusicPreferences> prefs = currentPrefs;
    if (prefs) (void)[prefs crossfadeDuration];
    [NSNotificationCenter.defaultCenter postNotificationName:@"YTMU.Crossfade.Changed" object:nil];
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
    // YTMSettingsImpl dispatches changes to the active sequencer. Writing
    // YTUserDefaults directly leaves transitions in an existing queue stale.
    Class prefs = objc_getClass("YTMSettingsImpl");
    // These accessors read experiment flags independently of YTColdConfig.
    Method appFlag = boolGetter(objc_getClass("YTColdConfigMusicPlaybackClientConfigImpl"),
                                sel_registerName("iosEnableCrossfade"));
    Method playerFlag = boolGetter(objc_getClass("YTColdConfigIosPlayerClientSharedConfigImpl"),
                                   sel_registerName("enableCrossfade"));
    Method globalFlag = boolGetter(objc_getClass("YTColdConfigIosClientGlobalConfigImpl"),
                                   sel_registerName("enableCrossfade"));
    Method enabled = boolGetter(prefs, sel_registerName("isCrossfadeEnabled"));
    Method duration = class_getInstanceMethod(prefs, @selector(crossfadeDuration));
    char type[8] = {0};
    if (duration) method_getReturnType(duration, type, sizeof(type));
    if (type[0] != @encode(long long)[0] || method_getNumberOfArguments(duration) != 2) return;
    if (!appFlag || !playerFlag || !globalFlag || !enabled ||
        !class_getInstanceMethod(prefs, @selector(setCrossfadeDuration:)) ||
        !class_getInstanceMethod(prefs, @selector(setCrossfadeEnabled:))) return;

    originalEnabled = (BOOL (*)(id, SEL))method_getImplementation(enabled);
    originalDuration = (long long (*)(id, SEL))method_getImplementation(duration);
    method_setImplementation(duration, (IMP)readDuration);
    method_setImplementation(enabled, (IMP)readEnabled);
    method_setImplementation(appFlag, (IMP)crossfadeAvailable);
    method_setImplementation(playerFlag, (IMP)crossfadeAvailable);
    method_setImplementation(globalFlag, (IMP)crossfadeAvailable);
    // Some callers use the facade instead of the grouped configuration.
    Class config = objc_getClass("YTColdConfig");
    const char *selectors[] = {"musicPlaybackClientConfigIosEnableCrossfade",
                               "iosPlayerClientSharedConfigEnableVolumeFading",
                               "iosClientGlobalConfigEnableVolumeFading",
                               "iosPlayerClientSharedConfigEnableCrossfade",
                               "iosClientGlobalConfigEnableCrossfade"};
    for (size_t i = 0; i < sizeof(selectors) / sizeof(*selectors); i++) {
        Method flag = boolGetter(config, sel_registerName(selectors[i]));
        if (flag) method_setImplementation(flag, (IMP)crossfadeAvailable);
    }
    available = YES;
}
