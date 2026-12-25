"""Write the mounted disk's Finder view without changing Finder preferences."""
import os
from pathlib import Path
import sys


mount, wheels = map(Path, sys.argv[1:])
if not os.path.ismount(mount) or os.readlink(mount / 'Applications') != '/Applications':
    raise SystemExit('Expected a mounted Notes CLI disk image with an Applications shortcut.')
sys.path.extend(str(p) for p in wheels.glob('*.whl'))
from ds_store import DSStore
from mac_alias import Alias, Bookmark
from mac_alias.bookmark import URL, kBookmarkVolumePath, kBookmarkVolumeURL


# Preserve the volume and file IDs but never put the build machine's path in the image.
background = str(mount.resolve() / '.background/notescli.tiff')
picture = Alias.for_file(background)
volume = Path('/Volumes') / os.fsdecode(picture.volume.name)
picture.volume.posix_path = str(volume)
bookmark = Bookmark.for_file(background)
bookmark[kBookmarkVolumePath] = str(volume)
bookmark[kBookmarkVolumeURL] = URL(volume.as_uri() + '/')
window = {
    'WindowBounds': '{{220, 180}, {628, 368}}', 'ShowToolbar': False,
    'ShowSidebar': False, 'ShowStatusBar': False, 'ShowPathbar': False,
    'ShowTabView': False, 'ContainerShowSidebar': False, 'SidebarWidth': 0,
}
icons = {
    'viewOptionsVersion': 1, 'arrangeBy': 'none', 'iconSize': 116.0, 'textSize': 14.0,
    'gridSpacing': 100.0, 'gridOffsetX': 0.0, 'gridOffsetY': 0.0,
    'backgroundColorRed': 1.0, 'backgroundColorGreen': 1.0, 'backgroundColorBlue': 1.0,
    'labelOnBottom': True,
    'showItemInfo': False, 'showIconPreview': True, 'backgroundType': 2,
    'backgroundImageAlias': picture.to_bytes(),
}
positions = {'Notes CLI.app': (154, 166), 'Applications': (474, 166)}
with DSStore.open(str(mount / '.DS_Store'), 'w+') as store:
    store['.']['bwsp'] = window
    store['.']['icvp'] = icons
    store['.']['pBBk'] = bookmark
    store['.']['vSrn'] = ('long', 1)
    for name, position in positions.items():
        store[name]['Iloc'] = position

with DSStore.open(str(mount / '.DS_Store'), 'r') as store:
    if (store['.']['bwsp'] != window or store['.']['icvp'] != icons or store['.']['pBBk'][kBookmarkVolumePath] != str(volume)
            or any(store[name]['Iloc'] != value for name, value in positions.items())):
        raise SystemExit('Could not save the Finder layout.')
