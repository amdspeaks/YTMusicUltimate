#import "YTMCrossfade.h"
#include <stdatomic.h>
#include <math.h>

// Limit the curve to audio effects evaluated by the multi-player mixer.
// Its render callbacks must not touch preferences or schedule UI work.
static _Thread_local unsigned mixDepth;
static atomic_uint mixerCalls, fadeInSamples, fadeOutSamples;

@protocol YTMUMixEffect <NSObject>
- (NSUInteger)component;
@end

%hook MLTransitionEffect
- (float)calculateFadeVolumeWithStart:(double)start end:(double)end currentTime:(double)time isFadeIn:(BOOL)incoming {
    if (!mixDepth || !isfinite(start) || !isfinite(end) || !isfinite(time) ||
        end <= start || time < start || time > end ||
        [(id<YTMUMixEffect>)self component] != 1) return %orig;
    double progress = (time - start) / (end - start);
    atomic_fetch_add_explicit(incoming ? &fadeInSamples : &fadeOutSamples, 1, memory_order_relaxed);
    return (float)sin((incoming ? progress : 1.0 - progress) * M_PI_2);
}
%end

// Session totals only. Never store media identifiers, URLs or player objects.
static atomic_uint planned, missing, eligible, excluded;
static atomic_uint requested, started, rejected, attempts;
static atomic_uint upcoming, blocked, compatible, incompatible;
static atomic_uint playback, engine, cleared, commits, extended;
static atomic_uint retried, accepted, refused;
static atomic_uint migrationOn, migrationOff, attached, unplanned;
static atomic_uint capable, otherPlayer, noItem;

@protocol YTMUQueueResponse <NSObject>
- (BOOL)isLivePlayback;
- (id)playerData;
- (id)playerResponse;
- (id)playbackData;
- (id)incomingTransition;
@end

// Only consider the exact response attached to the next planned transition
// while the sequencer is synchronously evaluating that queue.
static NSString *const queueKey = @"YTMU.Crossfade.UpcomingResponse";

static id nextResponse(id items) {
    if (![items isKindOfClass:NSArray.class]) return nil;
    id<YTMUQueueResponse> item = [(NSArray *)items firstObject];
    if (![item respondsToSelector:@selector(incomingTransition)] || ![item incomingTransition] ||
        ![item respondsToSelector:@selector(playbackData)]) return nil;
    id<YTMUQueueResponse> data = [item playbackData];
    if (![data respondsToSelector:@selector(playerResponse)]) return nil;
    id<YTMUQueueResponse> response = [data playerResponse];
    return [response respondsToSelector:@selector(playerData)] ? [response playerData] : nil;
}

%hook YTSingleVideoSequencer
- (void)setUpcomingPlaybacksInternal:(id)items {
    NSMutableDictionary *context = NSThread.currentThread.threadDictionary;
    id saved = context[queueKey];
    id candidate = YTMUCrossfadeQueueEnabled() ? nextResponse(items) : nil;
    if (candidate) context[queueKey] = candidate;
    else [context removeObjectForKey:queueKey];
    @try {
        %orig;
    } @finally {
        if (saved) context[queueKey] = saved;
        else [context removeObjectForKey:queueKey];
    }
}
%end

%hook YTQueuePlaybackTimelineManager
- (id)createPlayerItemForVideoController:(id)controller reloadContext:(id)context {
    id item = %orig;
    if (!item) atomic_fetch_add(&noItem, 1);
    else if ([item respondsToSelector:NSSelectorFromString(@"setIncomingTransition:")])
        atomic_fetch_add(&capable, 1);
    else atomic_fetch_add(&otherPlayer, 1);
    return item;
}

- (BOOL)canEnqueuePlaybackTimeline:(id)timeline {
    BOOL result = %orig;
    atomic_fetch_add(result ? &accepted : &refused, 1);
    return result;
}
%end

