//
//  LNFeatureFlags.m
//  Extensions
//
//  Created by Léo Natan on 11/26/26.
//

#import "LNFeatureFlags.h"
#include <os/lock.h>
#include <string.h>
#include <stdlib.h>
#include <stdatomic.h>

#pragma mark Recording

// Open addressing table, filled to at most 3/4. Distinct flags per process are usually in the hundreds, so this is
// a 128 KB table (zero-filled, so only touched pages cost memory) plus one copy of each domain and feature string.
#define LNFeatureFlagsTableSize 4096
#define LNFeatureFlagsMaxCount (LNFeatureFlagsTableSize * 3 / 4)

typedef struct {
	uint64_t hash;
	char* domain;
	char* feature;
	uint32_t count;
	bool enabled;
} LNFeatureFlagsEntry;

static LNFeatureFlagsEntry _table[LNFeatureFlagsTableSize];
static uint32_t _usedCount;
static bool _full;
static os_unfair_lock _lock = OS_UNFAIR_LOCK_INIT;
static volatile bool _recordingEnabled;

static NSString* const LNFeatureFlagsRecordingEnabledKey = @"LNFeatureFlagsRecordingEnabled";

static uint64_t LNFeatureFlagsHash(const char* domain, const char* feature)
{
	// FNV-1a over "domain/feature".
	uint64_t hash = 0xcbf29ce484222325ULL;
	for(const char* c = domain; *c; c++)
	{
		hash = (hash ^ (uint8_t)*c) * 0x100000001b3ULL;
	}
	hash = (hash ^ '/') * 0x100000001b3ULL;
	for(const char* c = feature; *c; c++)
	{
		hash = (hash ^ (uint8_t)*c) * 0x100000001b3ULL;
	}

	return hash;
}

void LNFeatureFlagsRecord(const char* domain, const char* feature, bool enabled)
{
	if(!_recordingEnabled || domain == NULL || feature == NULL || !os_unfair_lock_trylock(&_lock))
	{
		return;
	}

	uint64_t hash = LNFeatureFlagsHash(domain, feature);
	for(uint32_t idx = hash & (LNFeatureFlagsTableSize - 1);; idx = (idx + 1) & (LNFeatureFlagsTableSize - 1))
	{
		LNFeatureFlagsEntry* entry = &_table[idx];
		if(entry->domain == NULL)
		{
			if(_usedCount >= LNFeatureFlagsMaxCount)
			{
				_full = true;
				break;
			}

			char* domainCopy = strdup(domain);
			char* featureCopy = strdup(feature);
			if(domainCopy == NULL || featureCopy == NULL)
			{
				free(domainCopy);
				free(featureCopy);
				break;
			}

			entry->hash = hash;
			entry->domain = domainCopy;
			entry->feature = featureCopy;
			entry->count = 1;
			entry->enabled = enabled;
			_usedCount++;
			break;
		}

		if(entry->hash == hash && strcmp(entry->domain, domain) == 0 && strcmp(entry->feature, feature) == 0)
		{
			if(entry->count < UINT32_MAX)
			{
				entry->count++;
			}
			entry->enabled = enabled;
			break;
		}
	}

	os_unfair_lock_unlock(&_lock);
}

#pragma mark Overrides

// Overrides are read on every query, from any thread, so the interposer reads an immutable C snapshot through an atomic
// pointer, with no lock and no Objective-C. Changing an override publishes a new snapshot. The old one is never freed,
// since another thread may still be reading it; overrides change only when edited in the window, so this stays small.
typedef struct {
	char* domain;
	char* feature;
	bool enabled;
} LNFeatureFlagsOverride;

typedef struct {
	uint32_t count;
	LNFeatureFlagsOverride overrides[];
} LNFeatureFlagsOverrideSnapshot;

static _Atomic(LNFeatureFlagsOverrideSnapshot*) _overrideSnapshot;

static NSString* const LNFeatureFlagsOverridesKey = @"LNFeatureFlagsOverrides";

