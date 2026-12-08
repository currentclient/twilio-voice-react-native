//
//  TwilioVoicePushRegistry.m
//  TwilioVoiceReactNative
//
//  Copyright © 2022 Twilio, Inc. All rights reserved.
//

@import PushKit;
@import Foundation;
@import CallKit;
@import TwilioVoice;

#import "TwilioVoicePushRegistry.h"
#import "TwilioVoiceReactNative.h"
#import "TwilioVoiceReactNativeConstants.h"

NSString * const kTwilioVoicePushRegistryNotification = @"TwilioVoicePushRegistryNotification";
NSString * const kTwilioVoicePushRegistryEventType = @"type";
NSString * const kTwilioVoicePushRegistryNotificationDeviceTokenUpdated = @"deviceTokenUpdated";
NSString * const kTwilioVoicePushRegistryNotificationDeviceToken = @"deviceToken";
NSString * const kTwilioVoicePushRegistryNotificationIncomingPushReceived = @"incomingPushReceived";
NSString * const kTwilioVoicePushRegistryNotificationIncomingPushPayload = @"incomingPushPayload";
NSString * const kTwilioVoicePushRegistryNotificationCallInvite = @"callInvite";
NSString * const kTwilioVoicePushRegistryNotificationCancelledCallInviteReceived = @"cancelledCallInviteReceived";
NSString * const kTwilioVoicePushRegistryNotificationCancelledCallInvite = @"cancelledCallInvite";
NSString * const kTwilioVoicePushRegistryNotificationCancelledCallInviteError = @"cancelledCallInviteError";

static CXProvider *sSharedCallKitProvider;
static TVODefaultAudioDevice *sPushRegistryAudioDevice;
static TVOCallInvite *sPendingCallInvite;
// Holds the PushKit completion block until reportNewIncomingCall is called.
// PushKit checks its "was a call reported" flag synchronously, on return from
// didReceiveIncomingPushWithPayload:forType:withCompletionHandler: — not on a
// grace-period timer (confirmed via Apple DTS: real-world crash logs show
// "Killing VoIP app because it failed to post an incoming call in time").
// Twilio's SDK docs (twilio.github.io/twilio-voice-ios) confirm both
// callInviteReceived: and cancelledCallInviteReceived: resolve SYNCHRONOUSLY
// within handleNotification:. The gap is a payload that resolves to NEITHER
// delegate call at all — unrecognized, invalid, or dropped by the SDK — which
// would otherwise leave this method returning with nothing reported. See the
// synchronous fallback in didReceiveIncomingPushWithPayload: below (PRO-5725).
// Do not defer this with a timer: PushKit does not wait.
static dispatch_block_t sPendingVoIPCompletion;
// PRO-8992: the app's non-Twilio call stack (the SIP endpoint's push wake).
// See TwilioVoiceForeignCallDelegate in the header.
static id<TwilioVoiceForeignCallDelegate> sForeignCallDelegate;
// PRO-14891: the process's one PushKit registry. Created once, on the main
// queue, and never replaced or released. See +ensureSharedPushRegistry.
static TwilioVoicePushRegistry *sSharedPushRegistry;

// PRO-12789: wraps a PushKit completion so it runs at most once, whichever
// path (foreign delegate, Twilio invite, placeholder) gets to it.
static dispatch_block_t TVPROnce(dispatch_block_t block) {
    __block dispatch_block_t pending = [block copy];
    NSObject *lock = [NSObject new];
    return [^{
        dispatch_block_t run;
        @synchronized (lock) {
            run = pending;
            pending = nil;
        }
        if (run) run();
    } copy];
}

