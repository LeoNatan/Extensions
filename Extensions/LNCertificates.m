//
//  LNCertificates.m
//  Extensions
//
//  Created by Léo Natan on 12/26/26.
//

#import "LNCertificates.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <Security/Security.h>

// Safari's certificate sheet (SFCertificateTrustPanel) lists the site's certificate chain, but can't export from it, other
// than by dragging the selected certificate's icon to a folder. Add a context menu to the list, with an item that saves the
// clicked certificate to a file, and a button next to OK that does the same for the certificate shown below the list. The
// panel can list two chains, with header and separator rows; -_rowAt: tells what a row is, and each chain has its own
// models.
// The models are SFCertificateDisplayData objects since macOS 27.4, and SFCertificateData objects before it, which the
// panel and its certificate view return from methods with other names.
typedef struct
{
	NSInteger kind;
	BOOL isQWAC;
	NSInteger chainRow;
} LNCertificatePanelRow;

static const NSInteger LNCertificatePanelRowKindCertificate = 2;

@protocol LNCertificateDisplayData <NSObject>

@property (readonly) NSString* title;
@property (readonly) NSString* certTitle; // Before macOS 27.4
@property (readonly) SecCertificateRef certificate;
@property SecTrustRef trust;

@end

@protocol LNCertificateView <NSObject>

- (id<LNCertificateDisplayData>)_certificateDisplayData;
- (id<LNCertificateDisplayData>)_certificateData; // Before macOS 27.4

@end

@protocol LNCertificateTrustPanel <NSObject>

- (NSTableView*)_certTable;
- (id<LNCertificateView>)_certView;
- (NSButton*)_alternateButton;
- (NSString*)_alternateButtonTitle;
- (void)setAlternateButtonTitle:(NSString*)title;
- (LNCertificatePanelRow)_rowAt:(NSInteger)row;
- (id<LNCertificateDisplayData>)_modelAtIndex:(NSInteger)index;
- (id<LNCertificateDisplayData>)_dataAtIndex:(NSInteger)index; // Before macOS 27.4
- (id<LNCertificateDisplayData>)_qwacDataAtChainRow:(NSInteger)row;

@end

typedef struct
{
	__unsafe_unretained NSString* title;
	SecExternalFormat format;
	__unsafe_unretained NSString* filenameExtension;
	BOOL includesChain;
} LNCertificateExportFormat;

// The formats Chrome offers.
static const LNCertificateExportFormat LNCertificateExportFormats[] = {
	{ @"Base64-encoded ASCII, single certificate", kSecFormatPEMSequence, @"pem", NO },
	{ @"Base64-encoded ASCII, certificate chain", kSecFormatPEMSequence, @"pem", YES },
	{ @"DER-encoded binary, single certificate", kSecFormatX509Cert, @"cer", NO },
	{ @"PKCS #7, single certificate", kSecFormatPKCS7, @"p7b", NO },
	{ @"PKCS #7, certificate chain", kSecFormatPKCS7, @"p7b", YES },
};

// The save panel's own format pop-up (showsContentTypes) lists content types, and .pem and .cer files have the same one.
// For the same reason, switch the open panel's extension with the deprecated allowedFileTypes, not allowedContentTypes.
// Setting nameFieldStringValue doesn't work: once the panel is open, the file is still saved with the previous name.
@interface LNCertificateExportOptionsViewController : NSViewController

@property (nonatomic, weak) NSSavePanel* savePanel;
@property (nonatomic, readonly) LNCertificateExportFormat format;

- (instancetype)initWithChainAvailable:(BOOL)chainAvailable;

@end

@implementation LNCertificateExportOptionsViewController
{
	BOOL _chainAvailable;
	NSPopUpButton* _popUpButton;
}

- (instancetype)initWithChainAvailable:(BOOL)chainAvailable
{
	self = [super initWithNibName:nil bundle:nil];
	if(self)
	{
		_chainAvailable = chainAvailable;
	}

	return self;
}

