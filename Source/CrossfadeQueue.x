#import "YTMCrossfade.h"
#include <stdatomic.h>
#include <math.h>
#import <objc/runtime.h>
#include <os/lock.h>
#include <time.h>

// Limit the curve to audio effects evaluated by the multi-player mixer.
// Its render callbacks must not touch preferences or schedule UI work.
static _Thread_local unsigned mixDepth;
static atomic_uint mixerCalls, fadeInSamples, fadeOutSamples;
static atomic_uint trials, handoffs, handoffFailures, pairedGains;
static _Atomic(uint64_t) lastGain[2];
static _Atomic(uint64_t) handoffTime;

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
    // Nearby gain calculations are evidence of mixing, not proof of audible output.
    if (progress > 0 && progress < 1 && atomic_load_explicit(&handoffs, memory_order_relaxed)) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        atomic_store_explicit(&lastGain[!!incoming], now, memory_order_relaxed);
        uint64_t other = atomic_load_explicit(&lastGain[!incoming], memory_order_relaxed);
        if (other && now >= other && now - other <= 100000000ULL)
            atomic_fetch_add_explicit(&pairedGains, 1, memory_order_relaxed);
    }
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
static atomic_uint late, seekLate, mismatch, notReady, shortened, armed, lastMs;

// Bounded, memory-only event history. No URLs, CPNs or raw log messages.
// Keep the mixer path allocation-free. Format only on the settings screen.
typedef struct {
    double stamp, value, second;
    const char *label;
    unsigned tag;
} FadeEvent;
enum { historySize = 512 };
static FadeEvent history[historySize];
static unsigned cursor;
static os_unfair_lock historyLock = OS_UNFAIR_LOCK_INIT;
static atomic_uint droppedEvents, serial;
static char traceKey, bufferedKey;

static void recordFade(const char *label, unsigned tag, double value, double second) {
    if (!os_unfair_lock_trylock(&historyLock)) {
        atomic_fetch_add(&droppedEvents, 1);
        return;
    }
    double now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1e9;
    history[cursor++ % historySize] = (FadeEvent){now, value, second, label, tag};
    os_unfair_lock_unlock(&historyLock);
}

static unsigned traceNumber(id object) {
    if (!object) return 0;
    NSNumber *tag = objc_getAssociatedObject(object, &traceKey);
    if (!tag) {
        tag = @(atomic_fetch_add(&serial, 1) + 1);
        objc_setAssociatedObject(object, &traceKey, tag, OBJC_ASSOCIATION_RETAIN);
    }
    return tag.unsignedIntValue;
}

static NSString *fadeHistory(unsigned limit) {
    FadeEvent copy[historySize];
    os_unfair_lock_lock(&historyLock);
    unsigned count = MIN(cursor, limit);
    for (unsigned i = 0; i < count; ++i)
        copy[i] = history[(cursor - count + i) % historySize];
    os_unfair_lock_unlock(&historyLock);
    NSMutableString *out = [NSMutableString stringWithString:@"Timeline in seconds | oldest first"];
    if (!count) [out appendString:@"\nWaiting for playback"];
    for (unsigned i = 0; i < count; ++i) {
        FadeEvent e = copy[i];
        [out appendFormat:@"\n+%.2f  %s", e.stamp - copy[0].stamp, e.label];
        if (e.tag) [out appendFormat:@" #%u", e.tag];
        if (isfinite(e.value)) [out appendFormat:@" %.2f", e.value];
        if (isfinite(e.second)) [out appendFormat:@" / %.2f", e.second];
    }
    if (atomic_load(&droppedEvents))
        [out appendFormat:@"\nMissed events %u", atomic_load(&droppedEvents)];
    return out;
}

@protocol YTMUFetchInfo <NSObject>
- (long long)result;
- (double)mediaTimeToKickSabrPrefetch;
- (id)incomingTransition;
- (double)duration;
@end

// The protobuf accessor is resolved lazily. Limit the changed read to the
// synchronous scheduling decision for the first upcoming crossfade, without
// altering the endpoint or opting the entire playback manager out of limits.
static _Thread_local int minimumLeadMs;
static int (*readLimit)(id, SEL);
static int fadeLimit(id config, SEL cmd) {
    int limit = readLimit(config, cmd);
    if (minimumLeadMs && limit >= 0 && limit < minimumLeadMs) {
        recordFade("Lead old / new", 0, limit / 1000.0, minimumLeadMs / 1000.0);
        return minimumLeadMs;
    }
    return limit;
}

static int leadForItem(id<YTMUFetchInfo> item) {
    if (![item respondsToSelector:@selector(incomingTransition)]) return 0;
    id<YTMUFetchInfo> transition = [item incomingTransition];
    if (![transition isKindOfClass:NSClassFromString(@"YTCrossfadeTransition")] ||
        ![transition respondsToSelector:@selector(duration)] || !YTMUCrossfadeQueueEnabled()) return 0;
    double seconds = [transition duration];
    if (!isfinite(seconds) || seconds < 1 || seconds > 12) return 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = NSClassFromString(@"YTISabrPrefetchEndpointConfig");
        SEL sel = NSSelectorFromString(@"maximumAllowableTimeMsBeforePlaybackToPrefetch");
        id probe = [[cls alloc] init];
        if (![probe respondsToSelector:sel]) return;
        Method method = class_getInstanceMethod(cls, sel);
        if (!method || method_getNumberOfArguments(method) != 2) return;
        char type[8] = {0};
        method_getReturnType(method, type, sizeof(type));
        if (type[0] != @encode(int)[0]) return;
        readLimit = (int (*)(id, SEL))method_getImplementation(method);
        class_replaceMethod(cls, sel, (IMP)fadeLimit, method_getTypeEncoding(method));
    });
    if (!readLimit) {
        recordFade("Lead unavailable", 0, NAN, NAN);
        return 0;
    }
    return (int)(ceil(seconds) + 10) * 1000;
}

%hook YTUpcomingPlaybackManager
- (id)maybeStartPrefetchForPlayback:(id)item isFirstUpcomingPlayback:(BOOL)first {
    int saved = minimumLeadMs;
    minimumLeadMs = first ? leadForItem(item) : 0;
    id<YTMUFetchInfo> info = nil;
    @try {
        info = %orig;
    } @finally {
        minimumLeadMs = saved;
    }
    if (first && [info isKindOfClass:NSClassFromString(@"YTUpcomingPlaybackManagerPrefetchResultInfo")] &&
        [info respondsToSelector:@selector(result)]) {
        // In 9.51.1 result 8 follows installing the timed prefetch observer.
        long long code = [info result];
        id<YTMUFetchInfo> manager = (id)self;
        if (code == 8 && [manager respondsToSelector:@selector(mediaTimeToKickSabrPrefetch)])
            recordFade("Deferred to track time", 0, [manager mediaTimeToKickSabrPrefetch], NAN);
        else if (code == 5) recordFade("Prefetch disabled", 0, NAN, NAN);
        else if (code == 7) recordFade("Prefetch restricted", 0, NAN, NAN);
    }
    return info;
}
- (void)upcomingPlayerTransitionController:(id)controller didFetchUpcomingPlayablePlaybackData:(id)data {
    if (data) recordFade("Playable data", traceNumber(controller), NAN, NAN);
    %orig;
}
%end