// Satisfies a pending PushKit completion by reporting a placeholder incoming call to CallKit
// (required by iOS 13+ — every VoIP push must produce reportNewIncomingCall before completion()).
// The placeholder is immediately ended so it never appears as an active call.
// Safe to call on the main queue only (PKPushRegistry uses main queue).
// PRO-12789: the PushKit completion runs from the report's completion block,
// once CallKit has the call, as in Apple's PushKit sample. Calling it right
// after the request raced PushKit's check and got the app killed.
static void TVPRSatisfyPendingPushWithPlaceholder(NSString *handleValue, NSString *reasonLog) {
    dispatch_block_t pendingCompletion = sPendingVoIPCompletion;
    sPendingVoIPCompletion = nil;
    if (!pendingCompletion) return;

    NSString *handle = handleValue.length > 0 ? handleValue : @"Unknown Caller";
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:handle];
    callUpdate.localizedCallerName = handle;
    callUpdate.supportsDTMF = NO;
    callUpdate.supportsHolding = NO;
    callUpdate.supportsGrouping = NO;
    callUpdate.supportsUngrouping = NO;
    callUpdate.hasVideo = NO;

    NSUUID *placeholderUuid = [NSUUID UUID];
    NSLog(@"[TwilioVoicePushRegistry] Satisfying VoIP push with placeholder call (%@)", reasonLog);
    [sSharedCallKitProvider reportNewIncomingCallWithUUID:placeholderUuid
                                                   update:callUpdate
                                               completion:^(NSError *error) {
        if (!error) {
            [sSharedCallKitProvider reportCallWithUUID:placeholderUuid
                                           endedAtDate:[NSDate date]
                                                reason:CXCallEndedReasonRemoteEnded];
        }
        // A failed report (DND/blocklist) still satisfies PushKit.
        pendingCompletion();
    }];
}

@interface TwilioVoicePushRegistry () <PKPushRegistryDelegate, TVONotificationDelegate>

@property (nonatomic, strong) PKPushRegistry *voipRegistry;
@property (nonatomic, copy) NSString *callInviteUuid;

@end

@implementation TwilioVoicePushRegistry

+ (void)initialize {
    if (self == [TwilioVoicePushRegistry class]) {
        CXProviderConfiguration *config = [CXProviderConfiguration new];
        config.maximumCallGroups = 1;
        config.maximumCallsPerCallGroup = 1;
        config.supportedHandleTypes = [NSSet setWithArray:@[@(CXHandleTypeGeneric), @(CXHandleTypePhoneNumber)]];
        config.includesCallsInRecents = NO;
        sSharedCallKitProvider = [[CXProvider alloc] initWithConfiguration:config];
        NSLog(@"[TwilioVoicePushRegistry] Shared CallKit provider initialized");
    }
}

+ (CXProvider *)sharedCallKitProvider {
    return sSharedCallKitProvider;
}

+ (void)setSharedCallKitProviderConfiguration:(CXProviderConfiguration *)configuration {
    if (configuration) {
        sSharedCallKitProvider.configuration = configuration;
        NSLog(@"[TwilioVoicePushRegistry] Shared CallKit provider configuration updated");
    }
}

+ (void)setForeignCallDelegate:(id<TwilioVoiceForeignCallDelegate>)delegate {
    sForeignCallDelegate = delegate;
    NSLog(@"[TwilioVoicePushRegistry] Foreign call delegate %@", delegate ? @"registered" : @"cleared");
}

+ (id<TwilioVoiceForeignCallDelegate>)foreignCallDelegate {
    return sForeignCallDelegate;
}

+ (NSInteger)foreignCallRoutingVersion {
  return 2;
}

+ (BOOL)foreignCallOwnsUUID:(NSUUID *)uuid {
    id<TwilioVoiceForeignCallDelegate> foreign = sForeignCallDelegate;
    if (!uuid || !foreign || ![foreign respondsToSelector:@selector(twilioVoiceOwnsCallWithUUID:)]) {
        return NO;
    }
    @try {
        return [foreign twilioVoiceOwnsCallWithUUID:uuid];
    } @catch (NSException *exception) {
        NSLog(@"[TwilioVoicePushRegistry] Foreign delegate raised %@ answering ownership of %@ -- treating the call as Twilio's", exception.name, uuid.UUIDString);
        return NO;
    }
}