// The same layout as Safari's options for saving a page (FileFormatAccessoryView.nib).
- (void)loadView
{
	_popUpButton = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
	_popUpButton.autoenablesItems = NO;
	_popUpButton.target = self;
	_popUpButton.action = @selector(_formatChanged:);
	for(NSUInteger idx = 0; idx < sizeof(LNCertificateExportFormats) / sizeof(*LNCertificateExportFormats); idx++)
	{
		[_popUpButton addItemWithTitle:LNCertificateExportFormats[idx].title];
		_popUpButton.lastItem.enabled = _chainAvailable || LNCertificateExportFormats[idx].includesChain == NO;
	}

	NSStackView* formatStackView = [NSStackView stackViewWithViews:@[[NSTextField labelWithString:@"Format:"], _popUpButton]];
	formatStackView.spacing = 8;

	NSStackView* stackView = [NSStackView stackViewWithViews:@[formatStackView]];
	stackView.orientation = NSUserInterfaceLayoutOrientationVertical;
	stackView.alignment = NSLayoutAttributeCenterX;
	stackView.edgeInsets = NSEdgeInsetsMake(10, 20, 10, 20);
	self.view = stackView;
}

- (LNCertificateExportFormat)format
{
	[self loadViewIfNeeded];

	return LNCertificateExportFormats[_popUpButton.indexOfSelectedItem];
}

- (void)setSavePanel:(NSSavePanel*)savePanel
{
	_savePanel = savePanel;
	[self _updateAllowedFileTypes];
}

- (void)_updateAllowedFileTypes
{
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
	self.savePanel.allowedFileTypes = @[self.format.filenameExtension];
#pragma clang diagnostic pop
}

- (void)_formatChanged:(id)sender
{
	[self _updateAllowedFileTypes];
}

@end

@interface LNCertificateExportMenu : NSMenu <NSMenuDelegate>

@end

@implementation LNCertificateExportMenu
{
	__weak NSTableView* _tableView;
	__weak id<LNCertificateTrustPanel> _panel;
}

- (instancetype)initWithPanel:(id<LNCertificateTrustPanel>)panel
{
	self = [super initWithTitle:@""];
	if(self)
	{
		_panel = panel;
		_tableView = panel._certTable;
		self.delegate = self;
	}

	return self;
}

- (id<LNCertificateDisplayData>)_modelAtTableRow:(NSInteger)tableRow
{
	if(tableRow < 0)
	{
		return nil;
	}

	LNCertificatePanelRow row = [_panel _rowAt:tableRow];
	if(row.kind != LNCertificatePanelRowKindCertificate)
	{
		return nil;
	}

	if(row.isQWAC)
	{
		return [_panel _qwacDataAtChainRow:row.chainRow];
	}

	return [_panel respondsToSelector:@selector(_modelAtIndex:)] ? [_panel _modelAtIndex:row.chainRow] : [_panel _dataAtIndex:row.chainRow];
}

// The certificate, followed by the ones above it in its chain, up to the root. A root that comes with the system is left
// out, since whoever verifies the certificate already has it.
- (NSArray*)_chainForModel:(id<LNCertificateDisplayData>)model
{
	NSMutableArray* chain = [NSMutableArray arrayWithObject:(__bridge id)model.certificate];

	NSInteger tableRow = _tableView.numberOfRows - 1;
	while(tableRow >= 0 && [self _modelAtTableRow:tableRow] != model)
	{
		tableRow -= 1;
	}

	CFArrayRef copiedRoots = NULL;
	SecTrustSettingsCopyCertificates(kSecTrustSettingsDomainSystem, &copiedRoots);
	NSArray* systemRoots = CFBridgingRelease(copiedRoots);

	// A header or a separator row ends the chain.
	id<LNCertificateDisplayData> issuer = nil;
	while((issuer = [self _modelAtTableRow:--tableRow]) != nil)
	{
		id certificate = (__bridge id)issuer.certificate;
		if([systemRoots containsObject:certificate] == NO)
		{
			[chain addObject:certificate];
		}
	}

	return chain;
}