static _Thread_local unsigned resolving;
%hook YTUpcomingPlayerTransitionController
- (void)prefetchPlayerTransition {
    unsigned saved = resolving;
    resolving = traceNumber(self);
    @try { %orig; } @finally { resolving = saved; }
}
%end

%hook YTVideoResolver
- (void)resolveVideoWithPrefetchContext:(id)context {
    if (resolving) {
        // The caller stores truncated whole seconds on the prefetch proto.
        double lead = NAN;
        @try {
            if ([context respondsToSelector:NSSelectorFromString(@"playbackBeginsInSeconds")]) {
                id value = [context valueForKey:@"playbackBeginsInSeconds"];
                if ([value isKindOfClass:NSNumber.class]) lead = [value doubleValue];
            }
        } @catch (NSException *exception) { lead = NAN; }
        recordFade("Request, seconds left", resolving, lead, NAN);
    }
    %orig;
}
%end

// 9.51.1 reads the same transition's duration for the window check, both
// volume envelopes and the next player. Keep those reads in sync without
// mutating a queued transition or changing the user's chosen duration.
typedef struct {
    __unsafe_unretained id player, target, transition;
    double limit;
} FadeCommit;
static _Thread_local FadeCommit *currentCommit;

@protocol YTMUClipClock <NSObject>
- (double)remainingTimeInClip:(id)clip seekTarget:(id)target;
- (double)mediaTime;
@end
@protocol YTMUFadeDuration <NSObject>
- (double)duration;
@end

%hook YTCrossfadeTransition
- (double)additionalPrefetchDuration {
    double lead = %orig;
    if (!isfinite(lead) || lead <= 0 || lead > 12 || !YTMUCrossfadeQueueEnabled()) return lead;
    atomic_fetch_add(&extended, 1);
    return lead + 10.0;
}
%end

%hook MLAudioCrossfadeTransition
- (double)duration {
    double seconds = %orig;
    FadeCommit *frame = currentCommit;
    if (frame && frame->transition == self && frame->limit > 0 && seconds > frame->limit)
        return frame->limit;
    return seconds;
}
%end

%hook MLHAMQueuePlayerContext
- (void)setCrossfadeDuration:(double)duration {
    if (isfinite(duration) && duration > 0 && duration <= 12) {
        if (YTMUCrossfadeAvailable() && !YTMUCrossfadeQueueEnabled()) {
            recordFade("Off, cleared stale duration", 0, duration, NAN);
            %orig(0.0);
            return;
        }
        atomic_fetch_add(&armed, 1);
        atomic_store(&lastMs, (unsigned)lround(duration * 1000));
        recordFade("Armed", 0, duration, NAN);
    }
    %orig;
}
%end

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

// A scrub can jump past the scheduled prefetch callback. Keep the marker
// on the outgoing controller so it cannot suppress the following song.
static char scrubKey;
@protocol YTMUScrubSession <NSObject>
- (id)activeVideoController;
- (double)totalMediaTime;
- (id)currentVideoTime;
- (double)time;
- (void)restartPrefetchEvaluation;
@end

static double secondsLeft(id<YTMUScrubSession> controller, id<YTMUScrubSession> position) {
    if (![controller respondsToSelector:@selector(totalMediaTime)] ||
        ![position respondsToSelector:@selector(time)]) return NAN;
    double length = [controller totalMediaTime], time = [position time];
    if (!isfinite(length) || length <= 0 || !isfinite(time) || time < 0) return NAN;
    return fmax(0, length - time);
}

static __weak id<YTMUScrubSession> recentSequencer;

@protocol YTMUVideoIdentity <NSObject>
- (id<YTMUVideoIdentity>)videoData;
- (NSString *)videoId;
@end

@protocol YTMUDisplayQueue <NSObject>
- (NSString *)nowPlayingVideoID;
- (NSUInteger)nowPlayingIndex;
- (NSUInteger)nextNavigableVideoIndex;
- (NSUInteger)queueCount;
- (id<YTMUVideoIdentity>)videoAtIndex:(NSUInteger)index;
- (void)setNowPlayingIndex:(NSUInteger)index;
@end

@protocol YTMUSequenceOwner <NSObject>
- (id<YTMUDisplayQueue>)queueController;
- (BOOL)isMDXActive;
- (BOOL)isLoopingOnSingleItemEnabled;
- (void)scheduleSetSequenceForQueueModification;
- (id)upcomingVideoID;
@end

@protocol YTMULocalQueue <YTMUScrubSession>
- (id)activeVideo;
- (id)contentVideo;
- (id)upcomingPlaybackTimeline;
- (BOOL)isMDXActive;
- (void)videoSequencerDidRequestPrefetch:(id)session;
@end

// A completed overlap can leave a valid active player but no prepared
// successor. Use media time, not a wall-clock timer, to track the next
// preparation window. No polling, forced skip or play command.
@interface YTMUSequenceCheck : NSObject
@property(nonatomic, weak) id<YTMULocalQueue> session;
@property(nonatomic, weak) id video;
@property(nonatomic, copy) NSString *trackID;
@property(nonatomic, weak) id<YTMUSequenceOwner> owner;
@property(nonatomic) unsigned generation;
@property(nonatomic) BOOL requested;
@property(nonatomic) BOOL afterFade;
@property(nonatomic) BOOL offRefresh;
@property(nonatomic) BOOL watchEnd;
@property(nonatomic) BOOL endObserved;
@property(nonatomic) unsigned endSeek;
@property(nonatomic) unsigned endSerial;
@property(nonatomic) uint64_t lastRequest;
@property(nonatomic) double retryLeft;
@end
@implementation YTMUSequenceCheck
@end

static char checkKey;
static __weak id<YTMUSequenceOwner> sequenceOwner;
static __weak id<YTMULocalQueue> localPlayer;

static BOOL stillActive(id<YTMULocalQueue> local, YTMUSequenceCheck *check) {
    id<YTMULocalQueue> session = check.session;
    id video = check.video;
    return video && session && check.generation == atomic_load(&handoffs) &&
        objc_getAssociatedObject(local, &checkKey) == check &&
        [session activeVideo] == video && [local activeVideo] == video &&
        [local contentVideo] == video && ![local isMDXActive];
}

static NSString *activatedID(id<YTMUVideoIdentity> video) {
    if (![video respondsToSelector:@selector(videoData)]) return nil;
    id<YTMUVideoIdentity> data = [video videoData];
    NSString *identifier = [data respondsToSelector:@selector(videoId)] ? [data videoId] : nil;
    return [identifier isKindOfClass:NSString.class] ? identifier : nil;
}

