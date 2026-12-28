-- Checks the sync changes with Lightroom's own modules, in a Lua state prepared like the ones that sync.
-- The records are made up. Without the library, or if its hook doesn't work, the cases marked * fail.
require 'WFOzDocUtils'
require 'LrClassicSyncStatus'
local Rx = require 'Rx'
local just = Rx.Observable.just

-- The uploader's methods are only reachable while its class is created, so keep the ones Rx receives.
local methods
local class = Rx.Class
rawset(Rx, 'Class', function(name, ...)
	local make = class(name, ...)
	if name ~= 'WFCatBinaryUploader' then return make end
	return function(m, ...)
		methods = {}
		for k, v in pairs(m) do methods[k] = v end
		return make(m, ...)
	end
end)
require 'WFCatBinaryUploader'
local status = require 'LrClassicSyncStatus'
assert(methods and methods.recordSuccess and methods.applyRemoveWillNotUploadMasterOverlay, 'the uploader has changed: recordSuccess or applyRemoveWillNotUploadMasterOverlay is missing')

local OLD, NEW = '2024-05-01T10:00:00.000Z', '2027-01-01T10:00:00.000Z'
local function photo(o)
	local links = {}
	if o.preview then links['/rels/proxy_type/2560'] = { href = '/preview', sha256 = 'aa' } end
	if o.original then links['/rels/master'] = { href = '/original', content_type = 'image/dng' } end
	return {
		_id = 'photo', type = 'asset', subtype = 'image', userCreated = o.old and OLD or NEW,
		importSource = { fileName = 'Photo.DNG', fileSize = 1000, sha256 = 'cc', contentType = 'image/dng', willNotUploadMaster = o.mark or nil },
		_serverProvidedMetadata = { links = links },
		_localOnly = { files = { original = not o.otherDevice and { master = { sha256 = 'cc', size = 1000 } } or nil } },
	}
end

local failures = 0
local function check(title, got, want)
	if got ~= want then failures = failures + 1 end
	print(string.format('%-4s %-62s %s', got == want and 'ok' or 'FAIL', title, tostring(got)))
end

-- What happens after the uploader finishes a file of this type.
local function upload(binary, o)
	local doc, calls = photo(o), {}
	local store = {
		docValue = function() return just(doc) end,
		applyOverlay = function(_, overlay)
			assert(overlay._id == doc._id and overlay.importSource.willNotUploadMaster._delete == true)
			calls[#calls + 1] = 'remove mark'
			return just(true)
		end,
	}
	local uploader = setmetatable({
		_docStore = store,
		_inFlightUploadProgress = {},
		_chunkedUploader = { chunkFileSize = function() return 0 end },
		_binaryUploadCompletionStream = { onNext = function() calls[#calls + 1] = 'recorded' end },
	}, { __index = function(_, k)
		if k == 'recordSuccess' or k == 'applyRemoveWillNotUploadMasterOverlay' then return methods[k] end
		return function() end
	end })
	uploader:recordSuccess(doc._id, '/url', { type = binary, sha256 = 'bb' }, 1, nil, {}, false, false)
	return table.concat(calls, ', ')
end

check('* new photo, preview uploaded', upload('proxy', { mark = true, preview = true }), 'recorded, remove mark')
check('* new photo, panorama preview uploaded', upload('proxy_pano', { mark = true, preview = true }), 'recorded, remove mark')
check('photo from before the change, preview uploaded', upload('proxy', { old = true, mark = true, preview = true }), 'recorded')
check('new photo, original already in the cloud', upload('proxy', { mark = true, preview = true, original = true }), 'recorded')
check('new photo from another device', upload('proxy', { mark = true, preview = true, otherDevice = true }), 'recorded')
check('new photo, develop settings uploaded', upload('xmp_develop', { mark = true, preview = true }), 'recorded')
check('new photo, original uploaded', upload('master', { preview = true }), 'recorded')

pcall(rawset, require 'LrAssetUtils', 'isLatestMetadataUploaded', function() return true end)
local names = {}
for name, value in pairs(status.getAssetSyncStatusList()) do names[value] = name end
local function shown(o) return names[status.getAssetSyncStatus(photo(o))] end

check('status: photo from before the change, preview only', shown({ old = true, mark = true, preview = true }), 'synced')
check('status: photo from before the change, with original', shown({ old = true, preview = true, original = true }), 'synced')
check('status: new photo, nothing uploaded', shown({ mark = true }), 'uploading')
check('* status: new photo, preview uploaded', shown({ mark = true, preview = true }), 'uploading')
check('* status: new photo, original uploading', shown({ preview = true }), 'uploading')
check('status: new photo, original uploaded', shown({ preview = true, original = true }), 'synced')
check('status: new photo from another device', shown({ preview = true, otherDevice = true }), 'synced')
print(failures == 0 and 'ALL OK' or failures .. ' FAILED')
