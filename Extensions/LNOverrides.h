//
//  LNOverrides.h
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// A behavior override that can be toggled at runtime from the "Léo's Overrides"
// menu in the AppKit Debug menu. The enabled state is saved in the global domain,
// so it applies to every app, updates running apps, and survives relaunches.
@interface LNOverride : NSObject

@property (nonatomic, copy, readonly) NSString* title;
@property (nonatomic, getter=isEnabled) BOOL enabled;
// If non-nil, the behavior is already turned on outside the override (for example by a system user
// default), so toggling the override has no effect. The string says what turned it on.
@property (nonatomic, copy, readonly, nullable) NSString* forcedEnabledReason;

@end

@interface LNOverrides : NSObject

@property (class, nonatomic, copy, readonly) NSArray<LNOverride*>* allOverrides;
// NO in sandboxed apps, which cannot write to the global domain.
@property (class, nonatomic, readonly) BOOL canChangeOverrides;

@end

NS_ASSUME_NONNULL_END
