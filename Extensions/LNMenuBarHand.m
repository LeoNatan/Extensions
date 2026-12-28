//
//  LNMenuBarHand.m
//  Extensions
//
//  Created by Léo Natan on 12/28/26.
//

#import "LNMenuBarHand.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

NSInteger LNBatteryDischargingPercent(void)
{
	CFTypeRef info = IOPSCopyPowerSourcesInfo();
	if(info == NULL)
	{
		return -1;
	}

	NSInteger percent = -1;
	NSArray* sources = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
	for(id source in sources)
	{
		NSDictionary* description = (__bridge NSDictionary*)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
		if(![description[@kIOPSTypeKey] isEqualToString:@kIOPSInternalBatteryType] ||
		   ![description[@kIOPSPowerSourceStateKey] isEqualToString:@kIOPSBatteryPowerValue])
		{
			continue;
		}

		NSInteger current = [description[@kIOPSCurrentCapacityKey] integerValue];
		NSInteger max = [description[@kIOPSMaxCapacityKey] integerValue];
		if(max <= 0)
		{
			continue;
		}

		percent = current * 100 / max;
		break;
	}

	CFRelease(info);
	return percent;
}

static const NSInteger LNMenuBarHandBatteryPercent = 5;

// Only the dylib itself is installed, so the pictures are embedded in it. They are only read when a hand shows.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wc23-extensions"
static const unsigned char LNPointingHandData[] = {
#embed "LNPointingHand.webp"
};
static const unsigned char LNMiddleFingerHandData[] = {
#embed "LNMiddleFingerHand.webp"
};
#pragma clang diagnostic pop

// A hand's picture and what it points at. MenuBarAgent has a window for each menu bar, with a view for each item, which this
// finds by the start of its accessibility identifier.
typedef struct
{
	const unsigned char* data;
	size_t length;
	// The fingertip in the picture, and the finger's direction, as the horizontal distance for each pixel up.
	CGPoint fingertip;
	CGFloat fingerSlope;
	__unsafe_unretained NSString* itemIdentifierPrefix;
	// Half the height of what the item draws, in points.
	CGFloat itemHalfHeight;
	// Whether to come from the middle of the side of the screen that is farther from the item, tilted, with a longer sleeve,
	// instead of from the nearer side.
	BOOL isFromFartherSide;
} LNMenuBarHand;

// The view that hosts a Control Center item has the item's identifier.
static const LNMenuBarHand LNPointingHand = { LNPointingHandData, sizeof(LNPointingHandData), { 730.0, 116.0 }, 0.5, @"com.apple.controlcenter.battery", 6.0, NO };
// A Live Activity's identifier ends with its app's.
static const LNMenuBarHand LNMiddleFingerHand = { LNMiddleFingerHandData, sizeof(LNMiddleFingerHandData), { 734.0, 122.0 }, 0.43, @"live-activity-pill-", 12.0, YES };

// The pictures' geometry, in their pixels, from the top left corner. Both have the same size and sleeve. The hand points up
// and to the right, and the sleeve goes down to the left, where the picture cuts it off.
static const CGFloat LNHandScale = 0.25;
// How far the pictures reach to the right of the fingertip, and above it when tilted.
static const CGFloat LNHandOverhang = 60.0;
// The sleeve's direction, away from the hand. A distance along the sleeve is a point's dot product with it.
static const CGPoint LNHandSleeveDirection = { -0.656, 0.755 };
// The part of the sleeve, as distances along it, that is whole across its width and has no cuff. To make the sleeve longer,
// this part repeats, every other time mirrored, so that its folds and edges meet.
static const CGFloat LNHandSleeveStart = 420.0;
static const CGFloat LNHandSleeveEnd = 885.0;
// The end of the sleeve's lower edge, at the hand, and a point in the middle of the sleeve.
static const CGPoint LNHandSleeveLowerCorner = { 623.0, 990.0 };
static const CGPoint LNHandSleeveMiddle = { 125.0, 1290.0 };

// Space between the item and the fingertip, in points.
static const CGFloat LNHandItemGap = 2.0;

// The angle to tilt the picture by, around the fingertip, for the middle of the sleeve to go through a point, given relative to
// the fingertip in the picture's pixels.
static CGFloat LNHandAngle(CGPoint fingertip, CGPoint point)
{
	CGPoint d = LNHandSleeveDirection;
	// The line through the middle of the sleeve stays as far from the fingertip as it is in the picture.
	CGFloat offset = (LNHandSleeveMiddle.y - fingertip.y) * d.x - (LNHandSleeveMiddle.x - fingertip.x) * d.y;
	CGFloat along = sqrt(MAX(0.0, point.x * point.x + point.y * point.y - offset * offset));
	CGPoint untilted = { along * d.x - offset * d.y, along * d.y + offset * d.x };
	return atan2(point.y, point.x) - atan2(untilted.y, untilted.x);
}

