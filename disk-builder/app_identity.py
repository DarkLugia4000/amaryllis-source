"""Canonical application identity migration for portable updates and generated bootstrap code."""
from pathlib import Path
import math

# Three layers each record a computer's core under distinct names: the boot config /config.json
# (boot_core_id), the install receipt (install.installer_core_id and install.installer_computer_id)
# and the running app's /avionics/config.json (app_core_id). This migrates the app and receipt names.
FIELDS={
    'computerId': ('computerID','computer_id'),
    'app_core_id': ('coreId','coreID','core_id'),
    'label': ('computerLabel','computer_label'),
    'role': ('fleet_role',),
}
RECEIPT_FIELDS={
    'installer_core_id': ('coreID',),
    'installer_computer_id': ('computerID',),
}
ID_FIELDS={'computerId','app_core_id','installer_core_id','installer_computer_id'}
BEGIN='-- BEGIN GENERATED APPLICATION IDENTITY'
END='-- END GENERATED APPLICATION IDENTITY'


def _resolve(config,result,fields,kind):
    """Resolve canonical fields from their aliases into result; reject conflicts and invalid values."""
    for canonical,aliases in fields.items():
        present=[(key,config[key]) for key in (canonical,*aliases) if key in config and config[key] is not None]
        if present:
            value=present[0][1]
            for key,candidate in present[1:]:
                if candidate!=value or isinstance(candidate,bool)!=isinstance(value,bool):
                    raise ValueError('CONFLICTING '+kind+' IDENTITY: '+canonical+' / '+key)
            if canonical in ID_FIELDS:
                valid=type(value) in (int,float) and math.isfinite(value) and value%1==0 and 0<=value<=65535
            else:
                valid=isinstance(value,str) and 1<=len(value.encode('utf-8'))<=128 and bool(value.strip()) and not any(ord(c)<32 or ord(c)==127 for c in value)
            if not valid:
                raise ValueError('INVALID '+kind+' IDENTITY: '+canonical)
            result[canonical]=value
        else:
            result.pop(canonical,None)
        for alias in aliases:
            result.pop(alias,None)


def normalize(config):
    """Copy a config, reject conflicting alias values and remove legacy identity keys, receipt IDs included."""
    if not isinstance(config,dict):
        raise ValueError('APPLICATION CONFIG MUST BE AN OBJECT')
    result=dict(config)
    _resolve(config,result,FIELDS,'APPLICATION')
    if isinstance(config.get('install'),dict):
        receipt=dict(config['install'])
        _resolve(config['install'],receipt,RECEIPT_FIELDS,'RECEIPT')
        result['install']=receipt
    return result


def lua_bootstrap(module):
    """Embed the canonical migration module for bootstrap programs that run before installation."""
    return BEGIN+'\nlocal AppIdentity=(function()\n'+module.replace('\r\n','\n').rstrip()+'\nend)()\n'+END


def refresh(root):
    """Regenerate setup's embedded pre-install migration and refresh reviewed asset hashes."""
    import hashlib,json
    root=Path(root)
    module=(root/'source/library/packages/common/app-identity.lua').read_text(encoding='utf-8')
    p=root/'disk-builder/assets/setup.lua'
    original=p.read_bytes()
    source=original.decode('utf-8').replace('\r\n','\n')
    block=lua_bootstrap(module)
    if BEGIN in source:
        start=source.index(BEGIN);end=source.index(END,start)+len(END)
        source=source[:start]+block+source[end:]
    else:
        source=block+'\n'+source
    p.write_bytes(source.replace('\n','\r\n').encode() if b'\r\n' in original else source.encode())
    manifest=root/'disk-builder/assets/asset-hashes.json'
    hashes=json.loads(manifest.read_bytes())
    for name in ('setup.lua','installer.lua','web-setup.lua'):
        hashes[name]=hashlib.sha256((manifest.parent/name).read_bytes()).hexdigest()
    manifest.write_bytes((json.dumps(hashes,indent=2,sort_keys=True)+'\n').encode())


if __name__=='__main__':
    refresh(Path(__file__).resolve().parents[1])
