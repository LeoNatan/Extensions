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

@implementation LNFeatureFlagRecord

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

@interface LNFeatureFlagsWindowController : NSWindowController <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate>

@end

@implementation LNFeatureFlagsWindowController
{
	NSArray<LNFeatureFlagRecord*>* _allRecords;
	NSArray<LNFeatureFlagRecord*>* _records;
	NSTableView* _tableView;
	NSSearchField* _searchField;
	NSTextField* _statusLabel;
}

- (instancetype)init
{
	NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 640, 480) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable backing:NSBackingStoreBuffered defer:YES];
	window.title = [NSString stringWithFormat:@"Feature Flags — %@", NSProcessInfo.processInfo.processName];
	window.minSize = NSMakeSize(400, 200);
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

	NSArray* columns = @[
		@[@"domain", @"Domain", @180],
		@[@"feature", @"Feature", @260],
		@[@"enabled", @"Value", @70],
		@[@"count", @"Calls", @70],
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

- (IBAction)refresh:(id)sender
{
	_allRecords = LNFeatureFlags.records;
	[self _reloadRecords];
}

- (void)_reloadRecords
{
	NSString* filter = _searchField.stringValue;
	NSArray<LNFeatureFlagRecord*>* records = _allRecords;
	if(filter.length > 0)
	{
		records = [records filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(LNFeatureFlagRecord* record, NSDictionary* bindings) {
			return [record.domain localizedCaseInsensitiveContainsString:filter] || [record.feature localizedCaseInsensitiveContainsString:filter];
		}]];
	}
	_records = [records sortedArrayUsingDescriptors:_tableView.sortDescriptors];
	[_tableView reloadData];

	NSUInteger enabledCount = [[_allRecords indexesOfObjectsPassingTest:^BOOL(LNFeatureFlagRecord* record, NSUInteger idx, BOOL* stop) {
		return record.isEnabled;
	}] count];
	NSString* status = [NSString stringWithFormat:@"%lu flags requested, %lu enabled", (unsigned long)_allRecords.count, (unsigned long)enabledCount];
	if(_records.count != _allRecords.count)
	{
		status = [status stringByAppendingFormat:@" — %lu shown", (unsigned long)_records.count];
	}
	if(LNFeatureFlags.isFull)
	{
		status = [status stringByAppendingString:@" — table full, new flags are not recorded"];
	}
	_statusLabel.stringValue = status;
}

- (void)controlTextDidChange:(NSNotification*)note
{
	[self _reloadRecords];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView
{
	return _records.count;
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)tableColumn row:(NSInteger)row
{
	// The table sizes the cell view to the row height; a bare label would draw its text at the top, so center it in a cell view.
	NSTableCellView* cell = [tableView makeViewWithIdentifier:tableColumn.identifier owner:self];
	if(cell == nil)
	{
		cell = [NSTableCellView new];
		cell.identifier = tableColumn.identifier;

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

	LNFeatureFlagRecord* record = _records[row];
	NSString* identifier = tableColumn.identifier;
	NSTextField* label = cell.textField;
	if([identifier isEqualToString:@"domain"])
	{
		label.stringValue = record.domain;
	}
	else if([identifier isEqualToString:@"feature"])
	{
		label.stringValue = record.feature;
	}
	else if([identifier isEqualToString:@"enabled"])
	{
		label.stringValue = record.isEnabled ? @"Enabled" : @"Disabled";
	}
	else
	{
		label.stringValue = [NSString stringWithFormat:@"%lu", (unsigned long)record.count];
	}
	label.textColor = record.isEnabled ? NSColor.labelColor : NSColor.secondaryLabelColor;

	return cell;
}

- (void)tableView:(NSTableView*)tableView sortDescriptorsDidChange:(NSArray<NSSortDescriptor*>*)oldDescriptors
{
	[self _reloadRecords];
}

// Copies the selected rows as "domain/feature<tab>value" lines.
- (IBAction)copy:(id)sender
{
	NSMutableArray<NSString*>* lines = [NSMutableArray new];
	[_tableView.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL* stop) {
		LNFeatureFlagRecord* record = self->_records[idx];
		[lines addObject:[NSString stringWithFormat:@"%@/%@\t%@", record.domain, record.feature, record.isEnabled ? @"Enabled" : @"Disabled"]];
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

@implementation LNFeatureFlags

+ (void)load
{
	// Only apps have a Debug menu to turn recording on, so don't load a defaults domain in every other process.
	if(![NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"app"])
	{
		return;
	}

	id value = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)LNFeatureFlagsRecordingEnabledKey, kCFPreferencesCurrentApplication));
	_recordingEnabled = [value respondsToSelector:@selector(boolValue)] && [value boolValue];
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
}

+ (NSArray<LNFeatureFlagRecord*>*)records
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

	NSMutableArray<LNFeatureFlagRecord*>* records = [NSMutableArray arrayWithCapacity:snapshotCount];
	for(uint32_t idx = 0; idx < snapshotCount; idx++)
	{
		NSString* domain = @(snapshot[idx].domain) ?: @"";
		NSString* feature = @(snapshot[idx].feature) ?: @"";
		[records addObject:[[LNFeatureFlagRecord alloc] initWithDomain:domain feature:feature enabled:snapshot[idx].enabled count:snapshot[idx].count]];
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
	static LNFeatureFlagsWindowController* windowController;
	if(windowController == nil)
	{
		windowController = [LNFeatureFlagsWindowController new];
	}

	[windowController refresh:nil];
	[windowController showWindow:nil];
	[windowController.window makeKeyAndOrderFront:nil];
}

@end