// Diagnostic samples run on the main thread, independently of the v19
// activation checks. Only numeric aliases enter the event ring.
static __weak id diagLocal, diagWatch, diagView, diagPublisher, diagQueue;
static unsigned diagSample;
static id diagRead(id object, NSString *path) {
    @try {
        for (NSString *key in [path componentsSeparatedByString:@"."]) {
            if (![object respondsToSelector:NSSelectorFromString(key)]) return nil;
            object = [object valueForKey:key];
        }
        return object;
    } @catch (NSException *exception) { return nil; }
}

static unsigned diagAlias(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length]) return 0;
    static NSMutableDictionary *aliases;
    if (!aliases) aliases = [NSMutableDictionary new];
    NSNumber *key = @([value hash]);
    NSNumber *tag = aliases[key];
    if (!tag && aliases.count < 2048) aliases[key] = tag = @(aliases.count + 1);
    return tag.unsignedIntValue;
}

static unsigned diagTitle(id value) {
    if ([value isKindOfClass:NSAttributedString.class]) value = [value string];
    if (![value isKindOfClass:NSString.class]) {
        NSArray *runs = diagRead(value, @"runsArray");
        NSMutableString *text = [NSMutableString new];
        if ([runs isKindOfClass:NSArray.class]) for (id run in runs) {
            id part = diagRead(run, @"text");
            if ([part isKindOfClass:NSString.class]) [text appendString:part];
        }
        value = text;
    }
    return diagAlias([value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]);
}

static void displaySample(const char *event) {
    if (!NSThread.isMainThread) return;
    id local = diagLocal, watch = diagWatch, view = diagView;
    id queue = diagRead(watch, @"queueController") ?: diagQueue ?: diagRead(sequenceOwner, @"queueController");
    id active = diagRead(local, @"activeVideo");
    id session = recentSequencer;
    id label = diagRead(view, @"titleLabel");
    unsigned sample = ++diagSample;
    recordFade(event, sample, atomic_load(&handoffs), atomic_load(&pairedGains));
    recordFade("Active direct / nested", sample, diagAlias(diagRead(active, @"videoId")),
               diagAlias(diagRead(active, @"videoData.videoId")));
    recordFade("Sequencer / content", sample, diagAlias(diagRead(session, @"activeVideo.videoData.videoId")),
               diagAlias(diagRead(local, @"contentVideo.videoData.videoId")));
    recordFade("Player / transition", sample, diagAlias(diagRead(local, @"currentVideoID")),
               diagAlias(diagRead(local, @"playerTransition.videoID")));
    recordFade("Upcoming / owner next", sample, diagAlias(diagRead(local, @"upcomingPlayerTransition.videoID")),
               diagAlias(diagRead(sequenceOwner, @"upcomingVideoID")));
    NSNumber *index = diagRead(queue, @"nowPlayingIndex");
    recordFade("Queue / index", sample, diagAlias(diagRead(queue, @"nowPlayingVideoID")),
               [index isKindOfClass:NSNumber.class] ? index.doubleValue : -1);
    recordFade("Watch / publisher", sample, diagAlias(diagRead(watch, @"activeVideoID")),
               diagAlias(diagRead(diagPublisher, @"currentVideoID")));
    recordFade("Title active / queue", sample,
               diagTitle(diagRead(active, @"playbackData.playerResponse.playerData.videoDetails.title")),
               diagTitle(diagRead(queue, @"nowPlayingVideo.title")));
    recordFade("Title watch / label", sample, diagTitle(diagRead(watch, @"videoTitle")),
               diagTitle(diagRead(label, @"text") ?: diagRead(label, @"attributedText")));
    recordFade("View attached / owner queue matches", sample, diagRead(view, @"window") != nil,
               queue && queue == diagRead(sequenceOwner, @"queueController"));
}

// The mixer can change players without the timeline manager receiving the
// clip switch. Only recover a single missed handoff for a verified clip pair.
@protocol YTMUClipSwitch <NSObject>
- (id)clipForMediaClip:(id)clip;
- (void)queuePlayer:(id)player currentClipWillChangeFromClip:(id)oldClip toClip:(id)newClip
    isPausedTransition:(BOOL)paused transitionType:(long long)type;
- (void)queuePlayer:(id)player currentClipDidChangeFromClip:(id)oldClip toClip:(id)newClip
    transitionType:(long long)type;
@end

static atomic_uint finishedGeneration, seekSerial, handoffSeek, activationSerial, finishSerial;
static void recoverClipSwitch(unsigned generation, unsigned seek, id promotedPlayer) {
    id<YTMULocalQueue> local = localPlayer;
    YTMUSequenceCheck *check = local ? objc_getAssociatedObject(local, &checkKey) : nil;
    id<YTMULocalQueue> session = check.session;
    // A completed mixer swap still needs its callbacks if the user
    // turns off crossfade during the overlap.
    BOOL overlap = promotedPlayer == nil;
    if (!check || atomic_load(&handoffs) != generation || seek != atomic_load(&seekSerial)) return;
    if (overlap && (!generation || check.generation + 1 != generation)) return;
    if (overlap && (atomic_load(&finishedGeneration) == generation ||
        clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - atomic_load(&handoffTime) > 3000000000ULL)) {
        recordFade("Recovery expired or sequence finished", 0, NAN, NAN);
        return;
    }
    id<YTMUSequenceOwner> owner = check.owner;
    id oldVideo = check.video;
    if (!owner || owner != sequenceOwner || [owner isMDXActive] || [owner isLoopingOnSingleItemEnabled] ||
        [local isMDXActive] || !oldVideo || [session activeVideo] != oldVideo ||
        [local activeVideo] != oldVideo || [local contentVideo] != oldVideo) {
        recordFade("Recovery session changed", 0, NAN, NAN);
        return;
    }
    id<YTMUClipSwitch> manager = diagRead(session, @"playbackTimelineManager");
    id player = diagRead(manager, @"queuePlayer");
    if (!overlap && player != promotedPlayer) return;
    id<YTMUClipSwitch> queue = diagRead(manager, @"clipQueue");
    id timeline = [session upcomingPlaybackTimeline];
    id current = [session activeVideoController];
    id next = diagRead(timeline, @"contentVideoController");
    id playing = diagRead(player, @"currentPlayerItem");
    NSString *target = diagRead(next, @"videoData.videoId");
    recordFade("Recovery mixer / target", 0, diagAlias(diagRead(playing, @"video.ID")), diagAlias(target));
    if (![manager isKindOfClass:NSClassFromString(@"YTQueuePlaybackTimelineManager")] ||
        ![player isKindOfClass:NSClassFromString(@"MLHAMMultiPlayer")] ||
        ![queue respondsToSelector:@selector(clipForMediaClip:)] || !playing ||
        !current || !next || current == next || !check.trackID.length ||
        ![target isKindOfClass:NSString.class] || !target.length || [target isEqual:check.trackID] ||
        ![target isEqual:[owner upcomingVideoID]] ||
        ![target isEqual:diagRead(local, @"upcomingPlayerTransition.videoID")] ||
        ![check.trackID isEqual:diagRead(owner, @"queueController.nowPlayingVideoID")]) {
        recordFade("Recovery unverified player / timeline", 0, player != nil, timeline != nil);
        return;
    }
    NSArray *clips = diagRead(queue, @"allClips");
    if (![clips isKindOfClass:NSArray.class]) return;
    id from = nil, to = nil;
    unsigned sources = 0, targets = 0;
    for (id clip in clips) {
        id media = diagRead(clip, @"mediaClip");
        if (!media || ![diagRead(clip, @"isContent") boolValue] || [queue clipForMediaClip:media] != clip) continue;
        id controller = diagRead(clip, @"videoController");
        if (controller == current) { from = media; sources++; }
        if (controller == next && diagRead(clip, @"playbackTimeline") == timeline) {
            id item = diagRead(clip, @"playerItem");
            if (item && (item == playing || diagRead(item, @"realPlayerItem") == playing ||
                diagRead(playing, @"realPlayerItem") == item)) {
                to = media; targets++;
            }
        }
    }
    if (sources != 1 || targets != 1 || from == to) {
        recordFade("Recovery clip matches old / playing", 0, sources, targets);
        return;
    }
    if (atomic_load(&handoffs) != generation || (overlap && atomic_load(&finishedGeneration) == generation) ||
        [session upcomingPlaybackTimeline] != timeline || diagRead(player, @"currentPlayerItem") != playing) return;
    // 9.51.1 uses type 1 for normal promotion and 2 for an overlap.
    long long type = overlap ? 2 : 1;
    recordFade("Recover missing clip switch", 0, diagAlias(check.trackID), diagAlias(target));
    [manager queuePlayer:player currentClipWillChangeFromClip:from toClip:to isPausedTransition:NO transitionType:type];
    [manager queuePlayer:player currentClipDidChangeFromClip:from toClip:to transitionType:type];
    recordFade("Recovered player / expected", 0, diagAlias(diagRead(local, @"currentVideoID")), diagAlias(target));
}