- (void)menuNeedsUpdate:(NSMenu*)menu
{
	[self removeAllItems];

	id<LNCertificateDisplayData> model = [self _modelAtTableRow:_tableView.clickedRow];
	if(model.certificate == NULL)
	{
		return;
	}

	NSMenuItem* item = [self addItemWithTitle:@"Export" action:@selector(_exportClickedCertificate:) keyEquivalent:@""];
	item.target = self;
	item.representedObject = model;
}

- (void)_exportClickedCertificate:(NSMenuItem*)sender
{
	[self _export:sender.representedObject];
}

- (void)_exportShownCertificate:(NSButton*)sender
{
	id<LNCertificateView> certView = _panel._certView;
	[self _export:[certView respondsToSelector:@selector(_certificateDisplayData)] ? certView._certificateDisplayData : certView._certificateData];
}

- (void)_export:(id<LNCertificateDisplayData>)model
{
	if(model.certificate == NULL)
	{
		return;
	}

	NSWindow* window = _tableView.window;

	NSArray* chain = [self _chainForModel:model];

	LNCertificateExportOptionsViewController* optionsViewController = [[LNCertificateExportOptionsViewController alloc] initWithChainAvailable:chain.count > 1];

	NSSavePanel* savePanel = [NSSavePanel savePanel];
	optionsViewController.savePanel = savePanel;
	NSString* title = [model respondsToSelector:@selector(title)] ? model.title : model.certTitle;
	savePanel.nameFieldStringValue = [title stringByAppendingPathExtension:optionsViewController.format.filenameExtension];
	savePanel.accessoryView = optionsViewController.view;
	[savePanel beginSheetModalForWindow:window completionHandler:^(NSModalResponse result) {
		if(result != NSModalResponseOK)
		{
			return;
		}

		CFDataRef exportedData = NULL;
		LNCertificateExportFormat format = optionsViewController.format;
		CFTypeRef exportedItems = format.includesChain ? (__bridge CFTypeRef)chain : model.certificate;
		OSStatus status = SecItemExport(exportedItems, format.format, 0, NULL, &exportedData);
		NSData* data = CFBridgingRelease(exportedData);
		NSError* error = nil;
		if(status != errSecSuccess)
		{
			error = [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
		}
		else
		{
			[data writeToURL:savePanel.URL options:NSDataWritingAtomic error:&error];
		}

		if(error != nil)
		{
			[[NSAlert alertWithError:error] beginSheetModalForWindow:window completionHandler:nil];
		}
	}];
}

@end

void LNCertificatesInstallSafariExport(void)
{
	Class cls = NSClassFromString(@"SFCertificateTrustPanel");
	for(NSString* name in @[@"_certTable", @"_certView", @"_alternateButton", @"_alternateButtonTitle", @"setAlternateButtonTitle:", @"_rowAt:", @"_qwacDataAtChainRow:"])
	{
		if([cls instancesRespondToSelector:NSSelectorFromString(name)] == NO)
		{
			return;
		}
	}

	if([cls instancesRespondToSelector:@selector(_modelAtIndex:)] == NO && [cls instancesRespondToSelector:@selector(_dataAtIndex:)] == NO)
	{
		return;
	}

	Class viewClass = NSClassFromString(@"SFCertificateView");
	if([viewClass instancesRespondToSelector:@selector(_certificateDisplayData)] == NO && [viewClass instancesRespondToSelector:@selector(_certificateData)] == NO)
	{
		return;
	}

	// Loads the panel's views and lays them out, each time it is about to be shown.
	SEL sel = NSSelectorFromString(@"_prepPanel:message:showGroup:");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	NSInteger (*orig)(id, SEL, SecTrustRef, NSString*, BOOL) = (void*)method_getImplementation(m);
	method_setImplementation(m, imp_implementationWithBlock(^(id<LNCertificateTrustPanel> _self, SecTrustRef trust, NSString* message, BOOL showGroup) {
		// The alternate button is hidden when it has no title. Set the title first, so the layout includes the button.
		BOOL addsExportButton = _self._alternateButtonTitle == nil;
		if(addsExportButton)
		{
			[_self setAlternateButtonTitle:@"Export"];
		}

		NSInteger rv = orig(_self, sel, trust, message, showGroup);

		LNCertificateExportMenu* menu = [[LNCertificateExportMenu alloc] initWithPanel:_self];
		_self._certTable.menu = menu;
		if(addsExportButton)
		{
			_self._alternateButton.target = menu;
			_self._alternateButton.action = @selector(_exportShownCertificate:);
			// The panel's alternate button is its Cancel button, which Escape presses. Without it, Escape presses the
			// invisible button the panel adds for closing.
			_self._alternateButton.keyEquivalent = @"";
		}

		return rv;
	}));
}

// Opening a certificate file (Finder double-click, open, Quick Look's "Open with Keychain Access") hands it to Keychain
// Access, which imports it: -[KeychainApp application:openFiles:] keeps the paths and, once launched, passes them to
// -[KeychainApp processPassedInFiles:]; on launch, the kept paths go there too. Show each file that has certificates in a
// window of its own instead, with the system's certificate panel (SFCertificatePanel), which lists the chain if the file has
// one, and an Install button that passes the file on as before. Other files (keychains, certificate requests, encrypted
// messages) go on directly.
// Go by the contents, not the type: most of the extensions Keychain Access opens (p7b, p7c, p7s, cert…) have no declared
// type.
// The panel only runs as a sheet or a modal dialog, so have it prepare its window, as it does before running it, and show
// that window here.
@protocol LNCertificatePanel <NSTableViewDataSource>

- (NSWindow*)_panel;
- (NSTableView*)_certTable;
- (NSArray*)_certificates;
- (NSArray<id<LNCertificateDisplayData>>*)_certModelArray; // Since macOS 27.4
- (NSArray<id<LNCertificateDisplayData>>*)_certDataArray;
- (NSButton*)_defaultButton;
- (NSButton*)_alternateButton;
- (SecTrustRef)_trust;
- (void)_setCertificates:(NSArray*)certificates;
- (NSInteger)_prepPanel:(SecTrustRef)trust showGroup:(BOOL)showGroup;
- (void)setDefaultButtonTitle:(NSString*)title;
- (void)setAlternateButtonTitle:(NSString*)title;

@end

static BOOL LNCertificateIsIssuedBy(id certificate, id issuer)
{
	NSData* issuerName = CFBridgingRelease(SecCertificateCopyNormalizedIssuerSequence((__bridge SecCertificateRef)certificate));
	NSData* subjectName = CFBridgingRelease(SecCertificateCopyNormalizedSubjectSequence((__bridge SecCertificateRef)issuer));

	return [certificate isEqual:issuer] == NO && [issuerName isEqualToData:subjectName];
}

@interface LNCertificateWindowController : NSWindowController <NSWindowDelegate, NSTableViewDataSource>

@property (nonatomic, readonly) NSString* path;

- (instancetype)initWithPath:(NSString*)path certificates:(NSArray*)certificates;

@end

static NSMutableArray<LNCertificateWindowController*>* LNKeychainAccessCertificateWindowControllers;
static Class LNKeychainAccessPanelClass;
static void (^LNKeychainAccessInstallFile)(NSString* path);

@implementation LNCertificateWindowController
{
	id<LNCertificatePanel> _certificatePanel;
	NSArray<NSNumber*>* _levels;
}

- (instancetype)initWithPath:(NSString*)path certificates:(NSArray*)certificates
{
	// The panel evaluates the first certificate, and lists its chain. A file can start with the issuer instead.
	NSUInteger firstIdx = [certificates indexOfObjectPassingTest:^BOOL(id certificate, NSUInteger idx, BOOL* stop) {
		for(id other in certificates)
		{
			if(LNCertificateIsIssuedBy(other, certificate))
			{
				return NO;
			}
		}

		return YES;
	}];
	if(firstIdx != NSNotFound && firstIdx > 0)
	{
		NSMutableArray* sortedCertificates = certificates.mutableCopy;
		[sortedCertificates removeObjectAtIndex:firstIdx];
		[sortedCertificates insertObject:certificates[firstIdx] atIndex:0];
		certificates = sortedCertificates;
	}

	id<LNCertificatePanel> certificatePanel = [LNKeychainAccessPanelClass new];
	[certificatePanel setDefaultButtonTitle:@"OK"];
	[certificatePanel setAlternateButtonTitle:@"Install"];
	[certificatePanel _setCertificates:certificates];
	[certificatePanel _prepPanel:certificatePanel._trust showGroup:certificates.count > 1];

	NSWindow* window = certificatePanel._panel;
	if(window == nil)
	{
		return nil;
	}

	self = [super initWithWindow:window];
	if(self)
	{
		_path = path.copy;
		_certificatePanel = certificatePanel;
		[self _listCertificatesOutsideChain:certificates];

		window.releasedWhenClosed = NO;
		window.styleMask |= NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
		window.title = path.lastPathComponent;
		window.representedURL = [NSURL fileURLWithPath:path];
		window.delegate = self;

		certificatePanel._defaultButton.target = self;
		certificatePanel._defaultButton.action = @selector(close);

		// The panel's alternate button is its Cancel button, which Escape presses.
		certificatePanel._alternateButton.target = self;
		certificatePanel._alternateButton.action = @selector(install:);
		certificatePanel._alternateButton.keyEquivalent = @"";
	}

	return self;
}

// The panel drops the certificates that aren't in the chain. If there are any, list them too, each under its issuer.
- (void)_listCertificatesOutsideChain:(NSArray*)certificates
{
	NSMutableArray* remaining = _certificatePanel._certificates.mutableCopy;
	id shownCertificate = remaining.firstObject;
	NSUInteger chainCount = remaining.count;
	for(id certificate in certificates)
	{
		if([remaining containsObject:certificate] == NO)
		{
			[remaining addObject:certificate];
		}
	}

	if(remaining.count == chainCount)
	{
		return;
	}

	NSMutableArray* rows = [NSMutableArray new];
	NSMutableArray<NSNumber*>* levels = [NSMutableArray new];
	while(remaining.count > 0)
	{
		// Certificates that issued each other have no top one, so start with any of them.
		NSUInteger topIdx = [remaining indexOfObjectPassingTest:^BOOL(id certificate, NSUInteger idx, BOOL* stop) {
			for(id other in remaining)
			{
				if(LNCertificateIsIssuedBy(certificate, other))
				{
					return NO;
				}
			}

			return YES;
		}];
		topIdx = topIdx == NSNotFound ? 0 : topIdx;

		NSUInteger rowIdx = rows.count;
		[rows addObject:remaining[topIdx]];
		[levels addObject:@0];
		[remaining removeObjectAtIndex:topIdx];

		for(; rowIdx < rows.count; rowIdx++)
		{
			for(id certificate in remaining.reverseObjectEnumerator.allObjects)
			{
				if(LNCertificateIsIssuedBy(certificate, rows[rowIdx]))
				{
					[rows insertObject:certificate atIndex:rowIdx + 1];
					[levels insertObject:@(levels[rowIdx].integerValue + 1) atIndex:rowIdx + 1];
					[remaining removeObject:certificate];
				}
			}
		}
	}

	// The panel lists its certificates from the last to the first.
	_levels = levels;
	NSArray* listedCertificates = rows.reverseObjectEnumerator.allObjects;
	[_certificatePanel _setCertificates:listedCertificates];

	// They all have the first certificate's trust, which would show its status for each of them. Give each its own.
	CFArrayRef copiedPolicies = NULL;
	SecTrustCopyPolicies(_certificatePanel._trust, &copiedPolicies);
	NSArray* policies = CFBridgingRelease(copiedPolicies);
	[listedCertificates enumerateObjectsUsingBlock:^(id certificate, NSUInteger idx, BOOL* stop) {
		SecTrustRef trust = NULL;
		if(SecTrustCreateWithCertificates((__bridge CFArrayRef)[@[certificate] arrayByAddingObjectsFromArray:rows], (__bridge CFArrayRef)policies, &trust) != errSecSuccess)
		{
			return;
		}

		if([_certificatePanel respondsToSelector:@selector(_certModelArray)])
		{
			_certificatePanel._certModelArray[idx].trust = trust;
		}
		_certificatePanel._certDataArray[idx].trust = trust;
		CFRelease(trust);
	}];

	NSTableView* tableView = _certificatePanel._certTable;
	tableView.dataSource = self;
	[tableView reloadData];

	NSUInteger shownRow = [rows indexOfObject:shownCertificate];
	[tableView selectRowIndexes:[NSIndexSet indexSetWithIndex:shownRow] byExtendingSelection:NO];
	[tableView scrollRowToVisible:shownRow];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView
{
	return [_certificatePanel numberOfRowsInTableView:tableView];
}

// The panel indents each row under the previous one, with text before the icon. Take that text from the row that has the
// right level.
- (id)tableView:(NSTableView*)tableView objectValueForTableColumn:(NSTableColumn*)tableColumn row:(NSInteger)row
{
	NSString* icon = [NSString stringWithFormat:@"%C", (unichar)NSAttachmentCharacter];
	NSMutableAttributedString* value = [[_certificatePanel tableView:tableView objectValueForTableColumn:tableColumn row:row] mutableCopy];
	NSAttributedString* levelValue = [_certificatePanel tableView:tableView objectValueForTableColumn:tableColumn row:_levels[row].integerValue];
	NSUInteger length = [value.string rangeOfString:icon].location;
	NSUInteger levelLength = [levelValue.string rangeOfString:icon].location;
	if(length != NSNotFound && levelLength != NSNotFound)
	{
		[value replaceCharactersInRange:NSMakeRange(0, length) withAttributedString:[levelValue attributedSubstringFromRange:NSMakeRange(0, levelLength)]];
	}

	return value;
}

- (void)install:(id)sender
{
	NSString* path = self.path;
	[self close];
	LNKeychainAccessInstallFile(path);
}

- (void)windowWillClose:(NSNotification*)notification
{
	// Not right away: the window, and the button that closed it, still use the controller and the panel.
	dispatch_async(dispatch_get_main_queue(), ^{
		[LNKeychainAccessCertificateWindowControllers removeObject:self];
	});
}

@end

static NSString* LNKeychainAccessAskPassword(NSString* path, BOOL isRetry)
{
	NSSecureTextField* passwordField = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 230, 22)];

	NSAlert* alert = [NSAlert new];
	alert.messageText = [NSString stringWithFormat:@"Enter the password for “%@”.", path.lastPathComponent];
	alert.informativeText = isRetry ? @"The password you entered is incorrect." : @"";
	alert.accessoryView = passwordField;
	[alert addButtonWithTitle:@"OK"];
	[alert addButtonWithTitle:@"Cancel"];
	alert.window.initialFirstResponder = passwordField;

	return [alert runModal] == NSAlertFirstButtonReturn ? passwordField.stringValue : nil;
}

