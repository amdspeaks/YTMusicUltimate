#import "YTMCrossfade.h"
#include <stdatomic.h>

// Session totals only. Never store media identifiers, URLs or player objects.
static atomic_uint planned, missing, eligible, excluded, extended, windows;
static atomic_uint requested, started, rejected, attempts;

NSString *YTMUCrossfadeStatus(void) {
    return [NSString stringWithFormat:
        @"Earlier loading may use more data. This session:\n"
        @"Fade plans %u · Missing %u\n"
        @"Eligible %u · Excluded %u\n"
        @"Prefetch windows extended %u of %u\n"
        @"Attempts %u · Starts %u\n"
        @"Drop requests %u · Rejections %u",
        atomic_load(&planned), atomic_load(&missing),
        atomic_load(&eligible), atomic_load(&excluded),
        atomic_load(&extended), atomic_load(&windows),
        atomic_load(&attempts), atomic_load(&started),
        atomic_load(&requested), atomic_load(&rejected)];
}

%hook YTMPlayerSequencerController
- (id)crossfadeTransitionFromSettings {
    id transition = %orig;
    atomic_fetch_add(transition ? &planned : &missing, 1);
    return transition;
}

- (double)prefetchWindowForPlayerTransition:(id)transition {
    double original = %orig;
    atomic_fetch_add(&windows, 1);
    NSInteger lead = YTMUCrossfadePrefetchSeconds();
    if (transition && original >= 0 && original < lead) {
        atomic_fetch_add(&extended, 1);
        return lead;
    }
    return original;
}
%end

%hook YTMCrossfadeTransitionPolicy
+ (BOOL)isCrossfadeTransitionEnabledForCurrentPlayerResponse:(id)current upcomingPlayerResponse:(id)next {
    BOOL allowed = %orig;
    atomic_fetch_add(allowed ? &eligible : &excluded, 1);
    return allowed;
}
%end

%hook MLHAMMultiPlayer
- (long long)maybeSpawnCrossfadeWithTransitionContext:(id)context {
    atomic_fetch_add(&attempts, 1);
    return %orig;
}
- (void)spawnCrossfadeWithActiveContext:(id)active activeClip:(id)clip nextContext:(id)next {
    atomic_fetch_add(&started, 1);
    %orig;
}
- (void)requestCrossfadeDropAtMediaTime:(double)time activeContext:(id)active {
    atomic_fetch_add(&requested, 1);
    %orig;
}
- (void)logCrossfadeTransitionRejected:(id)transition previousClip:(id)previous toClip:(id)next {
    atomic_fetch_add(&rejected, 1);
    %orig;
}
%end