@protocol YTMUFinishObserver <NSObject>
- (void)didFinishPlaybackForPlaybackTimelineManager:(id)manager;
@end

// Require engine evidence of completion or a changed playing item.
 // Give native callbacks time to arrive before reconciling either case.
static void observeNormalEnd(id mixer, id finished, BOOL promoted) {
    unsigned activation = atomic_load(&activationSerial), ends = atomic_load(&finishSerial);
    unsigned seek = atomic_load(&seekSerial), generation = atomic_load(&handoffs);
    __weak id weakMixer = mixer, weakFinished = finished;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        id player = weakMixer;
        if (!player || YTMUCrossfadeQueueEnabled() || activation != atomic_load(&activationSerial) ||
            ends != atomic_load(&finishSerial) || seek != atomic_load(&seekSerial) ||
            generation != atomic_load(&handoffs)) return;
        id<YTMULocalQueue> local = localPlayer;
        YTMUSequenceCheck *check = local ? objc_getAssociatedObject(local, &checkKey) : nil;
        if (!check || !stillActive(local, check)) return;
        id session = check.session;
        id manager = diagRead(session, @"playbackTimelineManager");
        if (diagRead(manager, @"queuePlayer") != player) return;
        if (check.endObserved) return;
        if (promoted) {
            recordFade("Off, verify promoted clip", 0, NAN, NAN);
            recoverClipSwitch(generation, seek, player);
            return;
        }
        id previous = weakFinished;
        id<YTMUSequenceOwner> owner = check.owner;
        NSString *upcoming = [owner upcomingVideoID];
        NSString *playing = diagRead(player, @"currentPlayerItem.video.ID");
        NSInteger state = [diagRead(player, @"state") integerValue];
        recordFade("Off, finished state / timeline", 0, state, [check.session upcomingPlaybackTimeline] != nil);
        recordFade("Off, mixer / queued", 0, diagAlias(playing), diagAlias(upcoming));
        // State 7 is the finished state in the 9.51.1 mixer.
        if (state != 7 || !previous || diagRead(player, @"activePlayerContext.player") != previous ||
            !owner || owner != sequenceOwner || [owner isMDXActive] || [owner isLoopingOnSingleItemEnabled] ||
            !check.trackID.length || ![check.trackID isEqual:playing] ||
            ![check.trackID isEqual:diagRead(owner, @"queueController.nowPlayingVideoID")] ||
            ![upcoming isKindOfClass:NSString.class] || !upcoming.length || [upcoming isEqual:playing] ||
            [diagRead(local, @"isPlayingAd") boolValue] ||
            ![session respondsToSelector:@selector(didFinishPlaybackForPlaybackTimelineManager:)]) return;
        check.endObserved = YES;
        recordFade("Off, restore finish notification", 0, NAN, NAN);
        [(id<YTMUFinishObserver>)session didFinishPlaybackForPlaybackTimelineManager:manager];
    });
}

// A same-player transition can bypass promoteNextPlayerOnFinishedPlayer:.
// Sample only near the end, and never infer completion from elapsed time.
static void checkNormalPlayback(void) {
    id<YTMULocalQueue> local = localPlayer;
    YTMUSequenceCheck *check = local ? objc_getAssociatedObject(local, &checkKey) : nil;
    if (!check.watchEnd || check.endObserved) return;
    if (check.endSerial != atomic_load(&finishSerial) || check.endSeek != atomic_load(&seekSerial) ||
        YTMUCrossfadeQueueEnabled() || !stillActive(local, check)) {
        check.watchEnd = NO;
        return;
    }
    id player = diagRead(check.session, @"playbackTimelineManager.queuePlayer");
    NSString *playing = diagRead(player, @"currentPlayerItem.video.ID");
    NSString *next = [check.owner upcomingVideoID];
    NSInteger state = [diagRead(player, @"state") integerValue];
    BOOL switched = [next isKindOfClass:NSString.class] && next.length && [next isEqual:playing] &&
                    ![next isEqual:check.trackID];
    if (!switched && state != 7) return;
    check.watchEnd = NO;
    recordFade("Off, observed state / switched", 0, state, switched);
    observeNormalEnd(player, diagRead(player, @"activePlayerContext.player"), switched);
}

// Observe the atomic mixer counter even if no corresponding UI callback
// arrives. Never allocate or dispatch work inside the audio callback.
static void watchHandoffs(void) {
    static NSTimer *timer;
    if (timer) return;
    timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *unused) {
        checkNormalPlayback();
        static unsigned seen;
        unsigned current = atomic_load(&handoffs);
        if (!current || current == seen) return;
        seen = current;
        displaySample("Mixer observed");
        unsigned seek = atomic_load(&handoffSeek);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            recoverClipSwitch(current, seek, nil);
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (atomic_load(&handoffs) == current) displaySample("After display check");
        });
        unsigned duration = MIN(12U, atomic_load(&lastMs) / 1000);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (duration + 1LL) * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (atomic_load(&handoffs) == current) displaySample("After overlap");
        });
    }];
    timer.tolerance = 0.1;
}

