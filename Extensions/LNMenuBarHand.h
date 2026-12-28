//
//  LNMenuBarHand.h
//  Extensions
//
//  Created by Léo Natan on 12/28/26.
//

#import <Foundation/Foundation.h>

// The battery's charge, in percent, while the Mac runs on it; -1 on AC power or without a battery.
extern NSInteger LNBatteryDischargingPercent(void);

// MenuBarAgent only. Below 5%, a hand reaches in from the edge of the screen and points at the battery's menu bar item. While a
// Live Activity shows in the menu bar, another gives it the middle finger.
extern void LNMenuBarHandInstall(void);
