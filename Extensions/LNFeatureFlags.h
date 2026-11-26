//
//  LNFeatureFlags.h
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import <AppKit/AppKit.h>
#include <stdbool.h>

NS_ASSUME_NONNULL_BEGIN

// Records a feature flag query and the answer the caller got, if recording is enabled (otherwise returns right away).
// Safe to call from any thread, at any time, including before the Objective-C runtime is set up: it is plain C,
// takes a try-lock (so a query made while recording, for example by malloc, is skipped instead of deadlocking),
// and copies each distinct domain/feature pair only once.
// Once the table is full, new pairs are dropped; known pairs keep updating.
void LNFeatureFlagsRecord(const char* domain, const char* feature, bool enabled);

@interface LNFeatureFlagRecord : NSObject

@property (nonatomic, copy, readonly) NSString* domain;
@property (nonatomic, copy, readonly) NSString* feature;
@property (nonatomic, readonly, getter=isEnabled) BOOL enabled;
@property (nonatomic, readonly) NSUInteger count;

@end

@interface LNFeatureFlags : NSObject

// Off by default. Saved per app (in the app's own defaults domain) and read when an app launches, so it applies from
// launch on. Hashing every query slows down launch, so only turn it on for apps being investigated.
@property (class, nonatomic, getter=isRecordingEnabled) BOOL recordingEnabled;
@property (class, nonatomic, copy, readonly) NSArray<LNFeatureFlagRecord*>* records;
// YES once new pairs are being dropped because the table is full.
@property (class, nonatomic, readonly, getter=isFull) BOOL full;

+ (void)showWindow;

@end

NS_ASSUME_NONNULL_END
