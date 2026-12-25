#import "YTMCrossfade.h"
#include <stdatomic.h>

// Session totals only. Never store media identifiers, URLs or player objects.
static atomic_uint planned, missing, eligible, excluded;
static atomic_uint requested, started, rejected, attempts;
static atomic_uint upcoming, blocked, compatible, incompatible;
static atomic_uint playback, engine, cleared, commits, extended;

NSString *YTMUCrossfadeStatus(void) {
    return [NSString stringWithFormat:
        @"Crossfade v6 | Calls this session\n"
        @"Plans %u | Missing %u\n"
        @"Playback items with fade %u\n"
        @"Queue allowed %u | Blocked %u\n"
        @"Gapless yes %u | No %u\n"
        @"Engine fades %u | Nil %u\n"
        @"Commits %u | Extra buffers %u\n"
        @"Eligible %u | Excluded %u\n"
        @"Attempts %u | Starts %u\n"
        @"Drop requests %u | Rejections %u",
        atomic_load(&planned), atomic_load(&missing), atomic_load(&playback),
        atomic_load(&upcoming), atomic_load(&blocked),
        atomic_load(&compatible), atomic_load(&incompatible),
        atomic_load(&engine), atomic_load(&cleared),
        atomic_load(&commits), atomic_load(&extended),
        atomic_load(&eligible), atomic_load(&excluded),
        atomic_load(&attempts), atomic_load(&started),
        atomic_load(&requested), atomic_load(&rejected)];
}

// Keep the player's response, live, and format checks intact. Only opt into
// native gapless queueing and let the transition supply its own buffer lead.
%hook YTColdConfigIosPlayerClientSharedConfigImpl
- (BOOL)enableGaplessContentToContentWithoutPrerollAds {
    return YTMUCrossfadeQueueEnabled() ? YES : %orig;
}
%end

%hook YTColdConfigIosClientGlobalConfigImpl
- (BOOL)enableAdditionalPrefetchDuration {
    return YTMUCrossfadeQueueEnabled() ? YES : %orig;
}
%end

%hook YTIPlayerResponse
- (BOOL)canEnqueueUpcomingPlaybacks {
    BOOL result = %orig;
    atomic_fetch_add(result ? &upcoming : &blocked, 1);
    return result;
}
- (BOOL)canBeEnqueuedGaplessly {
    BOOL result = %orig;
    atomic_fetch_add(result ? &compatible : &incompatible, 1);
    return result;
}
%end

%hook YTPlayerPlayback
- (void)setIncomingTransition:(id)transition {
    if (transition) atomic_fetch_add(&playback, 1);
    %orig;
}
%end

%hook MLHAMMultiPlayerItem
- (void)setIncomingTransition:(id)transition {
    atomic_fetch_add(transition ? &engine : &cleared, 1);
    %orig;
}
%end

%hook YTMPlayerSequencerController
- (id)crossfadeTransitionFromSettings {
    id transition = %orig;
    atomic_fetch_add(transition ? &planned : &missing, 1);
    return transition;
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
- (void)commitTransitionEffectsWithSeekTarget:(id)target logWindowSuppression:(BOOL)log {
    atomic_fetch_add(&commits, 1);
    %orig;
}
- (void)setAdditionalPrefetchDuration:(double)duration {
    if (duration > 0) atomic_fetch_add(&extended, 1);
    %orig;
}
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