bool LNFeatureFlagsApplyOverride(const char* domain, const char* feature, bool* enabled)
{
	LNFeatureFlagsOverrideSnapshot* snapshot = atomic_load_explicit(&_overrideSnapshot, memory_order_acquire);
	if(snapshot == NULL || domain == NULL || feature == NULL)
	{
		return false;
	}

	for(uint32_t idx = 0; idx < snapshot->count; idx++)
	{
		LNFeatureFlagsOverride* override = &snapshot->overrides[idx];
		if(strcmp(override->feature, feature) == 0 && strcmp(override->domain, domain) == 0)
		{
			*enabled = override->enabled;
			return true;
		}
	}

	return false;
}

// overrides: domain → feature → BOOL
static void LNFeatureFlagsPublishOverrides(NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* overrides)
{
	uint32_t count = 0;
	for(NSDictionary* features in overrides.allValues)
	{
		count += (uint32_t)features.count;
	}

	LNFeatureFlagsOverrideSnapshot* snapshot = NULL;
	if(count > 0)
	{
		snapshot = calloc(1, sizeof(LNFeatureFlagsOverrideSnapshot) + count * sizeof(LNFeatureFlagsOverride));
		if(snapshot == NULL)
		{
			return;
		}

		[overrides enumerateKeysAndObjectsUsingBlock:^(NSString* domain, NSDictionary<NSString*, NSNumber*>* features, BOOL* stop) {
			[features enumerateKeysAndObjectsUsingBlock:^(NSString* feature, NSNumber* enabled, BOOL* stop) {
				char* domainCopy = strdup(domain.UTF8String);
				char* featureCopy = strdup(feature.UTF8String);
				if(domainCopy == NULL || featureCopy == NULL)
				{
					free(domainCopy);
					free(featureCopy);
					return;
				}

				snapshot->overrides[snapshot->count++] = (LNFeatureFlagsOverride){ domainCopy, featureCopy, enabled.boolValue };
			}];
		}];
	}

	atomic_store_explicit(&_overrideSnapshot, snapshot, memory_order_release);
}

@implementation LNExtFeatureFlagRecord

- (instancetype)initWithDomain:(NSString*)domain feature:(NSString*)feature enabled:(BOOL)enabled count:(NSUInteger)count
{
	self = [super init];
	if(self)
	{
		_domain = [domain copy];
		_feature = [feature copy];
		_enabled = enabled;
		_count = count;
	}

	return self;
}

@end

#pragma mark Window

typedef NS_ENUM(NSInteger, LNFeatureFlagsOverrideChoice) {
	LNFeatureFlagsOverrideChoiceDefault = 0,
	LNFeatureFlagsOverrideChoiceEnabled = 1,
	LNFeatureFlagsOverrideChoiceDisabled = 2,
};

// A table row: a recorded flag, an overridden flag, or both.
@interface LNExtFeatureFlagsRow : NSObject

@property (nonatomic, copy) NSString* domain;
@property (nonatomic, copy) NSString* feature;
@property (nonatomic) BOOL recorded;
// The value from the system, before any override. Only meaningful when recorded.
@property (nonatomic) BOOL enabled;
@property (nonatomic) NSUInteger count;
@property (nonatomic) LNFeatureFlagsOverrideChoice override;

@end

@implementation LNExtFeatureFlagsRow

@end

@interface LNExtFeatureFlagsWindowController : NSWindowController <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate>

@end

@implementation LNExtFeatureFlagsWindowController
{
	NSArray<LNExtFeatureFlagsRow*>* _allRows;
	// LNExtFeatureFlagsRow objects, plus NSString section titles (shown as group rows).
	NSArray* _rows;
	NSTableView* _tableView;
	NSSearchField* _searchField;
	NSTextField* _statusLabel;
}

- (instancetype)init
{
	NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 760, 480) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:YES];
	window.minSize = NSMakeSize(480, 200);
	window.releasedWhenClosed = NO;

	self = [super initWithWindow:window];
	if(self)
	{
		window.delegate = self;
		[self _setUpContent];
		[window center];
	}

	return self;
}

