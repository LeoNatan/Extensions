//
//  LNFeatureFlags.h
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import <AppKit/AppKit.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

// Records a feature flag query and the system's answer, before overrides, if recording is enabled (otherwise returns right away).
// Safe to call from any thread, at any time, including before the Objective-C runtime is set up: it is plain C,
// takes a try-lock (so a query made while recording, for example by malloc, is skipped instead of deadlocking),
// and copies each distinct domain/feature pair only once.
// Once the table is full, new pairs are dropped; known pairs keep updating.
void LNFeatureFlagsRecord(const char* domain, const char* feature, bool enabled);

// If the app overrides this flag, sets *enabled to the override and returns true. Lock-free and plain C, like
// LNFeatureFlagsRecord(); costs a single load when nothing is overridden.
bool LNFeatureFlagsApplyOverride(const char* domain, const char* feature, bool* enabled);

@interface LNExtFeatureFlagRecord : NSObject

@property (nonatomic, copy, readonly) NSString* domain;
@property (nonatomic, copy, readonly) NSString* feature;
@property (nonatomic, readonly, getter=isEnabled) BOOL enabled;
@property (nonatomic, readonly) NSUInteger count;

@end

@interface LNExtFeatureFlags : NSObject

// Off by default. Saved per app (in the app's own defaults domain) and read when an app launches, so it applies from
// launch on. Hashing every query slows down launch, so only turn it on for apps being investigated.
@property (class, nonatomic, getter=isRecordingEnabled) BOOL recordingEnabled;
@property (class, nonatomic, copy, readonly) NSArray<LNExtFeatureFlagRecord*>* records;

// Per-app overrides (domain → feature → BOOL), saved in the app's own defaults domain and applied from launch on,
// whether recording is on or not. Callers that cache a flag's value only see a change after relaunching.
@property (class, nonatomic, copy, readonly) NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* overrides;
+ (nullable NSNumber*)overrideForDomain:(NSString*)domain feature:(NSString*)feature;
// nil removes the override (and the defaults key, once nothing is overridden).
+ (void)setOverride:(nullable NSNumber*)enabled forDomain:(NSString*)domain feature:(NSString*)feature;
// YES if Option-Shift was held while the app launched: overrides stay saved and editable, but every flag returns
// its system value until the app relaunches.
@property (class, nonatomic, readonly, getter=areOverridesSuspended) BOOL overridesSuspended;
// YES once new pairs are being dropped because the table is full.
@property (class, nonatomic, readonly, getter=isFull) BOOL full;

+ (void)showWindow;

@end

NS_ASSUME_NONNULL_END