static void LNHandClipToSleeve(CGContextRef ctx, CGFloat start, CGFloat end)
{
	const CGFloat halfWidth = 4096.0;
	CGPoint d = LNHandSleeveDirection;
	CGPoint corners[] = {
		{ d.x * start - d.y * halfWidth, d.y * start + d.x * halfWidth },
		{ d.x * start + d.y * halfWidth, d.y * start - d.x * halfWidth },
		{ d.x * end + d.y * halfWidth, d.y * end - d.x * halfWidth },
		{ d.x * end - d.y * halfWidth, d.y * end + d.x * halfWidth },
	};
	CGContextAddLines(ctx, corners, 4);
	CGContextClosePath(ctx);
	CGContextClip(ctx);
}

// Draws the picture in a context that uses the picture's coordinates, with a sleeve that is at least as long as given.
static void LNHandDraw(CGContextRef ctx, CGImageRef image, CGFloat length)
{
	CGPoint d = LNHandSleeveDirection;
	CGFloat repeatLength = LNHandSleeveEnd - LNHandSleeveStart;
	NSInteger repeats = MAX(0, (NSInteger)ceil((length - LNHandSleeveEnd) / repeatLength));

	// Start with the farthest part. Each part covers the start of the next one by a pixel, so no seams show.
	for(NSInteger i = repeats; i >= 0; i--)
	{
		CGContextSaveGState(ctx);

		CGFloat end = LNHandSleeveEnd + i * repeatLength;
		LNHandClipToSleeve(ctx, i == 0 ? -4096.0 : end - repeatLength, end + 1.0);

		if(i % 2 == 1)
		{
			CGFloat mirror = LNHandSleeveEnd + (i - 1) * repeatLength / 2.0;
			CGContextConcatCTM(ctx, CGAffineTransformMake(1.0 - 2.0 * d.x * d.x, -2.0 * d.x * d.y, -2.0 * d.x * d.y, 1.0 - 2.0 * d.y * d.y, 2.0 * mirror * d.x, 2.0 * mirror * d.y));
		}
		else
		{
			CGContextTranslateCTM(ctx, i * repeatLength * d.x, i * repeatLength * d.y);
		}

		// The coordinates have y going down, and images draw with y going up.
		CGContextTranslateCTM(ctx, 0.0, CGImageGetHeight(image));
		CGContextScaleCTM(ctx, 1.0, -1.0);
		CGContextDrawImage(ctx, CGRectMake(0.0, 0.0, CGImageGetWidth(image), CGImageGetHeight(image)), image);

		CGContextRestoreGState(ctx);
	}
}

// Covers the area between the fingertip and the side of the screen that the hand comes from, without leaving the screen, so
// the sleeve doesn't go on to a display next to it. A long sleeve can reach the bottom of the screen first.
@interface LNMenuBarHandWindow : NSWindow

- (instancetype)initWithHand:(const LNMenuBarHand*)hand;
- (void)pointAtRect:(NSRect)target onScreen:(NSScreen*)screen;
- (void)leave;

@end

@implementation LNMenuBarHandWindow
{
	const LNMenuBarHand* _hand;
	CALayer* _handLayer;
	NSRect _target;
	NSRect _screenFrame;
	CGFloat _scale;
	CGFloat _angle;
	BOOL _fromLeft;
	BOOL _isPointing;
}

- (instancetype)initWithHand:(const LNMenuBarHand*)hand
{
	self = [super initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
	if(self != nil)
	{
		_hand = hand;

		self.releasedWhenClosed = NO;
		self.ignoresMouseEvents = YES;
		self.hasShadow = NO;
		self.opaque = NO;
		self.backgroundColor = NSColor.clearColor;
		self.animationBehavior = NSWindowAnimationBehaviorNone;
		self.excludedFromWindowsMenu = YES;
		// Above other overlays, such as Snowdrop's snow on the Dock, and below open menus and expanded Live Activities.
		self.level = NSPopUpMenuWindowLevel - 1;
		self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;

		_handLayer = [CALayer new];
		self.contentView.layer = [CALayer new];
		self.contentView.wantsLayer = YES;
		[self.contentView.layer addSublayer:_handLayer];
	}

	return self;
}

// AppKit moves windows out of the menu bar's area when they are ordered in or moved; keep this one where it is put.
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen*)screen
{
	return frameRect;
}