NSString *YTMUCrossfadeStatus(void) {
    return [NSString stringWithFormat:
        @"Crossfade v9 | Calls this session\n"
        @"Mixer %u | Fade in %u | Out %u\n"
        @"Attempts %u | Starts %u\n"
        @"Full path native %u | Enabled by tweak %u\n"
        @"Handed off with fade %u | Without %u\n"
        @"Item supports fade %u | Other %u | Nil %u\n"
        @"Plans %u | Missing %u\n"
        @"Playback items with fade %u\n"
        @"Queue allowed %u | Blocked %u\n"
        @"Gapless yes %u | No %u\n"
        @"Retried %u | Timeline yes %u | No %u\n"
        @"Engine fades %u | Nil %u\n"
        @"Commits %u | Extra buffers %u\n"
        @"Eligible %u | Excluded %u\n"
        @"Drop requests %u | Rejections %u",
        atomic_load(&mixerCalls), atomic_load(&fadeInSamples), atomic_load(&fadeOutSamples),
        atomic_load(&attempts), atomic_load(&started),
        atomic_load(&migrationOn), atomic_load(&migrationOff),
        atomic_load(&attached), atomic_load(&unplanned),
        atomic_load(&capable), atomic_load(&otherPlayer), atomic_load(&noItem),
        atomic_load(&planned), atomic_load(&missing), atomic_load(&playback),
        atomic_load(&upcoming), atomic_load(&blocked),
        atomic_load(&compatible), atomic_load(&incompatible),
        atomic_load(&retried), atomic_load(&accepted), atomic_load(&refused),
        atomic_load(&engine), atomic_load(&cleared),
        atomic_load(&commits), atomic_load(&extended),
        atomic_load(&eligible), atomic_load(&excluded),
        atomic_load(&requested), atomic_load(&rejected)];
}

// In 9.51.1 both the sequencer and timeline cache this choice at init.
// Keep the path consistent even if the user changes the switch mid-queue.
// The native settings object still controls whether a fade is planned.
%hook YTSingleVideo
- (void)setPlayerPlayback:(id)playbackItem {
    %orig;
    id<YTMUQueueResponse> item = playbackItem;
    if (item) {
        BOOL hasFade = [item respondsToSelector:@selector(incomingTransition)] &&
                       [item incomingTransition] != nil;
        atomic_fetch_add(hasFade ? &attached : &unplanned, 1);
    }
}
%end

// Let the native transition supply its own buffer lead.
%hook YTColdConfigIosPlayerClientSharedConfigImpl
- (BOOL)enableVolumeFading {
    return YTMUCrossfadeAvailable() ? YES : %orig;
}
- (BOOL)enableGaplessContentToContentWithoutPrerollAds {
    return YTMUCrossfadeQueueEnabled() ? YES : %orig;
}
%end

%hook YTColdConfigIosClientGlobalConfigImpl
- (BOOL)enableVolumeFading {
    return YTMUCrossfadeAvailable() ? YES : %orig;
}
- (BOOL)enablePlayerPlaybackMigration {
    BOOL original = %orig;
    if (!YTMUCrossfadeAvailable()) return original;
    atomic_fetch_add(original ? &migrationOn : &migrationOff, 1);
    return YES;
}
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
    id<YTMUQueueResponse> response = (id)self;
    if (!result && NSThread.currentThread.threadDictionary[queueKey] == response &&
        [response respondsToSelector:@selector(isLivePlayback)] && ![response isLivePlayback]) {
        // Allow the timeline manager to evaluate actual playability and
        // player format compatibility, without changing its decision.
        atomic_fetch_add(&retried, 1);
        return YES;
    }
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
- (id)volumeMultiplierWithContext:(id)context {
    atomic_fetch_add_explicit(&mixerCalls, 1, memory_order_relaxed);
    mixDepth++;
    @try {
        return %orig;
    } @finally {
        mixDepth--;
    }
}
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