%hook YTQueueController
- (void)setNowPlayingIndex:(NSUInteger)index {
    %orig;
    if (NSThread.isMainThread) {
        diagQueue = self;
        recordFade("Queue set index / ID", 0, index, diagAlias(diagRead(self, @"nowPlayingVideoID")));
    }
}
%end

%hook YTMWatchViewController
- (void)queueController:(id)queue nowPlayingItemAtIndex:(NSUInteger)index {
    %orig;
    if (NSThread.isMainThread) {
        diagWatch = self;
        recordFade("Watch received index / ID", 0, index, diagAlias(diagRead(queue, @"nowPlayingVideoID")));
    }
}
- (void)playbackControllerDidTransitionInternallyToNextPlayback {
    %orig;
    if (NSThread.isMainThread) diagWatch = self;
    recordFade("Watch transition finished", 0, NAN, NAN);
}
%end

%hook YTMPlaybackPublishControllerImpl
- (void)setNowPlayingItemInfo:(id)info {
    %orig;
    if (NSThread.isMainThread) {
        diagPublisher = self;
        recordFade("Publisher ID", 0, diagAlias(diagRead(self, @"currentVideoID")), NAN);
    }
}
%end

%hook YTMNowPlayingView
- (void)setVideoTitle:(id)title videoArtist:(id)artist {
    %orig;
    if (NSThread.isMainThread) {
        diagView = self;
        recordFade("Title assigned / label", 0, diagTitle(title), diagTitle(diagRead(self, @"titleLabel.text")));
    }
}
%end

// Give native navigation time to finish. Only publish a verified one-item
// change. playItemAtIndex: would dispatch a new playback request as well.
static void reconcileFadeDisplay(YTMUSequenceCheck *check, NSString *previousID) {
    if (!previousID.length || !check.trackID.length || [previousID isEqual:check.trackID]) {
        recordFade("Display skip old / new", 0, diagAlias(previousID), diagAlias(check.trackID));
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        id<YTMULocalQueue> local = localPlayer;
        id<YTMUSequenceOwner> owner = check.owner;
        const char *skip = NULL;
        if (!local) skip = "Display no local player";
        else if (!stillActive(local, check)) skip = "Display activation stale";
        else if (!owner) skip = "Display missing owner";
        else if (owner != sequenceOwner) skip = "Display owner changed";
        else if ([owner isMDXActive]) skip = "Display casting";
        else if ([owner isLoopingOnSingleItemEnabled]) skip = "Display repeat one";
        else if (![check.trackID isEqual:activatedID(check.video)]) skip = "Display video changed";
        else if (![owner respondsToSelector:@selector(queueController)]) skip = "Display no queue getter";
        if (skip) { recordFade(skip, 0, NAN, NAN); return; }
        id<YTMUDisplayQueue> queue = [owner queueController];
        if (![queue isKindOfClass:NSClassFromString(@"YTQueueController")]) {
            recordFade("Display unsupported queue", 0, NAN, NAN);
            return;
        }
        NSString *shown = [queue nowPlayingVideoID];
        if ([check.trackID isEqual:shown]) {
            recordFade("Display current", 0, NAN, NAN);
            return;
        }
        if (![previousID isEqual:shown]) {
            recordFade("Display queue changed", 0, NAN, NAN);
            return;
        }
        NSUInteger current = [queue nowPlayingIndex];
        NSUInteger next = [queue nextNavigableVideoIndex];
        recordFade("Display current / next index", 0, current, next);
        if (next >= [queue queueCount] || next == current ||
            ![check.trackID isEqual:[[queue videoAtIndex:next] videoId]]) {
            recordFade("Display ID mismatch", 0, NAN, NAN);
            return;
        }
        [queue setNowPlayingIndex:next];
        recordFade([check.trackID isEqual:[queue nowPlayingVideoID]] ?
                   "Display synced" : "Display still stale", 0, NAN, NAN);
    });
}

// A prefetch evaluation alone can wait for the ordinary three-second
// deadline. Ask the same delegate as the timeline manager, without
// replacing the queue or issuing a playback command.
static void requestMissingItem(id<YTMULocalQueue> local, YTMUSequenceCheck *check,
                               double left, BOOL seek) {
    if (!local || !check || !stillActive(local, check) ||
        !isfinite(left) || left <= 0 || left > 22) return;
    BOOL enabled = YTMUCrossfadeQueueEnabled();
    if (!enabled && (seek || !(check.afterFade || check.offRefresh))) return;
    id<YTMUSequenceOwner> owner = check.owner;
    if (owner && (owner != sequenceOwner || [owner isMDXActive] ||
                  [owner isLoopingOnSingleItemEnabled])) return;
    if ([check.session upcomingPlaybackTimeline]) {
        recordFade("Next already prepared", 0, left, NAN);
        return;
    }
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (check.lastRequest && now - check.lastRequest < 1000000000ULL) return;
    check.lastRequest = now;
    check.requested = YES;
    // The initial check can be outside the app's loading window. Allow
    // one more check inside it, with four seconds to prepare the audio.
    // An ordinary request made above the native three-second limit
    // can be deferred indefinitely after a fade. Retry inside the limit.
    double retry = enabled ? YTMUCrossfadeDuration() + 4 : 2.8;
    check.retryLeft = !seek && left > retry + 1 ? retry : 0;
    if (!enabled && left > retry && left <= retry + 1) check.retryLeft = left - 1.2;
    recordFade(seek ? "Seek request, left" : "Request next, left", 0, left, NAN);
    [local videoSequencerDidRequestPrefetch:check.session];
}

