//
//  LNCatalystViewDebugging.h
//  Extensions
//
//  Created by Léo Natan on 12/1/26.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Xcode only. While isEnabled returns YES, the view debugger shows the AppKit view hierarchy of
// Mac Catalyst apps instead of the UIKit one. Applies to apps launched or attached to afterwards.
void LNCatalystViewDebuggingInstall(BOOL (^isEnabled)(void));

NS_ASSUME_NONNULL_END
