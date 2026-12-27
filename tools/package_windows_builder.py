"""Package the current standalone builder version, preserving released ZIPs."""
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import zipfile

HERE = Path(__file__).resolve().parents[1]
UTILITY = HERE/'disk-builder'
spec = importlib.util.spec_from_file_location('builder', UTILITY/'builder.py')
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)
assert re.fullmatch(r'\d+\.\d+\.\d+', builder.VERSION)
names = ['builder.py', 'bundling.py', 'presentation.py', 'information.py', 'source_notes.py', 'updater.py', 'app_identity.py', 'cc_settings.py', 'Start Builder.cmd', 'README.md', 'CHANGELOG.md']
contents = {'Amaryllis Disk Builder/'+name: (UTILITY/name).read_bytes() for name in names}
# Include a release snapshot so the standalone utility can build without a save or Git.
snapshot = builder.ProjectSnapshot(HERE)
assets = {name: snapshot.files[UTILITY/'assets'/name] for name in builder.ASSET_NAMES}
for name, data in assets.items():
    contents['Amaryllis Disk Builder/assets/'+name] = data
contents['Amaryllis Disk Builder/assets/asset-hashes.json'] = builder.encode(builder.asset_hashes(assets))
contents['Amaryllis Disk Builder/VERSION'] = snapshot.files[HERE/'VERSION']
revision = builder.project_revision(HERE, builder.sha(builder.encode(snapshot.inputs)))
for path, data in snapshot.files.items():
    if path.is_relative_to(HERE/'source'):
        contents['Amaryllis Disk Builder/'+path.relative_to(HERE).as_posix()] = data
contents['Amaryllis Disk Builder/source/revision.json'] = builder.encode(revision)
snapshot.check_unchanged()
release_dir = HERE/'releases'/'builders'
release_dir.mkdir(parents=True, exist_ok=True)
target = release_dir/('Amaryllis-Disk-Builder-v'+builder.VERSION+'.zip')
with zipfile.ZipFile(target, 'x', compression=zipfile.ZIP_DEFLATED) as bundle:
    for name, data in contents.items(): bundle.writestr(name, data)
with zipfile.ZipFile(target) as bundle:
    assert bundle.testzip() is None and set(bundle.namelist()) == set(contents)
    for name, data in contents.items(): assert bundle.read(name) == data
print(json.dumps({'path': str(target), 'files': len(contents), 'bytes': target.stat().st_size,
                  'sha256': hashlib.sha256(target.read_bytes()).hexdigest()}, indent=2))
