-- Checks the HDR button fix with Lightroom's own CameraRawControllerManageNegativeInfo. The photos and controllers are made
-- up. FILL means that the default settings were filled in; UNSAFE marks cases where filling them in could replace a photo's
-- edits. Without the library, three of the cases that expect FILL fail, which is the bug.
local log
local function proxy(name) local p={} return setmetatable(p,{__index=function(t,k) if k=='will_debug' then return false end if k=='shallowEquals' then return function() return false end end if k=='isImageInBackgroundOperationQueue' then return function() return false end end if k=='getDevelopSettings' then return function() return {ProcessVersion='15.4'} end end return proxy(k) end,__call=function(self,...) return proxy('r') end}) end
testEnv=setmetatable({import=function(n) return proxy(n) end,require=function(n) return proxy(n) end,ZSTR=function(s) return s end},{__index=_G})
return function(chunk)
  io.write('chunk wrapped: ',tostring(debug.getinfo(chunk,'S').source),' env kept: ',tostring(getfenv(chunk)==testEnv),'\n')
  setfenv(chunk,testEnv)
  local M=chunk('CameraRawControllerManageNegativeInfo')
  local n={} for k in pairs(M) do n[#n+1]=k end table.sort(n); print('exports',table.concat(n,','))
  local function neg() return setmetatable({},{__index=function(t,k) return function() return false end end}) end
  local PH='s = { FetchDefaults = "saved" }\n'
  local function run(title,want,fn,ty,o)
    o=o or {}; log={}
    local edited=o.edited
    local image={id_local=1,fileUuid='U',digest=o.imgdigest or '',settingsText=edited and 's = {}' or '',settingsTable=edited and {ProcessVersion='15.4'} or {FetchDefaults='saved'}}
    if o.standin then image.settingsText=nil end
    local crs={ProcessVersion='15.4'}; if not edited or o.staleplaceholder then crs={FetchDefaults='saved'} end
    local text=PH; if edited then text='s = { ProcessVersion = "15.4" }' end; if o.text~=nil then text=o.text end
    local c=setmetatable({_crSettings=crs,_libraryImage=image,activeImageId=o.selected or 1,_dataServerDevelopSettingsAsText=text},{__index=function(t,k)
      if k=='negative' then return t._negativeInfo and t._negativeInfo.negative end
      if k=='_negativeInfo' or k=='_proxyNegative' then return nil end
      return function(self,a,b) if k=='_updateSettingsForNegative' then log[#log+1]='FILL'; self._crSettings={ProcessVersion='15.4'} elseif k=='_updateSettingsTable' then log[#log+1]='adobe-preview'; self._crSettings=a end end end})
    M[fn](c,{negativeType=ty,negative=neg(),settingsDigest=o.digest},'U','default')
    local got=table.concat(log,' '); if got=='' then got='-' end
    print(string.format('%-4s %-62s %s',got==want and 'ok' or 'FAIL',title,got))
  end
  run('final first, unedited (the bug)','FILL','useNewInfo','final')
  run('final first, unedited, same placeholder as previous photo','FILL','useNewInfo','final',{text=''})
  run('preview, unedited (Lightroom handles it)','adobe-preview','useNewInfo','preview')
  run('final, edited photo','-','useNewInfo','final',{edited=true})
  run('smart preview, unedited','-','useNewInfo','proxy')
  run('cached, digests match, unedited','FILL','useCachedInfo','final',{digest=''})
  run('cached, no digest (Lightroom handles it, once)','FILL','useCachedInfo','final')
  run('UNSAFE stand-in photo, previous settings','-','useNewInfo','final',{standin=true})
  run('UNSAFE stand-in of an edited photo, previous placeholder','-','useNewInfo','final',{standin=true,edited=true,staleplaceholder=true,text=PH})
  run('UNSAFE edited photo, previous placeholder still loaded','-','useNewInfo','final',{edited=true,staleplaceholder=true,text=PH})
  run('UNSAFE own settings not received since switching','-','useNewInfo','final',{text='have never received dataserver settings text'})
  run('UNSAFE filmstrip selection already moved on','-','useNewInfo','final',{selected=2})
end
