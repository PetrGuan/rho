"""Build-only: archive the three named Zig inputs, never the contents of an installation directory."""
import gzip
import io
import os
from pathlib import Path
import re
import stat
import sys
import tarfile
import tempfile


def package(root, binary, license_path, notices, destination):
    if not re.fullmatch(r'rho-[0-9][0-9A-Za-z.+-]*-macos-arm64(?:-headless)?', root):
        raise ValueError('unexpected package name')
    files = [(binary, 'bin/rho', 0o755), (license_path, 'share/doc/rho/LICENSE', 0o644),
             (notices, 'share/doc/rho/THIRD_PARTY_NOTICES', 0o644)]
    output = io.BytesIO()
    # Exclude host paths, uid/gid, timestamps, xattrs and AppleDouble files.
    with gzip.GzipFile(fileobj=output, mode='wb', mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode='w', format=tarfile.USTAR_FORMAT) as archive:
            for source, name, mode in files:
                data = Path(source).read_bytes()
                if not data:
                    raise ValueError(f'empty package input: {name}')
                entry = tarfile.TarInfo(f'{root}/{name}')
                entry.size = len(data)
                entry.mode = mode
                archive.addfile(entry, io.BytesIO(data))
    # Close the staged file before publishing. A pre-existing destination is never ours.
    with tempfile.TemporaryDirectory(dir=Path(destination).parent) as directory:
        staged = Path(directory) / 'archive'
        data = output.getbuffer()
        if staged.write_bytes(data) != len(data):
            raise OSError('short archive write')
        try:
            os.link(staged, destination)
        except FileExistsError:
            # Zig can rerun this step in an already populated output directory.
            info = os.lstat(destination)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_size != len(data):
                raise
            with os.fdopen(os.open(destination, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as current:
                if not os.path.samestat(info, os.fstat(current.fileno())):
                    raise
                chunk = 64 * 1024
                for start in range(0, len(data), chunk):
                    if current.read(chunk) != data[start:start + chunk]:
                        raise
                if current.read(1):
                    raise
                after = os.lstat(destination)
                if not os.path.samestat(info, after) or info.st_ctime_ns != after.st_ctime_ns:
                    raise


if __name__ == '__main__':
    package(*sys.argv[1:])