// The certificates are encrypted too, so this needs the password. The items are kept in memory, not added to a keychain.
static NSArray* LNKeychainAccessPKCS12Certificates(NSString* path, NSData* data, BOOL* cancelled)
{
	CFArrayRef importedItems = NULL;
	OSStatus status = errSecAuthFailed;
	for(BOOL isRetry = NO; status == errSecAuthFailed; isRetry = YES)
	{
		NSString* password = LNKeychainAccessAskPassword(path, isRetry);
		if(password == nil)
		{
			*cancelled = YES;

			return nil;
		}

		status = SecPKCS12Import((__bridge CFDataRef)data, (__bridge CFDictionaryRef)@{
			(__bridge id)kSecImportExportPassphrase: password,
			(__bridge id)kSecImportToMemoryOnly: @YES,
		}, &importedItems);
	}

	NSMutableArray* certificates = [NSMutableArray new];
	for(NSDictionary* item in CFBridgingRelease(importedItems))
	{
		[certificates addObjectsFromArray:item[(__bridge id)kSecImportItemCertChain] ?: @[]];
	}

	return certificates;
}

static NSArray* LNKeychainAccessCertificates(NSString* path, BOOL* cancelled)
{
	NSData* data = [NSData dataWithContentsOfFile:path];
	if(data == nil)
	{
		return nil;
	}

	if([@[@"p12", @"pfx", @"pkcs12"] containsObject:path.pathExtension.lowercaseString])
	{
		return LNKeychainAccessPKCS12Certificates(path, data, cancelled);
	}

	// Binary PKCS #7 is only recognized by the file name's extension.
	CFArrayRef importedItems = NULL;
	SecItemImport((__bridge CFDataRef)data, (__bridge CFStringRef)path.lastPathComponent, NULL, NULL, 0, NULL, NULL, &importedItems);

	NSMutableArray* certificates = [NSMutableArray new];
	for(id item in CFBridgingRelease(importedItems))
	{
		if(CFGetTypeID((__bridge CFTypeRef)item) == SecCertificateGetTypeID())
		{
			[certificates addObject:item];
		}
	}

	return certificates;
}