%hook YTLocalPlaybackController
- (void)didTransitionToContentSequenceForVideoSequencer:(id)session {
    %orig;
    recordFade("Local transition finished", 0, NAN, NAN);
}
- (void)videoSequencer:(id)session didActivateVideo:(id)video {
    atomic_fetch_add(&activationSerial, 1);
    YTMUSequenceCheck *previous = objc_getAssociatedObject(self, &checkKey);
    NSString *previousID = previous.trackID;
    %orig;
    objc_setAssociatedObject(self, &checkKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (NSThread.isMainThread) {
        diagLocal = self;
        watchHandoffs();
        recordFade("Activation direct / nested", 0, diagAlias(diagRead(video, @"videoId")),
                   diagAlias(diagRead(video, @"videoData.videoId")));
    } else recordFade("Activation off main", 0, NAN, NAN);
    unsigned generation = atomic_load(&handoffs);
    uint64_t stamp = atomic_load(&handoffTime);
    BOOL afterFade = generation && stamp && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - stamp <= 3000000000ULL;
    if (!video || !NSThread.isMainThread ||
        ![session respondsToSelector:@selector(activeVideo)] ||
        ![session respondsToSelector:@selector(activeVideoController)] ||
        ![session respondsToSelector:@selector(upcomingPlaybackTimeline)]) {
        recordFade("Activation check unavailable", 0, NAN, NAN);
        return;
    }
    YTMUSequenceCheck *check = [YTMUSequenceCheck new];
    check.session = session;
    check.video = video;
    check.trackID = activatedID(video);
    check.generation = generation;
    check.afterFade = afterFade;
    localPlayer = (id)self;
    recordFade(afterFade ? "Post-fade activation" : "Track activation", 0, NAN, NAN);
    objc_setAssociatedObject(self, &checkKey, check, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak id<YTMULocalQueue> weakLocal = (id)self;
    dispatch_async(dispatch_get_main_queue(), ^{
        id<YTMULocalQueue> local = weakLocal;
        if (!local || !stillActive(local, check)) {
            recordFade("Activation stale generation / current", 0, check.generation, atomic_load(&handoffs));
            return;
        }
        recentSequencer = check.session;
        id<YTMUSequenceOwner> owner = sequenceOwner;
        check.owner = owner;
        if (afterFade) reconcileFadeDisplay(check, previousID);
        if (!afterFade || !owner || [owner isMDXActive] || [owner isLoopingOnSingleItemEnabled] ||
            [check.session upcomingPlaybackTimeline]) return;
        recordFade([owner upcomingVideoID] ? "Refresh next item" : "Rebuild sequence", 0, NAN, NAN);
        [owner scheduleSetSequenceForQueueModification];
    });
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)position {
    %orig;
    if (!NSThread.isMainThread) return;
    YTMUSequenceCheck *check = objc_getAssociatedObject(self, &checkKey);
    if (!check || check.video != video) return;
    double left = secondsLeft([check.session activeVideoController], position);
    if (left > 5) check.watchEnd = NO;
    if (left >= 0 && left <= 4 && !check.watchEnd && !check.endObserved &&
        (check.afterFade || check.offRefresh || check.generation) && !YTMUCrossfadeQueueEnabled()) {
        check.watchEnd = YES;
        check.endSerial = atomic_load(&finishSerial);
        check.endSeek = atomic_load(&seekSerial);
        recordFade("Off, watching end", 0, left, NAN);
    }
    if (left > 24) {
        check.requested = NO;
        check.retryLeft = 0;
    }
    if (!isfinite(left) || left > 22 || left <= 0) return;
    if (check.requested && (check.retryLeft <= 0 || left > check.retryLeft)) return;
    BOOL off = !YTMUCrossfadeQueueEnabled();
    if (check.requested && check.retryLeft > 0 && left <= check.retryLeft && left >= (off ? 0.5 : 4)) {
        if (off) recordFade("Off, retry prefetch", 0, left, NAN);
        check.retryLeft = 0;
        check.requested = NO;
    }
    if (check.requested) return;
    id<YTMULocalQueue> local = (id)self;
    if (!stillActive(local, check) || (!check.afterFade && !check.offRefresh && off)) return;
    check.requested = YES;
    __weak id<YTMULocalQueue> weakLocal = local;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (check.requested) requestMissingItem(weakLocal, check, left, NO);
    });
}

- (void)didFinishContentSequenceForVideoSequencer:(id)session {
    atomic_fetch_add(&finishSerial, 1);
    atomic_store(&finishedGeneration, atomic_load(&handoffs));
    recordFade("Sequence finished", 0, NAN, NAN);
    %orig;
}
%end

void YTMURefreshQueueAfterFadeOff(void) {
    // Let the settings callback remove incoming transitions before asking
    // the same controller to reevaluate its queue. Never issue play or next.
    id<YTMUScrubSession> session = recentSequencer;
    if (!session || ![session respondsToSelector:@selector(activeVideoController)] ||
        ![session respondsToSelector:@selector(restartPrefetchEvaluation)]) return;
    __weak id controller = [session activeVideoController];
    dispatch_async(dispatch_get_main_queue(), ^{
        id current = controller;
        if (!current || session != recentSequencer || YTMUCrossfadeQueueEnabled() ||
            current != [session activeVideoController]) return;
        objc_setAssociatedObject(current, &scrubKey, nil, OBJC_ASSOCIATION_RETAIN);
        id<YTMULocalQueue> local = localPlayer;
        YTMUSequenceCheck *check = local ? objc_getAssociatedObject(local, &checkKey) : nil;
        if (check && check.session == session && stillActive(local, check)) {
            check.offRefresh = YES;
            check.requested = NO;
            check.retryLeft = 0;
            check.lastRequest = 0;
        }
        recordFade("Off, refresh queue", 0, NAN, NAN);
        [session restartPrefetchEvaluation];
    });
}

%hook YTSingleVideoSequencer
- (void)seekToTime:(id)position toleranceBefore:(double)before toleranceAfter:(double)after seekSource:(int)source {
    atomic_fetch_add(&seekSerial, 1);
    id<YTMUScrubSession> session = (id)self;
    id controller = [session respondsToSelector:@selector(activeVideoController)] ? [session activeVideoController] : nil;
    double left = secondsLeft(controller, position);
    NSObject *token = nil;
    if (controller) {
        if (left <= 22 && YTMUCrossfadeQueueEnabled()) token = [NSObject new];
        objc_setAssociatedObject(controller, &scrubKey, token, OBJC_ASSOCIATION_RETAIN);
    }
    %orig;
    if (token && NSThread.isMainThread && [session respondsToSelector:@selector(restartPrefetchEvaluation)]) {
        __weak id<YTMUScrubSession> weakSession = session;
        __weak id weakController = controller;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            id<YTMUScrubSession> owner = weakSession;
            id active = weakController;
            if (!active || [owner activeVideoController] != active ||
                objc_getAssociatedObject(active, &scrubKey) != token || !YTMUCrossfadeQueueEnabled()) return;
            recordFade("Seek left, recheck", 0, left, NAN);
            [owner restartPrefetchEvaluation];
            id<YTMULocalQueue> local = localPlayer;
            YTMUSequenceCheck *check = local ? objc_getAssociatedObject(local, &checkKey) : nil;
            if (left >= 4 && check.session == owner && [owner activeVideoController] == active)
                requestMissingItem(local, check, left, YES);
        });
    }
}