- (void)_setUpContent
{
	NSView* contentView = self.window.contentView;

	_searchField = [NSSearchField new];
	_searchField.placeholderString = @"Filter";
	_searchField.delegate = self;
	_searchField.translatesAutoresizingMaskIntoConstraints = NO;

	NSButton* refreshButton = [NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refresh:)];
	refreshButton.translatesAutoresizingMaskIntoConstraints = NO;

	_tableView = [NSTableView new];
	_tableView.dataSource = self;
	_tableView.delegate = self;
	_tableView.usesAlternatingRowBackgroundColors = YES;
	_tableView.allowsMultipleSelection = YES;
	_tableView.style = NSTableViewStyleFullWidth;
	_tableView.rowHeight = 24;

	NSArray* columns = @[
		@[@"domain", @"Domain", @180],
		@[@"feature", @"Feature", @260],
		@[@"enabled", @"Value", @70],
		@[@"count", @"Calls", @60],
		@[@"override", @"Override", @110],
	];
	for(NSArray* column in columns)
	{
		NSTableColumn* tableColumn = [[NSTableColumn alloc] initWithIdentifier:column[0]];
		tableColumn.title = column[1];
		tableColumn.width = [column[2] doubleValue];
		tableColumn.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:column[0] ascending:YES];
		[_tableView addTableColumn:tableColumn];
	}
	_tableView.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"domain" ascending:YES], [NSSortDescriptor sortDescriptorWithKey:@"feature" ascending:YES]];

	NSScrollView* scrollView = [NSScrollView new];
	scrollView.documentView = _tableView;
	scrollView.hasVerticalScroller = YES;
	scrollView.translatesAutoresizingMaskIntoConstraints = NO;

	_statusLabel = [NSTextField labelWithString:@""];
	_statusLabel.textColor = NSColor.secondaryLabelColor;
	_statusLabel.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
	_statusLabel.translatesAutoresizingMaskIntoConstraints = NO;

	[contentView addSubview:_searchField];
	[contentView addSubview:refreshButton];
	[contentView addSubview:scrollView];
	[contentView addSubview:_statusLabel];

	[NSLayoutConstraint activateConstraints:@[
		[_searchField.topAnchor constraintEqualToAnchor:contentView.safeAreaLayoutGuide.topAnchor constant:10],
		[_searchField.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:12],
		[refreshButton.leadingAnchor constraintEqualToAnchor:_searchField.trailingAnchor constant:8],
		[refreshButton.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor constant:-12],
		[refreshButton.centerYAnchor constraintEqualToAnchor:_searchField.centerYAnchor],
		[scrollView.topAnchor constraintEqualToAnchor:_searchField.bottomAnchor constant:10],
		[scrollView.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor],
		[scrollView.trailingAnchor constraintEqualToAnchor:contentView.trailingAnchor],
		[_statusLabel.topAnchor constraintEqualToAnchor:scrollView.bottomAnchor constant:6],
		[_statusLabel.leadingAnchor constraintEqualToAnchor:contentView.leadingAnchor constant:12],
		[_statusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:contentView.trailingAnchor constant:-12],
		[_statusLabel.bottomAnchor constraintEqualToAnchor:contentView.bottomAnchor constant:-8],
	]];
}

// Recorded flags (while recording is on) plus every overridden flag, recorded or not.
- (IBAction)refresh:(id)sender
{
	NSMutableDictionary<NSString*, LNExtFeatureFlagsRow*>* rows = [NSMutableDictionary new];
	LNExtFeatureFlagsRow* (^rowFor)(NSString*, NSString*) = ^LNExtFeatureFlagsRow* (NSString* domain, NSString* feature) {
		// Neither part can contain a NUL, so this key is unique.
		NSString* key = [NSString stringWithFormat:@"%@%C%@", domain, (unichar)0, feature];
		LNExtFeatureFlagsRow* row = rows[key];
		if(row == nil)
		{
			row = [LNExtFeatureFlagsRow new];
			row.domain = domain;
			row.feature = feature;
			rows[key] = row;
		}

		return row;
	};

	if(LNExtFeatureFlags.isRecordingEnabled)
	{
		for(LNExtFeatureFlagRecord* record in LNExtFeatureFlags.records)
		{
			LNExtFeatureFlagsRow* row = rowFor(record.domain, record.feature);
			row.recorded = YES;
			row.enabled = record.isEnabled;
			row.count = record.count;
		}
	}

	[LNExtFeatureFlags.overrides enumerateKeysAndObjectsUsingBlock:^(NSString* domain, NSDictionary<NSString*, NSNumber*>* features, BOOL* stop) {
		[features enumerateKeysAndObjectsUsingBlock:^(NSString* feature, NSNumber* enabled, BOOL* stop) {
			rowFor(domain, feature).override = enabled.boolValue ? LNFeatureFlagsOverrideChoiceEnabled : LNFeatureFlagsOverrideChoiceDisabled;
		}];
	}];

	_allRows = rows.allValues;
	// With recording off, the window only lists overrides.
	self.window.title = [NSString stringWithFormat:@"%@ — %@", LNExtFeatureFlags.isRecordingEnabled ? @"Feature Flags" : @"Overridden Flags", NSProcessInfo.processInfo.processName];
	[self _reloadRows];
}

