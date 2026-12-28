#!/usr/bin/env python3
"""Shows what Lightroom Classic and Lightroom have recorded about synced photos, from copies of their databases.

usage: sync-status.py <catalog.lrcat> [--since 2026-12-28T21:37:39] [--name DSC00001] [--problems]
                      [--lightroom ~/Pictures/Lightroom\\ Library.lrlibrary]

It lists the photos added to the cloud since a date (UTC), whose file name contains some text, or, with --problems, that
have no original in the cloud, one marked invalid, or an error. The totals and the upload queue are always shown.
It only reads copies, made with cp -c in a temporary folder that's deleted at the end, and never contacts Adobe.
"""
import argparse, glob, os, shutil, sqlite3, struct, subprocess, tempfile, time

STATUSES = {1: 'syncing', 2: 'synced', 3: 'syncError', 4: 'storageLimitExceeded', 5: 'trialOrSubscriptionExpired', 6: 'needsDevelopXmpUpload', 7: 'uploading'}


def decode(b, p=0):
    """Decodes one MessagePack value at p. Returns it and the position after it."""
    c = b[p]
    p += 1
    number = lambda size, f: struct.unpack('>' + f, b[p:p + size])[0]
    if c < 0x80: return c, p
    if c >= 0xe0: return c - 256, p
    if c < 0x90: return decode_map(b, p, c & 15)
    if c < 0xa0: return decode_array(b, p, c & 15)
    if c < 0xc0: return b[p:p + (c & 31)].decode('utf8', 'replace'), p + (c & 31)
    if c == 0xc0: return None, p
    if c in (0xc2, 0xc3): return c == 0xc3, p
    for string, size, f in ((0xd9, 1, 'B'), (0xda, 2, 'H'), (0xdb, 4, 'I')):
        if c in (string, string - 0x15):  # A string, or binary data with the same size.
            length = number(size, f)
            return b[p + size:p + size + length].decode('utf8', 'replace'), p + size + length
    numbers = {0xca: (4, 'f'), 0xcb: (8, 'd'), 0xcc: (1, 'B'), 0xcd: (2, 'H'), 0xce: (4, 'I'), 0xcf: (8, 'Q'), 0xd0: (1, 'b'), 0xd1: (2, 'h'), 0xd2: (4, 'i'), 0xd3: (8, 'q')}
    if c in numbers: return number(*numbers[c]), p + numbers[c][0]
    if c == 0xdc: return decode_array(b, p + 2, number(2, 'H'))
    if c == 0xdd: return decode_array(b, p + 4, number(4, 'I'))
    if c == 0xde: return decode_map(b, p + 2, number(2, 'H'))
    if c == 0xdf: return decode_map(b, p + 4, number(4, 'I'))
    raise ValueError('unknown type %#x at %d' % (c, p - 1))


def decode_array(b, p, count):
    values = []
    for _ in range(count):
        value, p = decode(b, p)
        values.append(value)
    return values, p


def decode_map(b, p, count):
    values = {}
    for _ in range(count):
        key, p = decode(b, p)
        values[key], p = decode(b, p)
    return values, p


def merge(a, b):
    for key, value in b.items():
        a[key] = merge(a[key], value) if isinstance(value, dict) and isinstance(a.get(key), dict) else value
    return a


def get(value, *keys):
    for key in keys:
        value = value.get(key) if isinstance(value, dict) else None
    return value


def copy_store(folder, tmp, name):
    """Copies a store's two databases, with their write-ahead logs, which have the latest changes."""
    for kind in ('mcat', 'wfindex'):
        for log in ('', '-wal'):
            source = os.path.join(folder, 'Managed Catalog.' + kind + log)
            if os.path.exists(source):
                subprocess.run(['cp', '-c', source, os.path.join(tmp, name + '.' + kind + log)], check=True)