- (void)pointAtRect:(NSRect)target onScreen:(NSScreen*)screen
{
	if(_isPointing && NSEqualRects(target, _target) && NSEqualRects(screen.frame, _screenFrame) && screen.backingScaleFactor == _scale)
	{
		return;
	}

	_target = target;
	_screenFrame = screen.frame;
	_scale = screen.backingScaleFactor;
	BOOL isLeftNearer = NSMidX(target) - NSMinX(_screenFrame) < NSMaxX(_screenFrame) - NSMidX(target);
	_fromLeft = isLeftNearer != _hand->isFromFartherSide;

	CGFloat sideX = _fromLeft ? NSMinX(_screenFrame) : NSMaxX(_screenFrame);
	_angle = 0.0;
	if(_hand->isFromFartherSide)
	{
		_angle = LNHandAngle(_hand->fingertip, CGPointMake(-fabs(NSMidX(target) - sideX) / LNHandScale, (NSMidY(target) - NSMidY(_screenFrame)) / LNHandScale));
	}
	CGAffineTransform tilt = CGAffineTransformMakeRotation(_angle);

	// Below the item, and to the side by as much as it takes for the finger's direction to go through the item's center.
	CGPoint finger = CGPointApplyAffineTransform(CGPointMake(_hand->fingerSlope, -1.0), tilt);
	CGFloat distance = _hand->itemHalfHeight + LNHandItemGap;
	NSPoint fingertip = NSMakePoint(NSMidX(target) + (_fromLeft ? 1.0 : -1.0) * distance * finger.x / finger.y, NSMidY(target) - distance);

	// The sleeve's lower edge is the lowest where it starts, or where it reaches the side of the screen.
	CGFloat reach = fabs(fingertip.x - sideX);
	CGPoint sleeve = CGPointApplyAffineTransform(LNHandSleeveDirection, tilt);
	CGPoint corner = CGPointApplyAffineTransform(CGPointMake(LNHandSleeveLowerCorner.x - _hand->fingertip.x, LNHandSleeveLowerCorner.y - _hand->fingertip.y), tilt);
	CGFloat drop = MAX(corner.y, corner.y + (-reach / LNHandScale - corner.x) * sleeve.y / sleeve.x) * LNHandScale;
	CGFloat overhang = LNHandOverhang * LNHandScale;
	CGFloat bottom = MAX(floor(fingertip.y - drop), NSMinY(_screenFrame));
	CGFloat top = MIN(fingertip.y + overhang, NSMaxY(_screenFrame));
	NSRect frame = NSMakeRect(_fromLeft ? sideX : fingertip.x - overhang, bottom, reach + overhang, top - bottom);

	[CATransaction begin];
	[CATransaction setDisableActions:YES];
	[self setFrame:frame display:NO];
	_handLayer.frame = CGRectMake(0.0, 0.0, NSWidth(frame), NSHeight(frame));
	_handLayer.contentsScale = _scale;
	_handLayer.contents = (__bridge_transfer id)[self copyHandImageOfSize:frame.size fingertip:NSMakePoint(fingertip.x - NSMinX(frame), fingertip.y - NSMinY(frame))];
	[CATransaction commit];

	[self orderFrontRegardless];

	if(!_isPointing)
	{
		_isPointing = YES;
		CABasicAnimation* animation = [self slideAnimation];
		animation.fromValue = animation.toValue;
		animation.toValue = [NSValue valueWithSize:NSZeroSize];
		animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
		[_handLayer addAnimation:animation forKey:@"slide"];
	}
}

- (void)leave
{
	if(!_isPointing)
	{
		return;
	}

	_isPointing = NO;
	[CATransaction begin];
	[CATransaction setCompletionBlock:^{
		if(!self->_isPointing)
		{
			[self orderOut:nil];
			self->_handLayer.contents = nil;
			[self->_handLayer removeAnimationForKey:@"slide"];
		}
	}];
	CABasicAnimation* animation = [self slideAnimation];
	animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
	animation.fillMode = kCAFillModeForwards;
	animation.removedOnCompletion = NO;
	[_handLayer addAnimation:animation forKey:@"slide"];
	[CATransaction commit];
}