- (void)_reloadRows
{
	NSString* filter = _searchField.stringValue;
	NSArray<LNExtFeatureFlagsRow*>* rows = _allRows;
	if(filter.length > 0)
	{
		rows = [rows filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(LNExtFeatureFlagsRow* row, NSDictionary* bindings) {
			return [row.domain localizedCaseInsensitiveContainsString:filter] || [row.feature localizedCaseInsensitiveContainsString:filter];
		}]];
	}
	// Overridden flags always come first. With recording on, they get their own section above the requested flags.
	NSPredicate* overridden = [NSPredicate predicateWithBlock:^BOOL(LNExtFeatureFlagsRow* row, NSDictionary* bindings) {
		return row.override != LNFeatureFlagsOverrideChoiceDefault;
	}];
	NSArray<LNExtFeatureFlagsRow*>* overriddenRows = [[rows filteredArrayUsingPredicate:overridden] sortedArrayUsingDescriptors:_tableView.sortDescriptors];
	NSArray<LNExtFeatureFlagsRow*>* otherRows = [[rows filteredArrayUsingPredicate:[NSCompoundPredicate notPredicateWithSubpredicate:overridden]] sortedArrayUsingDescriptors:_tableView.sortDescriptors];
	NSMutableArray* sectionedRows = [NSMutableArray new];
	BOOL showsSections = LNExtFeatureFlags.isRecordingEnabled && overriddenRows.count > 0;
	if(showsSections)
	{
		[sectionedRows addObject:@"Overridden"];
	}
	[sectionedRows addObjectsFromArray:overriddenRows];
	if(showsSections && otherRows.count > 0)
	{
		[sectionedRows addObject:@"Requested"];
	}
	[sectionedRows addObjectsFromArray:otherRows];
	_rows = sectionedRows;
	NSUInteger shownCount = rows.count;
	[_tableView reloadData];

	NSUInteger recordedCount = 0;
	NSUInteger enabledCount = 0;
	NSUInteger overrideCount = 0;
	for(LNExtFeatureFlagsRow* row in _allRows)
	{
		recordedCount += row.recorded;
		enabledCount += row.recorded && row.enabled;
		overrideCount += row.override != LNFeatureFlagsOverrideChoiceDefault;
	}

	NSString* status;
	if(LNExtFeatureFlags.isRecordingEnabled)
	{
		status = [NSString stringWithFormat:@"%lu flags requested, %lu enabled, %lu overridden", (unsigned long)recordedCount, (unsigned long)enabledCount, (unsigned long)overrideCount];
	}
	else
	{
		status = [NSString stringWithFormat:@"Recording is off; showing overrides only (%lu)", (unsigned long)overrideCount];
	}
	if(LNExtFeatureFlags.areOverridesSuspended)
	{
		status = [status stringByAppendingString:@" — overrides are suspended for this launch (Option-Shift held at launch)"];
	}
	if(shownCount != _allRows.count)
	{
		status = [status stringByAppendingFormat:@" — %lu shown", (unsigned long)shownCount];
	}
	if(LNExtFeatureFlags.isRecordingEnabled && LNExtFeatureFlags.isFull)
	{
		status = [status stringByAppendingString:@" — table full, new flags are not recorded"];
	}
	_statusLabel.stringValue = status;
}