- (void)setUpcomingPlaybacksInternal:(id)items {
    recentSequencer = (id)self;
    if (!YTMUCrossfadeQueueEnabled()) {
        recordFade("Off, native queue", 0, [items isKindOfClass:NSArray.class] ? (double)[(NSArray *)items count] : NAN, NAN);
        %orig;
        return;
    }
    NSMutableDictionary *context = NSThread.currentThread.threadDictionary;
    id saved = context[queueKey];
    id candidate = nextResponse(items);
    if (candidate) {
        id<YTMUScrubSession> session = (id)self;
        id<YTMUScrubSession> active = [session respondsToSelector:@selector(activeVideoController)] ? [session activeVideoController] : nil;
        if (active && objc_getAssociatedObject(active, &scrubKey) &&
            [active respondsToSelector:@selector(currentVideoTime)]) {
            double left = secondsLeft(active, [active currentVideoTime]);
            // Do not force a previously incompatible timeline into a late handoff.
            // Still pass the entire queue to the original implementation.
            if (left < 4) {
                recordFade("Seek, native queue", 0, left, NAN);
                candidate = nil;
            }
        }
    }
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
- (void)singleVideoController:(id)controller mediaPlayerWillSwitchFromClip:(id)oldClip toClip:(id)newClip isPausedTransition:(BOOL)paused transitionType:(long long)type {
    recordFade("Timeline will switch type / clips", 0, type, (oldClip ? 1 : 0) + (newClip ? 2 : 0));
    %orig;
}
- (void)singleVideoController:(id)controller mediaPlayerDidSwitchFromClip:(id)oldClip toClip:(id)newClip transitionType:(long long)type {
    recordFade("Timeline did switch type / clips", 0, type, (oldClip ? 1 : 0) + (newClip ? 2 : 0));
    %orig;
}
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

NSString *YTMUCrossfadeReport(void) {
    id mixer = diagRead(recentSequencer, @"playbackTimelineManager.queuePlayer");
    recordFade("Snapshot mixer ID / state", 0, diagAlias(diagRead(mixer, @"currentPlayerItem.video.ID")),
               [diagRead(mixer, @"state") integerValue]);
    displaySample("Report snapshot");
    return [NSString stringWithFormat:
        @"Crossfade v23 | enabled %d | duration %ld s | handoffs %u | paired gains %u\n"
        @"Anonymous IDs within this report. Zero means unavailable for IDs and titles.\n"
        @"Sample headers show handoff count / paired gains. Compare titles separately from track IDs.\n%@",
        (int)YTMUCrossfadeEnabled(), (long)YTMUCrossfadeDuration(), atomic_load(&handoffs),
        atomic_load(&pairedGains), fadeHistory(historySize)];
}

NSString *YTMUCrossfadeStatus(void) {
    return [NSString stringWithFormat:
        @"Crossfade v23 | Left / fade in seconds\n"
        @"Trials %u | Handoffs %u | Failed %u\n"
        @"Paired gains within 100 ms %u\n"
        @"%@\n"
        @"Start calls %u | Armed %u | Last %.2f s\n"
        @"Late %u | Seek late %u | Shortened %u\n"
        @"Activation denied %u | Not ready %u\n"
        @"Mixer %u | Fade in %u | Out %u\n"
        @"Playback checks %u\n"
        @"Full path native %u | Enabled by tweak %u\n"
        @"Handed off with fade %u | Without %u\n"
        @"Item supports fade %u | Other %u | Nil %u\n"
        @"Plans %u | Missing %u\n"
        @"Playback items with fade %u\n"
        @"Queue allowed %u | Blocked %u\n"
        @"Gapless yes %u | No %u\n"
        @"Retried %u | Timeline yes %u | No %u\n"
        @"Engine fades %u | Nil %u\n"
        @"Commits %u | Prefetch extensions %u\n"
        @"Eligible %u | Excluded %u\n"
        @"Drop requests %u | Rejections %u",
        atomic_load(&trials), atomic_load(&handoffs), atomic_load(&handoffFailures),
        atomic_load(&pairedGains), fadeHistory(20), atomic_load(&started), atomic_load(&armed), atomic_load(&lastMs) / 1000.0,
        atomic_load(&late), atomic_load(&seekLate), atomic_load(&shortened),
        atomic_load(&mismatch), atomic_load(&notReady),
        atomic_load(&mixerCalls), atomic_load(&fadeInSamples), atomic_load(&fadeOutSamples),
        atomic_load(&attempts),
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

// Allow the sequencer to use the transition's extra buffer lead.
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
    if (!result && NSThread.currentThread.threadDictionary[queueKey] == response && YTMUCrossfadeQueueEnabled() &&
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
    if (transition && [transition isKindOfClass:NSClassFromString(@"YTCrossfadeTransition")] &&
        !YTMUCrossfadeQueueEnabled()) {
        %orig(nil);
        return;
    }
    if (transition) atomic_fetch_add(&playback, 1);
    %orig;
}
%end

%hook MLHAMMultiPlayerItem
- (void)setIncomingTransition:(id)transition {
    if (transition && [transition isKindOfClass:NSClassFromString(@"MLAudioCrossfadeTransition")] &&
        !YTMUCrossfadeQueueEnabled()) transition = nil;
    atomic_fetch_add(transition ? &engine : &cleared, 1);
    if (transition) {
        recordFade("Player item", traceNumber(self), NAN, NAN);
    } else {
        objc_setAssociatedObject(self, &traceKey, nil, OBJC_ASSOCIATION_RETAIN);
        objc_setAssociatedObject(self, &bufferedKey, nil, OBJC_ASSOCIATION_RETAIN);
    }
    %orig;
}
- (void)playerItem:(id)item bufferedMediaTimeDidChangeToTime:(double)time {
    if (isfinite(time) && time > 0 && !objc_getAssociatedObject(self, &bufferedKey)) {
        NSNumber *tag = objc_getAssociatedObject(self, &traceKey);
        if (tag) {
            objc_setAssociatedObject(self, &bufferedKey, @YES, OBJC_ASSOCIATION_RETAIN);
            recordFade("Buffer time", tag.unsignedIntValue, time, NAN);
        }
    }
    %orig;
}
%end

%hook YTMPlayerSequencerController
- (void)setCurrentPlayerTransition:(id)transition playbackConfig:(id)config isInitialPlayback:(BOOL)initial isGaplessTransition:(BOOL)gapless {
    sequenceOwner = (id)self;
    %orig;
}
- (id)crossfadeTransitionFromSettings {
    id transition = %orig;
    atomic_fetch_add(transition ? &planned : &missing, 1);
    return transition;
}

%end

// 9.51.1 requires behavior 2 on both songs. Only try the observed 0/0
// case for distinct non-live tracks. Never force a player swap or alter
// activation, buffering, route or clip identity checks in the mixer.
static BOOL tryDualPlayback(id current, id next) {
    @try {
        id a = [current valueForKey:@"playerData"];
        id b = [next valueForKey:@"playerData"];
        if (!a || !b) {
            recordFade("Missing player data", 0, NAN, NAN);
            return NO;
        }
        id x = [a valueForKey:@"trackAlbumMetadata"];
        id y = [b valueForKey:@"trackAlbumMetadata"];
        NSString *album = [x valueForKey:@"externalPlaylistId"];
        if (album.length && [album isEqualToString:[y valueForKey:@"externalPlaylistId"]] &&
            [[x valueForKey:@"hasTrackNumber"] boolValue] && [[y valueForKey:@"hasTrackNumber"] boolValue] &&
            [[y valueForKey:@"trackNumber"] integerValue] == [[x valueForKey:@"trackNumber"] integerValue] + 1) {
            recordFade("Album sequence", 0, NAN, NAN);
            return NO;
        }
        NSString *path = @"playerConfig.audioConfig.crossfadeConfig.crossfadeBehavior";
        int left = [[a valueForKeyPath:path] intValue];
        int right = [[b valueForKeyPath:path] intValue];
        if (!left && !right && YTMUCrossfadeQueueEnabled() &&
            [a respondsToSelector:@selector(isLivePlayback)] &&
            [b respondsToSelector:@selector(isLivePlayback)] &&
            ![(id<YTMUQueueResponse>)a isLivePlayback] && ![(id<YTMUQueueResponse>)b isLivePlayback]) {
            NSString *fromID = [a valueForKeyPath:@"videoDetails.videoId"];
            NSString *toID = [b valueForKeyPath:@"videoDetails.videoId"];
            if (fromID.length && toID.length && ![fromID isEqualToString:toID]) {
                atomic_fetch_add(&trials, 1);
                recordFade("Dual player trial", 0, NAN, NAN);
                return YES;
            }
        }
        recordFade("Excluded, modes", 0, left, right);
    } @catch (NSException *exception) {
        recordFade("Policy excluded", 0, NAN, NAN);
    }
    return NO;
}

%hook YTMCrossfadeTransitionPolicy
+ (BOOL)isCrossfadeTransitionEnabledForCurrentPlayerResponse:(id)current upcomingPlayerResponse:(id)next {
    BOOL allowed = %orig;
    atomic_fetch_add(allowed ? &eligible : &excluded, 1);
    return allowed || tryDualPlayback(current, next);
}
%end

%hook MLHAMMultiPlayerContextState
- (BOOL)transitionActiveContextToBackground:(id)outgoing nextActiveContext:(id)incoming {
    BOOL moved = %orig;
    if (outgoing && incoming && outgoing != incoming) {
        if (moved) {
            atomic_store(&handoffSeek, atomic_load(&seekSerial));
            atomic_store(&handoffTime, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW));
            atomic_store(&lastGain[0], 0);
            atomic_store(&lastGain[1], 0);
            atomic_fetch_add(&handoffs, 1);
        } else {
            atomic_fetch_add(&handoffFailures, 1);
        }
        recordFade(moved ? "Outgoing in background" : "Handoff refused", 0, NAN, NAN);
    }
    return moved;
}
%end

%hook MLHAMMultiPlayer
- (void)clearBackgroundPlayerWithReason:(long long)reason {
    %orig;
    if (atomic_load(&handoffs)) recordFade("Background clear", 0, reason, NAN);
}
- (BOOL)promoteNextPlayerOnFinishedPlayer:(id)player {
    BOOL promoted = %orig;
    if (player && !YTMUCrossfadeQueueEnabled()) observeNormalEnd(self, player, promoted);
    recordFade(promoted ? "Next promoted" : "No player promoted", 0, NAN, NAN);
    return promoted;
}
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
    FadeCommit frame = { self, target, nil, 0 };
    FadeCommit *saved = currentCommit;
    currentCommit = &frame;
    @try {
        %orig;
    } @finally {
        currentCommit = saved;
    }
}
- (BOOL)shouldApplyTransitionEffect:(id)effect previousClip:(id)previous toClip:(id)next {
    FadeCommit *frame = currentCommit;
    if (!frame || frame->player != self) return %orig;
    frame->transition = nil;
    frame->limit = 0;
    BOOL allowed = %orig;
    id<YTMUClipClock> clock = (id)self;
    if (allowed && previous && [effect isKindOfClass:NSClassFromString(@"MLAudioCrossfadeTransition")] &&
        [clock respondsToSelector:@selector(remainingTimeInClip:seekTarget:)] &&
        YTMUCrossfadeQueueEnabled()) {
        double remaining = [clock remainingTimeInClip:previous seekTarget:frame->target];
        double duration = [(id<YTMUFadeDuration>)effect duration];
        recordFade(isfinite(remaining) ? "Check left / fade" : "Clock unknown, fade", 0, remaining, duration);
        // Give explicit seeks more setup time. Preserve v13 for normal playback.
        id<YTMUClipClock> target = frame->target;
        BOOL seeking = [target respondsToSelector:@selector(mediaTime)] && isfinite([target mediaTime]);
        double minimum = seeking ? 4 : 2;
        if (isfinite(remaining) && remaining >= minimum && remaining <= duration && duration <= 12) {
            frame->transition = effect;
            frame->limit = remaining - 1;
            atomic_fetch_add(&shortened, 1);
        }
    }
    return allowed;
}
- (long long)maybeSpawnCrossfadeWithTransitionContext:(id)context {
    atomic_fetch_add(&attempts, 1);
    return %orig;
}
- (void)spawnCrossfadeWithActiveContext:(id)active activeClip:(id)clip nextContext:(id)next {
    atomic_fetch_add(&started, 1);
    recordFade("Start called", 0, NAN, NAN);
    %orig;
}
- (void)requestCrossfadeDropAtMediaTime:(double)time activeContext:(id)active {
    atomic_fetch_add(&requested, 1);
    %orig;
}
- (void)logCrossfadeTransitionRejected:(id)reason previousClip:(id)previous toClip:(id)next {
    atomic_fetch_add(&rejected, 1);
    if ([reason isKindOfClass:NSString.class]) {
        // Only consume the numeric suffix of the native diagnostic.
        NSString *message = reason;
        NSRange suffix = [message rangeOfString:@";xfd." options:NSBackwardsSearch];
        if (suffix.location != NSNotFound) {
            NSScanner *scanner = [NSScanner scannerWithString:[message substringFromIndex:NSMaxRange(suffix)]];
            double fade = NAN, left = NAN;
            if ([scanner scanDouble:&fade] && [scanner scanString:@";rem." intoString:NULL])
                [scanner scanDouble:&left];
            recordFade(isfinite(left) ? "Rejected left / fade" : "Rejected, unknown left", 0, left, fade);
        } else recordFade("Rejected", 0, NAN, NAN);
        if ([reason hasPrefix:@"r.in_window;"]) atomic_fetch_add(&late, 1);
        else if ([reason hasPrefix:@"r.seek_into_window;"]) atomic_fetch_add(&seekLate, 1);
        else if ([reason hasPrefix:@"r.act_mismatch;"]) atomic_fetch_add(&mismatch, 1);
        else if ([reason hasPrefix:@"r.not_ready;"]) atomic_fetch_add(&notReady, 1);
    }
    %orig;
}
%end
