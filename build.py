#!/usr/bin/env python3
"""Build an architecture-independent OpenWrt IPK using the Python standard library."""

import gzip
import io
from pathlib import Path
import tarfile

BASE = Path(__file__).resolve().parent
EXECUTABLES = {
    'postinst', 'prerm', 'postrm', 'etc/init.d/miot-central',
    'usr/libexec/rpcd/miot-central', 'usr/lib/miot-central/firewall',
}


def files(directory):
    """Collect package files, excluding hidden files created by the desktop OS."""
    return {
        path.relative_to(directory).as_posix(): path.read_bytes()
        for path in sorted(directory.rglob('*'))
        if path.is_file() and not any(p.startswith('.') for p in path.relative_to(directory).parts)
    }


def archive(entries):
    """Emit root-owned, reproducible ustar members compatible with OpenWrt opkg."""
    stream = io.BytesIO()
    with tarfile.open(fileobj=stream, mode='w', format=tarfile.USTAR_FORMAT) as tar:
        # opkg extracts in order and requires explicit parent directory entries.
        parents = {p for name in entries for p in Path(name).parents if p != Path('.')}
        for directory in sorted(parents):
            info = tarfile.TarInfo('./' + directory.as_posix() + '/')
            info.type = tarfile.DIRTYPE
            info.mode = 0o755
            tar.addfile(info)
        for name, data in entries.items():
            info = tarfile.TarInfo('./' + name)
            info.mode = 0o755 if name in EXECUTABLES else 0o644
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return gzip.compress(stream.getvalue(), mtime=0)


def build():
    """Package control metadata, lifecycle scripts and the Wiro runtime tree."""
    control = files(BASE / 'control')
    payload = files(BASE / 'root')
    payload['usr/share/miot-central/LICENSE'] = (BASE / 'LICENSE').read_bytes()
    metadata = control['control'].decode().strip()
    fields = dict(line.split(': ', 1) for line in metadata.splitlines() if ': ' in line)
    control['control'] = f'{metadata}\nInstalled-Size: {sum(map(len, payload.values()))}\n'.encode()
    name = '{Package}_{Version}_{Architecture}.ipk'.format(**fields)
    output = BASE / 'dist' / name
    output.parent.mkdir(exist_ok=True)
    output.write_bytes(archive({
        'debian-binary': b'2.0\n',
        'control.tar.gz': archive(control),
        'data.tar.gz': archive(payload),
    }))
    print(output)


if __name__ == '__main__':
    build()