#pragma mark - TwilioVoicePushRegistry methods

// PRO-14891: every caller (the RN module's init, and JS's
// voice_initializePushRegistry after each login / driver init / bridge reload)
// used to build a NEW PKPushRegistry and drop the old one, and the JS call does
// it from the module's background method queue while PushKit delivers on main.
// A VoIP push already handed to the old registry then ran its delivery block
// with the delegate gone: nothing was reported to CallKit and PushKit aborted
// the app (SIGABRT in -[PKPushRegistry
// _terminateAppIfThereAreUnhandledVoIPPushes], on com.apple.pushkit.ivarqueue,
// no app frames -- the iOS 1.83.0 (364) crash). Now the registry is created
// once, on main, and kept for the life of the process; a later call only
// re-posts the current token so a fresh RN module instance still learns it
// (what didUpdatePushCredentials on a new registry used to do for it).
+ (void)ensureSharedPushRegistry {
    dispatch_block_t work = ^{
        if (sSharedPushRegistry) {
            NSLog(@"[TwilioVoicePushRegistry] PushKit registry already live -- keeping it (PRO-14891)");
            [sSharedPushRegistry repostCurrentPushToken];
            return;
        }
        sSharedPushRegistry = [TwilioVoicePushRegistry new];
        [sSharedPushRegistry updatePushRegistry];
        NSLog(@"[TwilioVoicePushRegistry] PushKit registry created");
    };
    // Async, never sync: the RN module can be built on a thread main is
    // waiting on. PushKit holds a push until a registry with a delegate
    // exists, so a one-runloop-turn delay at first creation loses nothing.
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (void)repostCurrentPushToken {
    NSData *token = [self.voipRegistry pushTokenForType:PKPushTypeVoIP];
    // No token yet: didUpdatePushCredentials posts it when PushKit issues it.
    if (!token) return;
    [[NSNotificationCenter defaultCenter] postNotificationName:kTwilioVoicePushRegistryNotification
                                                        object:nil
                                                      userInfo:@{kTwilioVoicePushRegistryEventType: kTwilioVoicePushRegistryNotificationDeviceTokenUpdated,
                                                                 kTwilioVoicePushRegistryNotificationDeviceToken: token}];
}

- (void)updatePushRegistry {
    self.voipRegistry = [[PKPushRegistry alloc] initWithQueue:dispatch_get_main_queue()];
    self.voipRegistry.delegate = self;
    self.voipRegistry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
}

#pragma mark - PKPushRegistryDelegate

- (void)pushRegistry:(PKPushRegistry *)registry
didUpdatePushCredentials:(PKPushCredentials *)credentials
             forType:(NSString *)type {
    if ([type isEqualToString:PKPushTypeVoIP]) {
        [[NSNotificationCenter defaultCenter] postNotificationName:kTwilioVoicePushRegistryNotification
                                                            object:nil
                                                          userInfo:@{kTwilioVoicePushRegistryEventType: kTwilioVoicePushRegistryNotificationDeviceTokenUpdated,
                                                                     kTwilioVoicePushRegistryNotificationDeviceToken: credentials.token}];
    }
}

- (void)pushRegistry:(PKPushRegistry *)registry
didReceiveIncomingPushWithPayload:(PKPushPayload *)payload
             forType:(PKPushType)type
withCompletionHandler:(void (^)(void))completion {
    if ([type isEqualToString:PKPushTypeVoIP]) {
        NSLog(@"[TwilioVoicePushRegistry] VoIP push received — handling notification directly in native code");

        // PRO-8992: offer the push to the app's other call stack FIRST. A push
        // it claims has already been reported to CallKit on the shared
        // provider (that is the delegate's contract), so PushKit is satisfied
        // and TwilioVoiceSDK never sees a payload that is not its own. A push
        // it declines -- or a delegate that raises -- falls through to the
        // unchanged Twilio path below, whose placeholder fallback still
        // guarantees a report.
        id<TwilioVoiceForeignCallDelegate> foreign = sForeignCallDelegate;
        // PRO-12789: every path below calls this at most once, and only from
        // a reportNewIncomingCall completion block (see TVPROnce).
        completion = TVPROnce(completion);
        if (foreign && [foreign respondsToSelector:@selector(twilioVoiceHandleForeignVoIPPush:provider:completion:)]) {
            BOOL claimed = NO;
            @try {
                claimed = [foreign twilioVoiceHandleForeignVoIPPush:payload.dictionaryPayload
                                                          provider:sSharedCallKitProvider
                                                        completion:completion];
            } @catch (NSException *exception) {
                NSLog(@"[TwilioVoicePushRegistry] Foreign delegate raised %@ (%@) on a VoIP push -- handing it to Twilio", exception.name, exception.reason);
                claimed = NO;
            }
            if (claimed) {
                // The delegate calls `completion` once CallKit has its report.
                NSLog(@"[TwilioVoicePushRegistry] VoIP push claimed by the foreign call delegate");
                return;
            }
        } else if (foreign && [foreign respondsToSelector:@selector(twilioVoiceHandleForeignVoIPPush:provider:)]) {
            BOOL claimed = NO;
            @try {
                claimed = [foreign twilioVoiceHandleForeignVoIPPush:payload.dictionaryPayload
                                                          provider:sSharedCallKitProvider];
            } @catch (NSException *exception) {
                NSLog(@"[TwilioVoicePushRegistry] Foreign delegate raised %@ (%@) on a VoIP push -- handing it to Twilio", exception.name, exception.reason);
                claimed = NO;
            }
            if (claimed) {
                NSLog(@"[TwilioVoicePushRegistry] VoIP push claimed by the foreign call delegate");
                completion();
                return;
            }
        }

        // Apple requires reportNewIncomingCall to be called before THIS METHOD
        // RETURNS — PushKit checks its internal "was a call reported" flag as
        // soon as didReceiveIncomingPushWithPayload:forType:withCompletionHandler:
        // returns control to the run loop; there is no grace period (PRO-4038,
        // PRO-5725). Both callInviteReceived: and cancelledCallInviteReceived:
        // resolve synchronously for a payload the SDK recognizes, so the report
        // happens in time either way. The gap is a payload that resolves to
        // NEITHER delegate call — unrecognized, invalid, or silently dropped by
        // Twilio's SDK — which would otherwise leave this method returning with
        // nothing reported. A deferred timer cannot fix that — PushKit's check
        // isn't on a delay — so any push not resolved synchronously by
        // handleNotification: below is satisfied with a placeholder immediately
        // after, before we return.
        //
        // PRO-12789: the report is requested before return; the COMPLETION
        // waits for CallKit's answer to it. Calling it straight after the
        // request is what PRO-6691 and PRO-12789 crashed on (SIGABRT, frames
        // all PushKit/libdispatch/objc, on Twilio invites and SIP wakes alike).

        // Overwrite protection: if a previous push completion was never satisfied,
        // satisfy it now before storing the new one (PRO-4264).
        if (sPendingVoIPCompletion) {
            TVPRSatisfyPendingPushWithPlaceholder(nil, @"previous push still pending");
        }

        sPendingVoIPCompletion = completion;

        // Both the audio-device fallback setup and handleNotification: below
        // call into AVFoundation/TwilioVoice internals that can throw for a
        // payload or audio-session state we haven't seen in testing (PRO-6691
        // crashed here with zero application frames — every frame was
        // PushKit/libdispatch/objc, consistent with something throwing before
        // the "no synchronous delegate callback" fallback below ever ran). An
        // uncaught exception unwinds straight out of this method, past that
        // fallback, and PushKit's post-return check then kills the app because
        // nothing was ever reported. @try/@finally guarantees the fallback
        // still runs — reporting a placeholder call — no matter what happens
        // inside this block.
        @try {
            // Ensure the Twilio audio device is configured.
            // The RN module normally does this, but it may not be initialized yet
            // after a long background suspension.
            if (![TwilioVoiceReactNative twilioAudioDevice]) {
                NSLog(@"[TwilioVoicePushRegistry] RN module audio device not ready — configuring fallback audio device");
                sPushRegistryAudioDevice = [TVODefaultAudioDevice audioDevice];
                TwilioVoiceSDK.audioDevice = sPushRegistryAudioDevice;
            }

            // Handle the notification DIRECTLY in native code.
            // For a call invite or a cancellation this SYNCHRONOUSLY invokes
            // callInviteReceived: or cancelledCallInviteReceived: respectively,
            // either of which reports/satisfies the pending completion and clears
            // sPendingVoIPCompletion before this call returns. A payload the SDK
            // doesn't recognize resolves to neither and leaves it set.
            [TwilioVoiceSDK handleNotification:payload.dictionaryPayload
                                      delegate:self
                                 delegateQueue:nil
                           callMessageDelegate:nil];
        } @catch (NSException *exception) {
            NSLog(@"[TwilioVoicePushRegistry] Exception while handling VoIP push (%@: %@) — falling back to placeholder", exception.name, exception.reason);
        } @finally {
            // Nothing resolved synchronously above (an invalid, unrecognized,
            // duplicate, or exception-raising payload) — we must still report
            // before returning from this method, right now, not on a delay
            // (PRO-5725, PRO-6691).
            if (sPendingVoIPCompletion) {
                TVPRSatisfyPendingPushWithPlaceholder(nil, @"no synchronous delegate callback for this push");
            }
        }
        return;
    }

    completion();
}

- (void)pushRegistry:(PKPushRegistry *)registry
        didInvalidatePushTokenForType:(NSString *)type {
    // TODO: notify view-controller to emit event that the push-registry has been invalidated
}

#pragma mark - TVONotificationDelegate

- (void)callInviteReceived:(TVOCallInvite *)callInvite {
    NSLog(@"[TwilioVoicePushRegistry] callInviteReceived — reporting to CallKit immediately (uuid: %@)", callInvite.uuid.UUIDString);

    // Store the invite statically so the RN module can claim it even if it was not
    // yet registered as an NSNotificationCenter observer (cold-start race condition).
    sPendingCallInvite = callInvite;

    // Build caller display name from the invite, applying the same custom
    // handle template the RN module would use (stored in NSUserDefaults).
    NSString *handleName = callInvite.from ?: @"Unknown Caller";

    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *preferenceKey = @"incomingCallContactHandleTemplate";
    NSString *preferenceVal = [preferences stringForKey:preferenceKey];
    if (preferenceVal.length > 0) {
        NSString *processedTemplate = [preferenceVal copy];
        for (NSString *paramKey in [callInvite customParameters]) {
            NSString *paramValue = [callInvite customParameters][paramKey];
            NSString *wrappedParamKey = [NSString stringWithFormat:@"${%@}", paramKey];
            processedTemplate = [processedTemplate stringByReplacingOccurrencesOfString:wrappedParamKey
                                                                            withString:paramValue];
        }
        handleName = processedTemplate;
    }

    CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:handleName];

    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = callHandle;
    callUpdate.localizedCallerName = handleName;
    callUpdate.supportsDTMF = YES;
    callUpdate.supportsHolding = YES;
    callUpdate.supportsGrouping = NO;
    callUpdate.supportsUngrouping = NO;
    callUpdate.hasVideo = NO;

    // Taken now so the push handler's fallback sees it satisfied; called from
    // the report's completion block, once CallKit has the call (PRO-12789).
    dispatch_block_t pendingCompletion = sPendingVoIPCompletion;
    sPendingVoIPCompletion = nil;

    [sSharedCallKitProvider reportNewIncomingCallWithUUID:callInvite.uuid
                                                  update:callUpdate
                                              completion:^(NSError *error) {
        if (!error) {
            NSLog(@"[TwilioVoicePushRegistry] Incoming call successfully reported to CallKit.");
        } else {
            NSLog(@"[TwilioVoicePushRegistry] Failed to report incoming call to CallKit: %@.", error);
        }
        if (pendingCompletion) {
            pendingCompletion();
        }
    }];

    // Notify the RN module so it can store the invite and emit a JS event
    // when it is ready.  We pass the TVOCallInvite object directly so the
    // RN module does NOT need to call handleNotification a second time.
    [[NSNotificationCenter defaultCenter] postNotificationName:kTwilioVoicePushRegistryNotification
                                                        object:nil
                                                      userInfo:@{kTwilioVoicePushRegistryEventType: kTwilioVoicePushRegistryNotificationIncomingPushReceived,
                                                                 kTwilioVoicePushRegistryNotificationCallInvite: callInvite}];
}