void LNCertificatesInstallKeychainAccessPreview(void)
{
	Class cls = NSClassFromString(@"KeychainApp");
	SEL sel = NSSelectorFromString(@"processPassedInFiles:");
	Method m = class_getInstanceMethod(cls, sel);
	if(m == NULL)
	{
		return;
	}

	LNKeychainAccessPanelClass = NSClassFromString(@"SFCertificatePanel");
	for(NSString* name in @[@"_panel", @"_defaultButton", @"_alternateButton", @"_trust", @"_setCertificates:", @"_prepPanel:showGroup:", @"_certTable", @"_certificates", @"_certDataArray"])
	{
		if([LNKeychainAccessPanelClass instancesRespondToSelector:NSSelectorFromString(name)] == NO)
		{
			return;
		}
	}

	LNKeychainAccessCertificateWindowControllers = [NSMutableArray new];

	void (*orig)(id, SEL, NSArray<NSString*>*) = (void*)method_getImplementation(m);
	LNKeychainAccessInstallFile = ^(NSString* path) {
		orig(NSApp, sel, @[path]);
	};

	__block NSPoint cascadePoint = NSZeroPoint;
	method_setImplementation(m, imp_implementationWithBlock(^(NSApplication* _self, NSArray<NSString*>* files) {
		NSMutableArray<NSString*>* keychains = [NSMutableArray new];
		NSMutableArray<NSString*>* others = [NSMutableArray new];
		for(NSString* file in files)
		{
			BOOL isKeychain = [@[@"keychain", @"keychain-db"] containsObject:file.pathExtension.lowercaseString];
			[isKeychain ? keychains : others addObject:file];
		}

		if(keychains.count > 0 || others.count == 0)
		{
			orig(_self, sel, keychains);
		}

		if(others.count == 0)
		{
			return;
		}

		// On launch, the paths come before the main window is ordered in, which would cover the windows. Not with
		// dispatch_async, since the main queue would be blocked while the password alert is open.
		[NSRunLoop.mainRunLoop performBlock:^{
			[_self activate];

			for(NSString* path in others)
			{
				LNCertificateWindowController* controller = nil;
				for(LNCertificateWindowController* existing in LNKeychainAccessCertificateWindowControllers)
				{
					if([existing.path isEqualToString:path])
					{
						controller = existing;
						break;
					}
				}

				if(controller == nil)
				{
					BOOL cancelled = NO;
					NSArray* certificates = LNKeychainAccessCertificates(path, &cancelled);
					if(cancelled)
					{
						continue;
					}

					if(certificates.count > 0)
					{
						controller = [[LNCertificateWindowController alloc] initWithPath:path certificates:certificates];
					}

					if(controller == nil)
					{
						// Nothing to show. Importing it shows the error.
						LNKeychainAccessInstallFile(path);

						continue;
					}

					// The first window is centered; the others cascade from it.
					if(LNKeychainAccessCertificateWindowControllers.count == 0)
					{
						[controller.window center];
						cascadePoint = NSMakePoint(NSMinX(controller.window.frame), NSMaxY(controller.window.frame));
					}
					cascadePoint = [controller.window cascadeTopLeftFromPoint:cascadePoint];
					[LNKeychainAccessCertificateWindowControllers addObject:controller];
				}

				[controller showWindow:nil];
			}
		}];
	}));
}