- (void)controlTextDidChange:(NSNotification*)note
{
	[self _reloadRows];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView
{
	return _rows.count;
}

- (BOOL)tableView:(NSTableView*)tableView isGroupRow:(NSInteger)rowIndex
{
	return [_rows[rowIndex] isKindOfClass:NSString.class];
}

- (CGFloat)tableView:(NSTableView*)tableView heightOfRow:(NSInteger)rowIndex
{
	return [_rows[rowIndex] isKindOfClass:NSString.class] ? 26 : tableView.rowHeight;
}

- (BOOL)tableView:(NSTableView*)tableView shouldSelectRow:(NSInteger)rowIndex
{
	return ![_rows[rowIndex] isKindOfClass:NSString.class];
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)tableColumn row:(NSInteger)rowIndex
{
	if([_rows[rowIndex] isKindOfClass:NSString.class])
	{
		// Group rows get a single view spanning the row (tableColumn is nil).
		NSTableCellView* cell = [tableView makeViewWithIdentifier:@"section" owner:self];
		if(cell == nil)
		{
			cell = [NSTableCellView new];
			cell.identifier = @"section";

			NSTextField* label = [NSTextField labelWithString:@""];
			label.font = [NSFont boldSystemFontOfSize:NSFont.smallSystemFontSize];
			label.textColor = NSColor.secondaryLabelColor;
			label.translatesAutoresizingMaskIntoConstraints = NO;
			[cell addSubview:label];
			cell.textField = label;

			[NSLayoutConstraint activateConstraints:@[
				[label.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:4],
				[label.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor constant:-4],
				[label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
			]];
		}
		cell.textField.stringValue = _rows[rowIndex];

		return cell;
	}

	LNExtFeatureFlagsRow* row = _rows[rowIndex];
	NSString* identifier = tableColumn.identifier;

	if([identifier isEqualToString:@"override"])
	{
		NSTableCellView* cell = [tableView makeViewWithIdentifier:identifier owner:self];
		NSPopUpButton* popUp = cell.subviews.firstObject;
		if(cell == nil)
		{
			cell = [NSTableCellView new];
			cell.identifier = identifier;

			popUp = [NSPopUpButton new];
			popUp.controlSize = NSControlSizeSmall;
			popUp.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
			popUp.bordered = NO;
			popUp.translatesAutoresizingMaskIntoConstraints = NO;
			[popUp setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
			for(NSArray* choice in @[@[@"Default", @(LNFeatureFlagsOverrideChoiceDefault)], @[@"Enabled", @(LNFeatureFlagsOverrideChoiceEnabled)], @[@"Disabled", @(LNFeatureFlagsOverrideChoiceDisabled)]])
			{
				[popUp addItemWithTitle:choice[0]];
				popUp.lastItem.tag = [choice[1] integerValue];
			}
			popUp.target = self;
			popUp.action = @selector(_overrideChanged:);
			[cell addSubview:popUp];

			[NSLayoutConstraint activateConstraints:@[
				[popUp.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor],
				[popUp.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor],
				[popUp.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
			]];
		}

		[popUp selectItemWithTag:row.override];

		return cell;
	}

	// The table sizes the cell view to the row height; a bare label would draw its text at the top, so center it in a cell view.
	NSTableCellView* cell = [tableView makeViewWithIdentifier:identifier owner:self];
	if(cell == nil)
	{
		cell = [NSTableCellView new];
		cell.identifier = identifier;

		NSTextField* label = [NSTextField labelWithString:@""];
		label.lineBreakMode = NSLineBreakByTruncatingMiddle;
		label.selectable = YES;
		label.translatesAutoresizingMaskIntoConstraints = NO;
		[label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
		[cell addSubview:label];
		cell.textField = label;

		[NSLayoutConstraint activateConstraints:@[
			[label.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
			[label.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
			[label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
		]];
	}

	NSTextField* label = cell.textField;
	if([identifier isEqualToString:@"domain"])
	{
		label.stringValue = row.domain;
	}
	else if([identifier isEqualToString:@"feature"])
	{
		label.stringValue = row.feature;
	}
	else if([identifier isEqualToString:@"enabled"])
	{
		label.stringValue = row.recorded ? (row.enabled ? @"Enabled" : @"Disabled") : @"—";
	}
	else
	{
		label.stringValue = row.recorded ? [NSString stringWithFormat:@"%lu", (unsigned long)row.count] : @"—";
	}

	// Dim flags that end up disabled for the app, counting overrides.
	BOOL effectivelyEnabled = row.override == LNFeatureFlagsOverrideChoiceDefault ? row.recorded && row.enabled : row.override == LNFeatureFlagsOverrideChoiceEnabled;
	label.textColor = effectivelyEnabled ? NSColor.labelColor : NSColor.secondaryLabelColor;

	return cell;
}

- (void)_overrideChanged:(NSPopUpButton*)sender
{
	NSInteger rowIndex = [_tableView rowForView:sender];
	if(rowIndex < 0 || rowIndex >= (NSInteger)_rows.count || ![_rows[rowIndex] isKindOfClass:LNExtFeatureFlagsRow.class])
	{
		return;
	}

	LNExtFeatureFlagsRow* row = _rows[rowIndex];
	NSNumber* value = nil;
	switch(sender.selectedTag)
	{
		case LNFeatureFlagsOverrideChoiceEnabled:
			value = @YES;
			break;
		case LNFeatureFlagsOverrideChoiceDisabled:
			value = @NO;
			break;
		default:
			break;
	}
	[LNExtFeatureFlags setOverride:value forDomain:row.domain feature:row.feature];

	[self refresh:nil];
}

- (void)tableView:(NSTableView*)tableView sortDescriptorsDidChange:(NSArray<NSSortDescriptor*>*)oldDescriptors
{
	[self _reloadRows];
}

// Copies the selected rows as "domain/feature<tab>value<tab>override" lines.
- (IBAction)copy:(id)sender
{
	NSMutableArray<NSString*>* lines = [NSMutableArray new];
	[_tableView.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL* stop) {
		LNExtFeatureFlagsRow* row = self->_rows[idx];
		if(![row isKindOfClass:LNExtFeatureFlagsRow.class])
		{
			return;
		}
		NSString* value = row.recorded ? (row.enabled ? @"Enabled" : @"Disabled") : @"Not recorded";
		NSString* override = row.override == LNFeatureFlagsOverrideChoiceDefault ? @"" : (row.override == LNFeatureFlagsOverrideChoiceEnabled ? @"\tOverride: Enabled" : @"\tOverride: Disabled");
		[lines addObject:[NSString stringWithFormat:@"%@/%@\t%@%@", row.domain, row.feature, value, override]];
	}];
	if(lines.count == 0)
	{
		return;
	}

	[NSPasteboard.generalPasteboard clearContents];
	[NSPasteboard.generalPasteboard setString:[lines componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
}

@end

#pragma mark -

@implementation LNExtFeatureFlags

static NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* _overrides;
static LNExtFeatureFlagsWindowController* _windowController;
static BOOL _overridesSuspended;

+ (void)load
{
	// Only apps have a Debug menu to change these, so don't load a defaults domain in every other process.
	if(![NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"app"])
	{
		return;
	}

	id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)LNFeatureFlagsRecordingEnabledKey, kCFPreferencesCurrentApplication));
	_recordingEnabled = [value respondsToSelector:@selector(boolValue)] && [value boolValue];

	// Keep only well-formed entries: domain → feature → BOOL.
	NSDictionary* stored = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)LNFeatureFlagsOverridesKey, kCFPreferencesCurrentApplication));
	NSMutableDictionary* overrides = [NSMutableDictionary new];
	if([stored isKindOfClass:NSDictionary.class])
	{
		[stored enumerateKeysAndObjectsUsingBlock:^(id domain, id features, BOOL* stop) {
			if(![domain isKindOfClass:NSString.class] || ![features isKindOfClass:NSDictionary.class])
			{
				return;
			}

			NSMutableDictionary* validFeatures = [NSMutableDictionary new];
			[features enumerateKeysAndObjectsUsingBlock:^(id feature, id enabled, BOOL* stop) {
				if([feature isKindOfClass:NSString.class] && [enabled isKindOfClass:NSNumber.class])
				{
					validFeatures[feature] = @([enabled boolValue]);
				}
			}];
			if(validFeatures.count > 0)
			{
				overrides[domain] = [validFeatures copy];
			}
		}];
	}
	_overrides = [overrides copy];

	// Holding Option-Shift while the app launches suspends the overrides for this launch, so an override that breaks
	// the app can be fixed from the window. They stay saved and editable; they just aren't applied until relaunch.
	CGEventFlags flags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
	CGEventFlags suspendFlags = kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;
	_overridesSuspended = (flags & suspendFlags) == suspendFlags;
	if(!_overridesSuspended)
	{
		LNFeatureFlagsPublishOverrides(_overrides);
	}
}

+ (BOOL)areOverridesSuspended
{
	return _overridesSuspended;
}

+ (BOOL)isRecordingEnabled
{
	return _recordingEnabled;
}

+ (void)setRecordingEnabled:(BOOL)recordingEnabled
{
	_recordingEnabled = recordingEnabled;

	CFPreferencesSetAppValue((__bridge CFStringRef)LNFeatureFlagsRecordingEnabledKey, recordingEnabled ? kCFBooleanTrue : NULL, kCFPreferencesCurrentApplication);
	CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);

	// The window's title and contents depend on whether recording is on.
	if(_windowController.window.isVisible)
	{
		[_windowController refresh:nil];
	}
}

+ (NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>*)overrides
{
	return _overrides ?: @{};
}

+ (nullable NSNumber*)overrideForDomain:(NSString*)domain feature:(NSString*)feature
{
	return _overrides[domain][feature];
}

+ (void)setOverride:(nullable NSNumber*)enabled forDomain:(NSString*)domain feature:(NSString*)feature
{
	NSMutableDictionary* overrides = [_overrides mutableCopy] ?: [NSMutableDictionary new];
	NSMutableDictionary* features = [overrides[domain] mutableCopy] ?: [NSMutableDictionary new];
	features[feature] = enabled != nil ? @(enabled.boolValue) : nil;
	overrides[domain] = features.count > 0 ? [features copy] : nil;
	_overrides = [overrides copy];

	if(!_overridesSuspended)
	{
		LNFeatureFlagsPublishOverrides(_overrides);
	}

	// Remove the key entirely once nothing is overridden.
	CFPreferencesSetAppValue((__bridge CFStringRef)LNFeatureFlagsOverridesKey, _overrides.count > 0 ? (__bridge CFPropertyListRef)_overrides : NULL, kCFPreferencesCurrentApplication);
	CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
}

+ (NSArray<LNExtFeatureFlagRecord*>*)records
{
	// Copy the C strings while locked; build the objects after, so allocations made here don't race new entries.
	typedef struct { char* domain; char* feature; uint32_t count; bool enabled; } LNFeatureFlagsSnapshot;
	LNFeatureFlagsSnapshot* snapshot = calloc(LNFeatureFlagsMaxCount, sizeof(LNFeatureFlagsSnapshot));
	if(snapshot == NULL)
	{
		return @[];
	}

	uint32_t snapshotCount = 0;
	os_unfair_lock_lock(&_lock);
	for(uint32_t idx = 0; idx < LNFeatureFlagsTableSize && snapshotCount < LNFeatureFlagsMaxCount; idx++)
	{
		LNFeatureFlagsEntry* entry = &_table[idx];
		if(entry->domain != NULL)
		{
			// Entries are never removed, so their strings stay valid after unlocking.
			snapshot[snapshotCount++] = (LNFeatureFlagsSnapshot){ entry->domain, entry->feature, entry->count, entry->enabled };
		}
	}
	os_unfair_lock_unlock(&_lock);

	NSMutableArray<LNExtFeatureFlagRecord*>* records = [NSMutableArray arrayWithCapacity:snapshotCount];
	for(uint32_t idx = 0; idx < snapshotCount; idx++)
	{
		NSString* domain = @(snapshot[idx].domain) ?: @"";
		NSString* feature = @(snapshot[idx].feature) ?: @"";
		[records addObject:[[LNExtFeatureFlagRecord alloc] initWithDomain:domain feature:feature enabled:snapshot[idx].enabled count:snapshot[idx].count]];
	}
	free(snapshot);

	return records;
}

+ (BOOL)isFull
{
	os_unfair_lock_lock(&_lock);
	BOOL full = _full;
	os_unfair_lock_unlock(&_lock);

	return full;
}

+ (void)showWindow
{
	if(_windowController == nil)
	{
		_windowController = [LNExtFeatureFlagsWindowController new];
	}

	[_windowController refresh:nil];
	[_windowController showWindow:nil];
	[_windowController.window makeKeyAndOrderFront:nil];
}

@end