+ (TVOCallInvite *)claimPendingCallInvite {
    TVOCallInvite *invite = sPendingCallInvite;
    sPendingCallInvite = nil;
    return invite;
}

- (void)cancelledCallInviteReceived:(TVOCancelledCallInvite *)cancelledCallInvite error:(NSError *)error {
    NSLog(@"[TwilioVoicePushRegistry] cancelledCallInviteReceived (callSid: %@)", cancelledCallInvite.callSid);

    // The cancellation arrived via a VoIP push, so sPendingVoIPCompletion may still be set.
    // iOS requires reportNewIncomingCall before the completion block runs — satisfy it with
    // a placeholder that is immediately ended (PRO-4264).
    // Guard on sPendingVoIPCompletion to distinguish cancel-via-push (placeholder needed) from
    // cancel-via-signaling (no push pending — posting a placeholder would flash bogus call UI).
    if (sPendingVoIPCompletion) {
        TVPRSatisfyPendingPushWithPlaceholder(cancelledCallInvite.from, @"cancel push");
    }

    // PRO-10252: end the CallKit call here too when this invite is still the
    // one parked for the RN module. A VoIP push can wake a suspended or killed
    // app before the RN module exists; the cancel then lands on a notification
    // with no observer, nothing ends the call reported above, and the phone keeps
    // ringing after another device answered. The module later claims that stale
    // invite as if it were live. Ending an already-ended UUID is a no-op, so
    // this is safe when the module also handles the cancel.
    TVOCallInvite *parked = sPendingCallInvite;
    if (parked && cancelledCallInvite.callSid.length > 0 &&
        [parked.callSid isEqualToString:cancelledCallInvite.callSid]) {
        NSLog(@"[TwilioVoicePushRegistry] Cancel for the parked invite (callSid: %@) -- ending its CallKit call", parked.callSid);
        sPendingCallInvite = nil;
        [sSharedCallKitProvider reportCallWithUUID:parked.uuid
                                       endedAtDate:[NSDate date]
                                            reason:CXCallEndedReasonRemoteEnded];
    }

    // Notify the RN module so it can match the cancelled invite, clean up, and
    // emit the JS event.
    NSMutableDictionary *userInfo = [@{
        kTwilioVoicePushRegistryEventType: kTwilioVoicePushRegistryNotificationCancelledCallInviteReceived,
        kTwilioVoicePushRegistryNotificationCancelledCallInvite: cancelledCallInvite
    } mutableCopy];
    if (error) {
        userInfo[kTwilioVoicePushRegistryNotificationCancelledCallInviteError] = error;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:kTwilioVoicePushRegistryNotification
                                                        object:nil
                                                      userInfo:userInfo];
}

@end