// Slides the hand off the screen, along its sleeve.
- (CABasicAnimation*)slideAnimation
{
	CGPoint sleeve = CGPointApplyAffineTransform(LNHandSleeveDirection, CGAffineTransformMakeRotation(_angle));
	CGFloat distance = NSWidth(self.frame) / -sleeve.x;
	CABasicAnimation* animation = [CABasicAnimation animationWithKeyPath:@"transform.translation"];
	animation.fromValue = [NSValue valueWithSize:NSZeroSize];
	animation.toValue = [NSValue valueWithSize:NSMakeSize((_fromLeft ? 1.0 : -1.0) * distance * sleeve.x, -distance * sleeve.y)];
	animation.duration = 0.7;
	return animation;
}

- (CGImageRef)copyHandImageOfSize:(NSSize)size fingertip:(NSPoint)fingertip CF_RETURNS_RETAINED
{
	NSData* data = [NSData dataWithBytesNoCopy:(void*)_hand->data length:_hand->length freeWhenDone:NO];
	CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
	CGImageRef image = source != NULL ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
	if(source != NULL)
	{
		CFRelease(source);
	}
	if(image == NULL)
	{
		return NULL;
	}

	CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)ceil(size.width * _scale), (size_t)ceil(size.height * _scale), 8, 0, colorSpace, (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
	CGColorSpaceRelease(colorSpace);
	CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);

	// To the picture's coordinates. The picture's sleeve goes to the left; mirror it to come from the right.
	CGContextScaleCTM(ctx, _scale, _scale);
	CGContextTranslateCTM(ctx, fingertip.x, fingertip.y);
	CGContextScaleCTM(ctx, _fromLeft ? LNHandScale : -LNHandScale, -LNHandScale);
	CGContextRotateCTM(ctx, _angle);
	CGContextTranslateCTM(ctx, -_hand->fingertip.x, -_hand->fingertip.y);

	// The sleeve ends outside the window: beyond both corners at the side of the screen.
	CGPoint sleeve = CGPointApplyAffineTransform(LNHandSleeveDirection, CGAffineTransformMakeRotation(_angle));
	CGFloat reach = _fromLeft ? fingertip.x : size.width - fingertip.x;
	CGFloat length = _hand->fingertip.x * LNHandSleeveDirection.x + _hand->fingertip.y * LNHandSleeveDirection.y - reach / LNHandScale * sleeve.x + MAX(fingertip.y * sleeve.y, (fingertip.y - size.height) * sleeve.y) / LNHandScale;
	LNHandDraw(ctx, image, length);

	CGImageRef handImage = CGBitmapContextCreateImage(ctx);
	CGContextRelease(ctx);
	CGImageRelease(image);
	return handImage;
}

@end

static const LNMenuBarHand* const LNMenuBarHands[] = { &LNPointingHand, &LNMiddleFingerHand };
static const NSUInteger LNMenuBarHandCount = sizeof(LNMenuBarHands) / sizeof(LNMenuBarHands[0]);

// The windows of each hand, by display ID.
static NSMutableDictionary<NSNumber*, LNMenuBarHandWindow*>* LNMenuBarHandWindows[sizeof(LNMenuBarHands) / sizeof(LNMenuBarHands[0])];
static BOOL LNMenuBarHandIsBatteryLow;

static NSView* LNMenuBarFindItem(NSView* view, NSString* identifierPrefix)
{
	if(view.hidden)
	{
		return nil;
	}

	if([view.accessibilityIdentifier hasPrefix:identifierPrefix])
	{
		return view;
	}

	for(NSView* subview in view.subviews)
	{
		NSView* item = LNMenuBarFindItem(subview, identifierPrefix);
		if(item != nil)
		{
			return item;
		}
	}

	return nil;
}

// The item's frame on the screen, or an empty rectangle without one. A display has a menu bar for its desktops and one for each
// full screen space, with the same items.
static NSRect LNMenuBarItemFrame(NSScreen* screen, NSString* identifierPrefix)
{
	for(NSWindow* window in NSApp.windows)
	{
		if([window isKindOfClass:LNMenuBarHandWindow.class] || !window.visible || !NSEqualRects(window.screen.frame, screen.frame))
		{
			continue;
		}

		NSView* item = LNMenuBarFindItem(window.contentView, identifierPrefix);
		NSRect frame = item != nil ? [window convertRectToScreen:[item convertRect:item.bounds toView:nil]] : NSZeroRect;
		if(!NSIsEmptyRect(frame) && NSContainsRect(screen.frame, frame))
		{
			return frame;
		}
	}

	return NSZeroRect;
}

typedef NS_ENUM(NSInteger, LNMenuBarState)
{
	LNMenuBarStateHidden,
	LNMenuBarStateMoving,
	LNMenuBarStateShown,
};