def photos(path):
    """Yields each photo's ID and record: its synced content together with what the app keeps only locally."""
    db = sqlite3.connect(path)
    db.text_factory = bytes
    for i, annotation, content in db.execute("select d.fullDocId, d.annotation, r.content from docs d join revs r on r.sequence = d.winningRevSequence where d.type = 'asset' and d.subtype = 'image' and r.deleted = 0"):
        if content:
            record = decode(bytes(content))[0]
            yield i.decode(), merge(record, decode(bytes(annotation))[0]) if annotation else record


def show(app, i, record):
    source, original = record.get('importSource') or {}, get(record, '_serverProvidedMetadata', 'links', '/rels/master')
    local = get(record, '_localOnly', 'files', 'original', 'master', 'sha256')
    print('%s  %s  %s  added %s' % (app, i, source.get('fileName'), record.get('userCreated')))
    print('    preview: %s  original: %s  willNotUploadMaster: %s' % (
        'yes' if get(record, '_serverProvidedMetadata', 'links', '/rels/proxy_type/2560') else 'no',
        'no' if not original else 'invalid' if original.get('invalid') else 'yes', source.get('willNotUploadMaster')))
    print('    checksum: %s%s' % (source.get('sha256'), '' if local is None else ', same as the local file\'s record' if local == source.get('sha256') else ', the local file\'s record has ' + local))
    for title, value in (('error', get(source, 'status', 'error')), ('localOriginalError', get(record, '_localOnly', 'localOriginalError')), ('earlier upload errors', get(record, '_localOnly', 'binaryUploadErrors'))):
        if value:
            print('    %s: %s' % (title, value))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('catalog')
    parser.add_argument('--lightroom', default='~/Pictures/Lightroom Library.lrlibrary')
    parser.add_argument('--since')
    parser.add_argument('--name')
    parser.add_argument('--problems', action='store_true')
    options = parser.parse_args()

    # Both apps name the folder after the cloud catalog's ID.
    classic = glob.glob(glob.escape(os.path.splitext(os.path.expanduser(options.catalog))[0]) + ' Sync.lrdata/*/Managed Catalog.mcat')
    if len(classic) != 1:
        raise SystemExit('expected one sync store next to the catalog, found %d' % len(classic))
    folder = os.path.dirname(classic[0])
    stores = {'Classic': folder}
    lightroom = os.path.join(os.path.expanduser(options.lightroom), os.path.basename(folder))
    if os.path.exists(os.path.join(lightroom, 'Managed Catalog.mcat')):
        stores['Lightroom'] = lightroom
    else:
        print('no Lightroom library with the same cloud catalog at', lightroom)

    tmp = tempfile.mkdtemp()
    try:
        print(time.strftime('%Y-%m-%d %H:%M:%S'))
        for app, store in stores.items():
            copy_store(store, tmp, app)
            total = original = invalid = 0
            for i, record in photos(os.path.join(tmp, app + '.mcat')):
                link = get(record, '_serverProvidedMetadata', 'links', '/rels/master')
                total, original, invalid = total + 1, original + bool(link), invalid + bool(get(link, 'invalid'))
                problem = not link or link.get('invalid') or get(record, 'importSource', 'status', 'error') or get(record, '_localOnly', 'localOriginalError')
                if not (options.since or options.name or options.problems): continue
                if options.since and (record.get('userCreated') or '') < options.since: continue
                if options.name and options.name not in (get(record, 'importSource', 'fileName') or ''): continue
                if options.problems and not problem: continue
                show(app, i, record)
            print('%s: %d photos, %d with an original in the cloud, %d of them marked invalid' % (app, total, original, invalid))
        index = sqlite3.connect(os.path.join(tmp, 'Classic.wfindex'))
        print('Classic\'s status:', ', '.join('%s %d' % (STATUSES.get(s, s), n) for s, n in index.execute('select syncStatus, count(*) from classic_asset_sync_status group by 1')) or 'no photos')
        queue = index.execute('select docId, binaryType, fileSize, isDenied, isReadyToUpload from needsBinaryUpload').fetchall()
        print('Classic\'s upload queue: %d' % len(queue))
        for row in queue[:20]:
            print('    %s  %s  size %s  denied %s  ready %s' % row)
    finally:
        shutil.rmtree(tmp)


if __name__ == '__main__':
    main()