// MenuBarAgent's windows stay in place when the menu bar hides, as in full screen. The window server shows their contents in its
// own windows, which move off the screen, or sideways with their space.
static LNMenuBarState LNMenuBarStateOnDisplay(CGDirectDisplayID display, NSArray<NSDictionary*>* onScreenWindows)
{
	CGRect displayBounds = CGDisplayBounds(display);
	LNMenuBarState state = LNMenuBarStateHidden;
	for(NSDictionary* window in onScreenWindows)
	{
		CGRect bounds;
		if([window[(__bridge id)kCGWindowLayer] integerValue] != NSMainMenuWindowLevel ||
		   ![window[(__bridge id)kCGWindowOwnerName] isEqualToString:@"Window Server"] ||
		   !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &bounds) ||
		   !CGRectIntersectsRect(bounds, displayBounds))
		{
			continue;
		}

		if(CGPointEqualToPoint(bounds.origin, displayBounds.origin))
		{
			return LNMenuBarStateShown;
		}
		state = LNMenuBarStateMoving;
	}

	return state;
}

static void LNMenuBarHandUpdate(void)
{
	NSArray<NSDictionary*>* onScreenWindows = nil;
	NSMutableSet<NSNumber*>* displays = [NSMutableSet new];
	BOOL isMoving = NO;

	for(NSScreen* screen in NSScreen.screens)
	{
		NSNumber* display = screen.deviceDescription[@"NSScreenNumber"];
		[displays addObject:display];

		for(NSUInteger i = 0; i < LNMenuBarHandCount; i++)
		{
			const LNMenuBarHand* hand = LNMenuBarHands[i];
			BOOL isEnabled = hand != &LNPointingHand || LNMenuBarHandIsBatteryLow;
			NSRect item = isEnabled ? LNMenuBarItemFrame(screen, hand->itemIdentifierPrefix) : NSZeroRect;

			LNMenuBarState state = LNMenuBarStateHidden;
			if(!NSIsEmptyRect(item))
			{
				if(onScreenWindows == nil)
				{
					onScreenWindows = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID));
				}
				state = LNMenuBarStateOnDisplay(display.unsignedIntValue, onScreenWindows);
			}

			switch(state)
			{
				case LNMenuBarStateHidden:
					[LNMenuBarHandWindows[i][display] leave];
					break;
				case LNMenuBarStateMoving:
					isMoving = YES;
					break;
				case LNMenuBarStateShown:
					if(LNMenuBarHandWindows[i][display] == nil)
					{
						LNMenuBarHandWindows[i][display] = [[LNMenuBarHandWindow alloc] initWithHand:hand];
					}
					[LNMenuBarHandWindows[i][display] pointAtRect:item onScreen:screen];
					break;
			}
		}
	}

	// Disconnected displays.
	for(NSUInteger i = 0; i < LNMenuBarHandCount; i++)
	{
		for(NSNumber* display in LNMenuBarHandWindows[i].allKeys)
		{
			if(![displays containsObject:display])
			{
				[LNMenuBarHandWindows[i][display] close];
				[LNMenuBarHandWindows[i] removeObjectForKey:display];
			}
		}
	}

	// Leave the hands as they are until the menu bar stops, and check again, as nothing else may happen here by then.
	static BOOL isCheckScheduled;
	if(isMoving && !isCheckScheduled)
	{
		isCheckScheduled = YES;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			isCheckScheduled = NO;
			LNMenuBarHandUpdate();
		});
	}
}

static void LNMenuBarHandPowerSourcesChanged(void* context)
{
	NSInteger percent = LNBatteryDischargingPercent();
	LNMenuBarHandIsBatteryLow = percent >= 0 && percent < LNMenuBarHandBatteryPercent;
	LNMenuBarHandUpdate();
}

void LNMenuBarHandInstall(void)
{
	for(NSUInteger i = 0; i < LNMenuBarHandCount; i++)
	{
		LNMenuBarHandWindows[i] = [NSMutableDictionary new];
	}

	// Windows need the app's connection to the window server, so start once the app has finished launching.
	__block id launchObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification* note) {
		[NSNotificationCenter.defaultCenter removeObserver:launchObserver];
		launchObserver = nil;

		CFRunLoopSourceRef source = IOPSNotificationCreateRunLoopSource(LNMenuBarHandPowerSourcesChanged, NULL);
		if(source != NULL)
		{
			CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
			CFRelease(source);
		}

		// Items come, go and move, and the menu bar can hide, so check them whenever the main thread is done with its work.
		CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting, true, 0, ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
			LNMenuBarHandUpdate();
		});
		CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
		CFRelease(observer);

		LNMenuBarHandPowerSourcesChanged(NULL);
	}];
}
