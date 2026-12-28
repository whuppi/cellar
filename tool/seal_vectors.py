#!/usr/bin/env python3
"""Writes the test vectors of the seal format, version 1.

The format is the section "The seal format" of docs/ARCHITECTURE.md. This
script is a second program of it: it shares no code with lib/, so a vector
file that both agree on is evidence for both. Never copy a value from the Dart
code into it.

It needs `cryptography` (suites 1 and 2) and `PyNaCl` (suite 3), in a virtual
environment of your own:

    python3 -m venv <folder> && <folder>/bin/pip install cryptography pynacl
    <folder>/bin/python tool/seal_vectors.py          writes the files
    <folder>/bin/python tool/seal_vectors.py --check  fails on a difference

It writes the three JSON files of test/vectors/, and the same texts as Dart
strings: seal_1.json's in lib/src/testing/seal_cipher/, where the testing
library replays it for a cipher, and the other two beside the files.

Before it writes a byte it checks the published answers of every primitive
against its own libraries, and every refusal it states against its own reader.
"""

import base64
import hashlib
import hmac
import json
import pathlib
import re
import sys

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.ciphers.aead import AESGCM, ChaCha20Poly1305
from nacl.bindings import (
    crypto_aead_xchacha20poly1305_ietf_decrypt,
    crypto_aead_xchacha20poly1305_ietf_encrypt,
)
from nacl.exceptions import CryptoError

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / 'test' / 'vectors'
KIT = ROOT / 'lib' / 'src' / 'testing' / 'seal_cipher'

TAG = 16
MAX_PLAINTEXT = 2**48
MAX_STORED = 2**49
SEAL = 'cellar.enc.seal'
FAMILY = 'cellar.enc.'
HINT = 'cellar.enc.hint.'


# ── The primitives ─────────────────────────────────────────────────────


class DoesNotOpen(Exception):
    """The tag did not verify."""


def nonce_length(suite):
    return {1: 12, 2: 12, 3: 24}[suite]


def aead_seal(suite, key, nonce, plaintext, associated=b''):
    if suite == 1:
        return AESGCM(key).encrypt(nonce, plaintext, associated)
    if suite == 2:
        return ChaCha20Poly1305(key).encrypt(nonce, plaintext, associated)
    return crypto_aead_xchacha20poly1305_ietf_encrypt(
        plaintext, associated, nonce, key
    )


def aead_open(suite, key, nonce, sealed, associated=b''):
    try:
        if suite == 1:
            return AESGCM(key).decrypt(nonce, sealed, associated)
        if suite == 2:
            return ChaCha20Poly1305(key).decrypt(nonce, sealed, associated)
        return crypto_aead_xchacha20poly1305_ietf_decrypt(
            sealed, associated, nonce, key
        )
    except (InvalidTag, CryptoError, ValueError) as error:
        raise DoesNotOpen from error


def mac(key, message):
    return hmac.new(key, message, hashlib.sha256).digest()


def sha256(data):
    return hashlib.sha256(data).digest()


def be(value, size):
    return value.to_bytes(size, 'big')


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b'=').decode('ascii')


def unb64(text):
    return base64.urlsafe_b64decode(text + '=' * (-len(text) % 4))


# ── The format ─────────────────────────────────────────────────────────


def head8(suite, exponent):
    return b'\x63\x6c\x72\x53' + bytes([1, suite, exponent, 0])


def prk_of(data_key, salt):
    return mac(salt, data_key)


def commitment_of(prk, head):
    return mac(prk, b'cellar seal 1 commit' + head + b'\x01')


def chunk_key_of(prk, head, run=0, salt=b''):
    if run == 0:
        return mac(prk, b'cellar seal 1 chunk' + head + b'\x01')
    return mac(prk, b'cellar seal 1 run' + head + be(run, 2) + salt + b'\x01')


def grant_key_of(wrapping_key, suite, salt):
    return mac(
        wrapping_key, b'cellar seal 1 wrap' + bytes([suite]) + salt + b'\x01'
    )


def seal_id_of(commitment, table):
    return sha256(b'cellar seal 1 id' + commitment + table)


def nonce_of(length, counter, last):
    return bytes(length - 12) + be(counter, 11) + (b'\x01' if last else b'\x00')


def table_of(runs):
    """The bytes of a run table; [runs] is a list of (start, salt)."""
    if not runs:
        return b''
    return be(len(runs), 2) + b''.join(be(s, 5) + salt for s, salt in runs)


def run_at(runs, chunk):
    return sum(1 for start, _ in runs if start <= chunk)


def frame_of(stored, exponent):
    """(plaintext length, chunk count), or None when the frame refuses."""
    if stored < 16 or stored > MAX_STORED:
        return None
    body = stored - 16
    unit = 2**exponent + TAG
    count = (body + unit - 1) // unit
    if count > 0 and body - (count - 1) * unit < 17:
        return None
    length = body - TAG * count
    return None if length > MAX_PLAINTEXT else (length, count)


def stored_length_of(length, exponent):
    size = 2**exponent
    return length + TAG * ((length + size - 1) // size + 1)


def associated_of(clear, header, place, table):
    try:
        bucket, key = (part.encode('utf-8') for part in place)
    except UnicodeEncodeError as error:
        # A lone surrogate has no UTF-8 bytes. An encoder that replaces it
        # gives two names the same bytes.
        raise Refused('illFormedPlace') from error
    return (
        b'cellar seal 1 grant' + clear + header
        + be(len(bucket), 2) + bucket + be(len(key), 4) + key + table
    )


def grant_of(suite, wrapping_key, key_id, salt, data_key, header, place, table):
    flags = 3 if table else 1
    name = key_id.encode('ascii')
    clear = bytes([1, flags, suite, len(name)]) + name
    key = grant_key_of(wrapping_key, suite, salt)
    associated = associated_of(clear, header, place, table)
    sealed = aead_seal(
        suite, key, bytes(nonce_length(suite)), data_key, associated
    )
    return clear + salt + sealed, key, associated


def entry_of(header, grant, table):
    fields = ['1', b64(header), b64(grant)] + ([b64(table)] if table else [])
    return '.'.join(fields)


# ── The inputs ─────────────────────────────────────────────────────────


def span(first, count):
    return bytes(range(first, first + count))


DATA_KEY = span(0x00, 32)
HEADER_SALT = span(0xA0, 16)
SECOND_SALT = span(0x50, 16)
WRAPPING_KEY = span(0x40, 32)
KEY_ID = 'k1'
GRANT_SALT = span(0xC0, 32)
PLACE = ('photos', 'user/u1/a.jpg')
RUN_SALT_B = span(0xB0, 16)
RUN_SALT_E = span(0xE0, 16)
RUNS_A = [(1, RUN_SALT_B), (2, RUN_SALT_E)]
RUNS_B = [(2, RUN_SALT_B)]
SECOND_WRAPPING_KEY = span(0x60, 32)
SECOND_KEY_ID = 'k2'
SECOND_GRANT_SALT = span(0x20, 32)
# Characters of two, three and four bytes: as Latin-1 or UTF-16 the names have
# other bytes.
WIDE_PLACE = ('caf\u00e9\U0001f512', 'user/\u20ac/a.jpg')


def plaintext_of(length):
    return bytes(j % 251 for j in range(length))


class Sealed:
    """One object, with every value on the way to it."""

    def __init__(self, suite, exponent, length, salt=HEADER_SALT, runs=()):
        self.suite, self.exponent, self.length = suite, exponent, length
        self.runs = list(runs)
        head = head8(suite, exponent)
        self.salt = salt
        self.prk = prk_of(DATA_KEY, salt)
        self.commitment = commitment_of(self.prk, head)
        self.header = head + salt + self.commitment
        self.keys = [chunk_key_of(self.prk, head)] + [
            chunk_key_of(self.prk, head, r, s)
            for r, (_, s) in enumerate(self.runs, 1)
        ]
        size = 2**exponent
        width = nonce_length(suite)
        plaintext = plaintext_of(length)
        self.count = (length + size - 1) // size
        self.chunks = [
            aead_seal(
                suite,
                self.keys[run_at(self.runs, i)],
                nonce_of(width, i, False),
                plaintext[i * size:(i + 1) * size],
            )
            for i in range(self.count)
        ]
        self.end = aead_seal(
            suite, self.keys[-1], nonce_of(width, self.count, True), b''
        )
        self.body = b''.join(self.chunks) + self.end
        assert len(self.body) == stored_length_of(length, exponent)
        self.table = table_of(self.runs)
        self.grant, self.grant_key, self.associated = grant_of(
            suite, WRAPPING_KEY, KEY_ID, GRANT_SALT, DATA_KEY, self.header,
            PLACE, self.table,
        )
        self.entry = entry_of(self.header, self.grant, self.table)

    def row(self, name):
        width = nonce_length(self.suite)
        shown = sorted({*range(min(3, self.count)), self.count - 1} - {-1})
        return {
            'name': name,
            'suite': self.suite,
            'chunkExponent': self.exponent,
            'plaintextLength': self.length,
            'headerSalt': self.salt.hex(),
            'runs': runs_json(self.runs),
            'header': self.header.hex(),
            'prk': self.prk.hex(),
            'commitment': self.commitment.hex(),
            'chunkKeys': [key.hex() for key in self.keys],
            'chunks': [
                {
                    'index': i,
                    'nonce': nonce_of(width, i, False).hex(),
                    'first16': self.chunks[i][:16].hex(),
                    'tag': self.chunks[i][-16:].hex(),
                    'sha256': sha256(self.chunks[i]).hex(),
                }
                for i in shown
            ],
            'endMark': self.end.hex(),
            'storedLength': len(self.body),
            'bodySha256': sha256(self.body).hex(),
            'runTable': self.table.hex(),
            'grantKey': self.grant_key.hex(),
            'grantAssociatedData': self.associated.hex(),
            'grant': self.grant.hex(),
            'entry': self.entry,
            'sealId': seal_id_of(self.commitment, self.table).hex(),
        }


def runs_json(runs):
    return [{'start': start, 'salt': salt.hex()} for start, salt in runs]


# ── seal_1.json ────────────────────────────────────────────────────────


def vectors():
    objects = []
    for suite in (1, 2, 3):
        for exponent, lengths in (
            (12, (0, 1, 4095, 4096, 4097, 8192, 1052673)),
            (16, (65535, 65536, 65537)),
        ):
            for length in lengths:
                sealed = Sealed(suite, exponent, length)
                objects.append(
                    sealed.row(f'suite {suite}, e {exponent}, N {length}')
                )
        objects.append(
            Sealed(suite, 12, 1, salt=SECOND_SALT).row(
                f'suite {suite}, the second object'
            )
        )
        objects.append(
            Sealed(suite, 12, 8193, runs=RUNS_A).row(f'suite {suite}, runs A')
        )
        objects.append(
            Sealed(suite, 12, 8192, runs=RUNS_B).row(f'suite {suite}, runs B')
        )

    far = [(4294967301, RUN_SALT_B)]

    long_id = 'abcdefghijklmnopqrstuvwxyz0123456789ABCD'
    long_runs = [(i, bytes([i]) * 16) for i in range(1, 33)]
    long_table = table_of(long_runs)
    header = Sealed(1, 12, 0).header
    grant, key, associated = grant_of(
        3, WRAPPING_KEY, long_id, GRANT_SALT, DATA_KEY, header, PLACE,
        long_table,
    )

    top = {
        exponent: stored_length_of(MAX_PLAINTEXT, exponent)
        for exponent in (12, 16, 24)
    }
    frames = [(12, stored) for stored in (0, 15, 16, 17, 32, 33, 4128)]
    for exponent, stored in top.items():
        frames += [(exponent, stored), (exponent, stored + 1)]
        frames += [(exponent, MAX_STORED + 1)]

    return {
        'format': 'cellar seal 1',
        'dataKey': DATA_KEY.hex(),
        'wrappingKey': WRAPPING_KEY.hex(),
        'wrappingKeyId': KEY_ID,
        'grantSalt': GRANT_SALT.hex(),
        'bucket': PLACE[0],
        'key': PLACE[1],
        'plaintext': 'byte j is j mod 251',
        'objects': objects,
        'tables': [
            {
                'name': 'runs C',
                'runs': runs_json(far),
                'runTable': table_of(far).hex(),
            }
        ],
        'longestEntry': {
            'wrappingKeyId': long_id,
            'grantSuite': 3,
            'header': header.hex(),
            'runs': runs_json(long_runs),
            'runTable': long_table.hex(),
            'grantKey': key.hex(),
            'grantAssociatedData': associated.hex(),
            'grant': grant.hex(),
            'entry': entry_of(header, grant, long_table),
        },
        'hints': hints(),
        'nonces': [
            {
                'nonceLength': width,
                'counter': counter,
                'last': last,
                'nonce': nonce_of(width, counter, last).hex(),
            }
            for width in (12, 24)
            for counter in (
                255, 256, 4294967295, 4294967296, 4294967301, 1099511627777,
            )
            for last in (False, True)
        ],
        'endMarks': [
            {
                'suite': suite,
                'counter': 4294967301,
                'chunkKey': Sealed(suite, 12, 0).keys[0].hex(),
                'endMark': aead_seal(
                    suite,
                    Sealed(suite, 12, 0).keys[0],
                    nonce_of(nonce_length(suite), 4294967301, True),
                    b'',
                ).hex(),
            }
            for suite in (1, 2, 3)
        ],
        'frames': [
            {
                'chunkExponent': exponent,
                'storedLength': stored,
                'plaintextLength': (frame_of(stored, exponent) or (None,))[0],
                'chunkCount': (frame_of(stored, exponent) or (0, None))[1],
            }
            for exponent, stored in frames
        ],
        'grants': grants(),
    }


def grants():
    """Grants of one data key and header: a grant changes with its place and
    its wrapping key, and the seal id stays."""
    sealed = Sealed(1, 12, 4097)
    rows = []
    for name, wrapping_key, key_id, salt, place in (
        ('the first place', WRAPPING_KEY, KEY_ID, GRANT_SALT, PLACE),
        ('a second place under a second wrapping key', SECOND_WRAPPING_KEY,
         SECOND_KEY_ID, SECOND_GRANT_SALT, ('photos', 'user/u2/b.jpg')),
        ('a place that is not ASCII', WRAPPING_KEY, KEY_ID, GRANT_SALT,
         WIDE_PLACE),
    ):
        grant, key, associated = grant_of(
            1, wrapping_key, key_id, salt, DATA_KEY, sealed.header, place, b'')
        rows.append({
            'name': name,
            'suite': 1,
            'wrappingKey': wrapping_key.hex(),
            'wrappingKeyId': key_id,
            'grantSalt': salt.hex(),
            'bucket': place[0],
            'key': place[1],
            'header': sealed.header.hex(),
            'grantKey': key.hex(),
            'grantAssociatedData': associated.hex(),
            'grant': grant.hex(),
            'entry': entry_of(sealed.header, grant, b''),
            'sealId': seal_id_of(sealed.commitment, b'').hex(),
        })
    assert rows[0]['entry'] == sealed.entry
    return rows


def carried(metadata):
    """The hints a carry keeps: a prefix of them in name order."""
    kept, size = [], 0
    names = [name for name in metadata if name.startswith(HINT)]
    for name in sorted(names, key=lambda n: n.encode('utf-16-be'))[:8]:
        size += len((name + metadata[name]).encode('utf-8'))
        if size > 1024:
            break
        kept.append(name)
    return kept


def hints():
    def of(**values):
        return {HINT + name: value for name, value in values.items()}

    # The prefix of a hint's name is 16 bytes, so "a" and 483 are 500 bytes.
    rows = [
        ('nine names', {**{HINT + c: c for c in 'ihgfedcba'},
                        'cellar.enc.seal': 'x', 'title': 'x'}, 'abcdefgh'),
        ('exactly 1,024 bytes', of(a='v' * 483, b='v' * 507), 'ab'),
        ('one byte more', of(a='v' * 483, b='v' * 508), 'a'),
        ('the first that does not fit ends it, though a later one fits',
         of(a='v' * 483, b='v' * 600, c='v'), 'a'),
        ('the first does not fit', of(a='v' * 1008, b='v'), ''),
        ('bytes are counted, not characters', of(a='\u00e9' * 504), ''),
    ]
    for name, metadata, kept in rows:
        assert carried(metadata) == [HINT + c for c in kept], name
    return [
        {'name': name, 'metadata': metadata, 'kept': carried(metadata)}
        for name, metadata, _ in rows
    ]


# ── A reader, to prove each stated refusal ─────────────────────────────


class Refused(Exception):
    """The outcome of a read, as the refusals file writes it."""

    def __init__(self, outcome, **more):
        super().__init__(outcome)
        self.outcome = {'outcome': outcome, **more}


PATTERN = re.compile(
    r'1\.([A-Za-z0-9_-]{75})\.([A-Za-z0-9_-]{114,166})'
    r'(?:\.([A-Za-z0-9_-]{31,899}))?'
)


def suite_check(suite):
    if not (1 <= suite <= 3 or 128 <= suite <= 255):
        raise Refused('unknownSuite', found=suite)


def parse_table(table):
    count = int.from_bytes(table[:2], 'big')
    if len(table) != 2 + 21 * count or not 1 <= count <= 32:
        raise Refused('badEntry')
    runs, before = [], 0
    for i in range(count):
        at = 2 + 21 * i
        start = int.from_bytes(table[at:at + 5], 'big')
        if start <= before:
            raise Refused('badEntry')
        before = start
        runs.append((start, table[at + 5:at + 21]))
    if len({salt for _, salt in runs}) != count:
        raise Refused('badEntry')
    return runs


def read(metadata, body, stored, place, whole):
    """Reads the whole object, or the range that is its byte 0."""
    for name in metadata:
        if name.startswith(FAMILY) and name != SEAL:
            if not name.startswith(HINT):
                raise Refused('laterFamilyName')
    if SEAL not in metadata:
        raise Refused('notSealed')
    entry = metadata[SEAL]
    first = entry.split('.')[0]
    if re.fullmatch('[1-9][0-9]*', first) and int(first) > 1:
        raise Refused('laterEntry')
    match = PATTERN.fullmatch(entry)
    if not match:
        raise Refused('badEntry')
    fields = [unb64(text) for text in match.groups() if text is not None]
    if [b64(field) for field in fields] != entry.split('.')[1:]:
        raise Refused('badEntry')
    header, grant = fields[0], fields[1]
    table = fields[2] if len(fields) == 3 else b''

    if header[:4] != b'\x63\x6c\x72\x53':
        raise Refused('notASeal')
    if header[4] != 1:
        raise Refused('laterVersion', found=header[4])
    if header[7] != 0:
        raise Refused('unknownFlags')
    suite, exponent = header[5], header[6]
    suite_check(suite)
    if not 12 <= exponent <= 24:
        raise Refused('badChunkExponent')

    if grant[0] != 1 or grant[1] not in (1, 3):
        raise Refused('laterGrant')
    grant_suite, size = grant[2], grant[3]
    suite_check(grant_suite)
    if not 1 <= size <= 40 or len(grant) != 84 + size:
        raise Refused('badEntry')
    clear = grant[:4 + size]
    if not re.fullmatch(rb'[A-Za-z0-9][A-Za-z0-9._-]*', clear[4:]):
        raise Refused('badEntry')

    if (grant[1] == 3) != bool(table):
        raise Refused('badEntry')
    runs = parse_table(table) if table else []

    frame = frame_of(stored, exponent)
    if frame is None or (runs and runs[-1][0] > frame[1]):
        raise Refused('frame')
    length, count = frame

    salt, sealed = grant[4 + size:36 + size], grant[36 + size:]
    try:
        data_key = aead_open(
            grant_suite,
            grant_key_of(WRAPPING_KEY, grant_suite, salt),
            bytes(nonce_length(grant_suite)),
            sealed,
            associated_of(clear, header, place, table),
        )
    except DoesNotOpen as error:
        raise Refused('grant') from error
    prk = prk_of(data_key, header[8:24])
    if commitment_of(prk, header[:8]) != header[24:]:
        raise Refused('commitment')
    keys = [chunk_key_of(prk, header[:8])] + [
        chunk_key_of(prk, header[:8], r, s) for r, (_, s) in enumerate(runs, 1)
    ]

    unit, width = 2**exponent + TAG, nonce_length(suite)
    out = b''
    for i in range(count) if whole else range(min(1, count)):
        end = min((i + 1) * unit, stored - 16)
        try:
            out += aead_open(
                suite, keys[run_at(runs, i)], nonce_of(width, i, False),
                body[i * unit:end],
            )
        except DoesNotOpen as error:
            raise Refused('chunk', index=i) from error
    if whole or count <= 1:
        try:
            aead_open(
                suite, keys[-1], nonce_of(width, count, True),
                body[stored - 16:stored],
            )
        except DoesNotOpen as error:
            raise Refused('end') from error
    if whole and len(body) != stored:
        raise Refused('end')
    if whole and out != plaintext_of(length):
        raise AssertionError('a read answered other bytes')
    return out


def outcome_of(metadata, body, stored, place, whole):
    try:
        read(metadata, body, stored, place, whole)
    except Refused as refused:
        return refused.outcome
    return {'outcome': 'opens'}


# ── seal_1_refusals.json ───────────────────────────────────────────────


def flip(data, at, bit=1):
    return data[:at] + bytes([data[at] ^ bit]) + data[at + 1:]


def put(data, at, value):
    return data[:at] + bytes([value]) + data[at + 1:]


def refusals():
    base = Sealed(1, 12, 4097)
    second = Sealed(1, 12, 1, salt=SECOND_SALT)
    runs = Sealed(1, 12, 8193, runs=RUNS_A)
    chunk0, chunk1 = base.chunks
    rows = []

    def row(name, whole, ranged=None, *, of=base, base_name='N 4097',
            body=None, stored=None, entry=None, more=None, place=PLACE):
        ranged = ranged or whole
        metadata = {SEAL: entry or of.entry, **(more or {})}
        stated = [
            o if isinstance(o, dict) else {'outcome': o}
            for o in (whole, ranged)
        ]
        real = body if body is not None else of.body
        length = stored if stored is not None else len(real)
        found = [
            outcome_of(metadata, real, length, place, w) for w in (True, False)
        ]
        assert found == stated, (name, found, stated)
        rows.append({
            'name': name,
            'base': base_name,
            'metadata': metadata,
            'bucket': place[0],
            'key': place[1],
            'storedLength': length,
            'body': None if body is None else base64.b64encode(body).decode(),
            'wholeRead': stated[0],
            'rangeRead': stated[1],
        })

    def chunk(i):
        return {'outcome': 'chunk', 'index': i}

    # The body.
    row('body cut to nothing', 'frame', body=b'')
    row('body cut to 4112, the first chunk edge', chunk(0),
        body=base.body[:4112])
    row('body cut to 4128', 'end', body=base.body[:4128])
    row('chunk 1 removed, the true end mark kept', 'end',
        body=chunk0 + base.end)
    row('one byte removed from the last chunk', 'frame',
        body=chunk0 + chunk1[:-1] + base.end)
    row('one byte added, the length raised', chunk(1), 'opens',
        body=base.body + b'\x00')
    row('one byte added, the length unchanged', 'end', 'opens',
        body=base.body + b'\x00', stored=4145)
    row('chunks 0 and 1 swapped', chunk(0), body=chunk1 + chunk0 + base.end)
    row('one bit of chunk 1 changed', chunk(1), 'opens',
        body=flip(base.body, 4112))
    row('one bit of the end mark changed', 'end', 'opens',
        body=flip(base.body, 4144))
    row('the end mark of the N 4096 object', 'end', 'opens',
        body=chunk0 + chunk1 + Sealed(1, 12, 4096).end)

    # The header in the entry.
    def header(change):
        return entry_of(change, base.grant, b'')

    later = {'outcome': 'laterVersion', 'found': 2}
    row('header: e set to 13', 'grant', entry=header(put(base.header, 6, 13)))
    row('header: version set to 2', later, entry=header(put(base.header, 4, 2)))
    row('header: version set to 2 and e to 99', later,
        entry=header(put(put(base.header, 4, 2), 6, 99)))
    row('header: a flag set', 'unknownFlags',
        entry=header(put(base.header, 7, 1)))
    row('header: suite 9', {'outcome': 'unknownSuite', 'found': 9},
        entry=header(put(base.header, 5, 9)))
    # A number that is not assigned is refused before the exponent, and an
    # assigned one that a reader was not given only when the entry is well
    # formed.
    row('header: suite 9 and e to 99', {'outcome': 'unknownSuite', 'found': 9},
        entry=header(put(put(base.header, 5, 9), 6, 99)))
    row('header: suite 130 and e to 99', 'badChunkExponent',
        entry=header(put(put(base.header, 5, 130), 6, 99)))
    row('header: one bit of the salt changed', 'grant',
        entry=header(flip(base.header, 8)))
    row('header: one bit of the commitment changed', 'grant',
        entry=header(flip(base.header, 24)))

    # The grant.
    def grant(change):
        return entry_of(base.header, change, b'')

    row('grant: of the second object', 'grant', entry=grant(second.grant))
    row('grant: flags 0x05', 'laterGrant', entry=grant(put(base.grant, 1, 5)))
    row('grant: layout 2 with a wrong length', 'laterGrant',
        entry=grant(put(base.grant, 0, 2) + b'\x00'))
    row('grant: the id changed by one letter', 'grant',
        entry=grant(put(base.grant, 5, ord('2'))))
    row('grant: one bit of the grant salt changed', 'grant',
        entry=grant(flip(base.grant, 6)))
    row('grant: one bit of the sealed key changed', 'grant',
        entry=grant(flip(base.grant, 38)))
    row('grant: one bit of its tag changed', 'grant',
        entry=grant(flip(base.grant, 85)))
    row('the place changed to the bucket photo', 'grant',
        place=('photo', PLACE[1]))

    # The run table, from runs case A.
    def table(change, flags=3):
        return entry_of(runs.header, put(runs.grant, 1, flags), change)

    def runs_row(name, whole, ranged=None, **more):
        row(f'runs: {name}', whole, ranged, of=runs, base_name='runs A', **more)

    b, e = RUN_SALT_B, RUN_SALT_E
    runs_row('a table without bit 1', 'badEntry', entry=table(runs.table, 1))
    runs_row('a table without bit 1, and suite 130', 'badEntry',
             entry=entry_of(put(runs.header, 5, 130),
                            put(runs.grant, 1, 1), runs.table))
    runs_row('bit 1 without a table', 'badEntry', entry=table(b''))
    runs_row('a count of 0', 'badEntry', entry=table(put(runs.table, 1, 0)))
    runs_row('a start of 0', 'badEntry', entry=table(table_of([(0, b), (2, e)])))
    runs_row('equal starts', 'badEntry', entry=table(table_of([(2, b), (2, e)])))
    runs_row('falling starts', 'badEntry',
             entry=table(table_of([(2, b), (1, e)])))
    runs_row('33 runs', 'badEntry', entry=table(
        table_of([(i, bytes([i]) * 16) for i in range(1, 34)])))
    runs_row('a start above n', 'frame', entry=table(table_of([(1, b), (4, e)])))
    runs_row('two equal salts', 'badEntry',
             entry=table(table_of([(1, b), (2, b)])))
    runs_row('one salt bit changed', 'grant', entry=table(flip(runs.table, 7)))
    runs_row('the end mark sealed under the key of run 0', 'end', 'opens',
             body=b''.join(runs.chunks)
             + aead_seal(1, runs.keys[0], nonce_of(12, 3, True), b''))
    runs_row('chunk 2 sealed under the key of run 1', chunk(2), 'opens',
             body=runs.chunks[0] + runs.chunks[1]
             + aead_seal(1, runs.keys[1], nonce_of(12, 2, False),
                         plaintext_of(8193)[8192:])
             + runs.end)

    # The names, and the text of the entry.
    row('the name cellar.enc.later added', 'laterFamilyName',
        more={'cellar.enc.later': 'x'})
    row('the name cellar.enc.hint added', 'laterFamilyName',
        more={'cellar.enc.hint': 'x'})
    row('the name cellar.enc.hint.x added', 'opens',
        more={'cellar.enc.hint.x': 'x'})
    alphabet = (
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'
    )
    text = b64(base.header)
    loose = text[:-1] + alphabet[alphabet.index(text[-1]) + 1]
    assert unb64(loose) == base.header
    row('base64url text with an unused bit that is not zero', 'badEntry',
        entry=f'1.{loose}.{b64(base.grant)}')

    for first, outcome in (
        ('2', 'laterEntry'), ('10', 'laterEntry'),
        ('02', 'badEntry'), ('0', 'badEntry'), ('', 'badEntry'),
    ):
        row(f'the first field "{first}"', outcome, entry=first + base.entry[1:])

    # The grant opens, so only the commitment tells that its data key is not
    # the one of the header.
    other = flip(base.header, 24)
    row('a grant of another commitment, which opens', 'commitment',
        entry=entry_of(
            other,
            grant_of(1, WRAPPING_KEY, KEY_ID, GRANT_SALT, DATA_KEY, other,
                     PLACE, b'')[0],
            b''))
    row('a place whose bucket has a lone surrogate', 'illFormedPlace',
        place=('photos\ud83d', PLACE[1]))

    plain = base64.b64encode(b'plain').decode()
    hint, unknown = {'cellar.enc.hint.x': 'x'}, {'cellar.enc.later': 'x'}
    layer = [
        {'name': f'{name}, {mode}', 'mode': mode, 'metadata': metadata,
         'body': plain, 'outcome': outcome}
        for name, metadata, outcomes in (
            ('a plain body with only a hint', hint,
             ('UnencryptedObjectError', 'plain')),
            ('a plain body with a later name', unknown,
             ('laterFormat', 'laterFormat')),
        )
        for mode, outcome in zip(('required', 'byDefault'), outcomes)
    ]
    layer.append({
        'name': 'a streamed read whose object is replaced after its second '
                'chunk',
        'mode': 'required',
        'object': 'suite 1, runs A',
        'replacement': 'suite 1, the second object',
        'chunksBefore': 2,
        'outcome': 'an error, never a mix',
    })
    return {
        'format': 'cellar seal 1',
        'bases': {
            name: {
                'object': title,
                'entry': of.entry,
                'body': base64.b64encode(of.body).decode(),
            }
            for name, title, of in (
                ('N 4097', 'suite 1, e 12, N 4097', base),
                ('runs A', 'suite 1, runs A', runs),
            )
        },
        'codec': rows,
        'layer': layer,
    }


# ── seal_1_resumes.json ────────────────────────────────────────────────


def resumes():
    a, b, c = (span(first, 16) for first in (0x10, 0x20, 0x30))
    full = [(i, bytes([i]) * 16) for i in range(1, 33)]
    rows = [
        ('at the last start again', [(5, a)], 5, b, [(5, b)]),
        ('before the last start', [(10, a)], 8, b, [(8, b)]),
        ('at the second start', [(3, a), (10, b)], 10, c, [(3, a), (10, c)]),
        ('at the first start', [(3, a), (10, b)], 3, c, [(3, c)]),
        ('at chunk 0', [(5, a)], 0, b, None),
        ('a 33rd entry', full, 40, b, None),
    ]
    for name, table, start, salt, result in rows:
        kept = [(s, x) for s, x in table if s < start] + [(start, salt)]
        real = None if start == 0 or len(kept) > 32 else kept
        assert real == result, name
    return {
        'format': 'cellar seal 1',
        'rows': [
            {
                'name': name,
                'table': runs_json(table),
                'start': start,
                'salt': salt.hex(),
                'result': 'a new write' if result is None
                else runs_json(result),
            }
            for name, table, start, salt, result in rows
        ],
    }


# ── The published answers ──────────────────────────────────────────────


def check_published():
    """Each value is copied from the document its comment names."""
    x = bytes.fromhex
    # McGrew and Viega, "The Galois/Counter Mode of Operation", test case 13.
    assert aead_seal(1, bytes(32), bytes(12), b'') == x(
        '530f8afbc74536b9a963b4f1c4cb738b')
    # The same, test case 16.
    assert aead_seal(
        1,
        x('feffe9928665731c6d6a8f9467308308'
          'feffe9928665731c6d6a8f9467308308'),
        x('cafebabefacedbaddecaf888'),
        x('d9313225f88406e5a55909c5aff5269a'
          '86a7a9531534f7da2e4c303d8a318a72'
          '1c3c0c95956809532fcf0e2449a6b525'
          'b16aedf5aa0de657ba637b39'),
        x('feedfacedeadbeeffeedfacedeadbeefabaddad2'),
    ) == x('522dc1f099567d07f47f37a32a84427d'
           '643a8cdcbfe5c0c97598a2bd2555d1aa'
           '8cb08e48590dbb3da7b08b1056828838'
           'c5f61e6393ba7a0abcc9f662'
           '76fc6ece0f4e1768cddf8853bb2d551b')
    sunscreen = (
        b'Ladies and Gentlemen of the class of \'99: If I could offer you o'
        b'nly one tip for the future, sunscreen would be it.')
    key = span(0x80, 32)
    associated = x('50515253c0c1c2c3c4c5c6c7')
    # RFC 8439, section 2.8.2.
    assert aead_seal(
        2, key, x('070000004041424344454647'), sunscreen, associated
    ) == x('d31a8d34648e60db7b86afbc53ef7ec2'
           'a4aded51296e08fea9e2b5a736ee62d6'
           '3dbea45e8ca9671282fafb69da92728b'
           '1a71de0a9e060b2905d6a5b67ecd3b36'
           '92ddbd7f2d778b8c9803aee328091b58'
           'fab324e4fad675945585808b4831d7bc'
           '3ff4def08e4b7a9de576d26586cec64b'
           '6116'
           '1ae10b594f09e26a7e902ecbd0600691')
    # draft-irtf-cfrg-xchacha-03, appendix A.3.1.
    assert aead_seal(3, key, span(0x40, 24), sunscreen, associated) == x(
        'bd6d179d3e83d43b9576579493c0e939572a1700252bfaccbed2902c21396cbb'
        '731c7f1b0b4aa6440bf3a82f4eda7e39ae64c6708c54c216cb96b72e1213b452'
        '2f8c9ba40db5d945b11b69b982c1bb9e3f3fac2bc369488f76b2383565d3fff9'
        '21f9664c97637da9768812f615c68b13b52e'
        'c0875924c1c7987947deafd8780acf49')
    # RFC 4231, test case 2.
    assert mac(b'Jefe', b'what do ya want for nothing?') == x(
        '5bdcc146bf60754e6a042426089575c7'
        '5a003f089d2739839dec58b964ec3843')
    # RFC 5869, test case 1: the first 32 bytes of its output.
    prk = mac(x('000102030405060708090a0b0c'), b'\x0b' * 22)
    assert prk == x('077709362c2e32df0ddc3f0dc47bba63'
                    '90b6c73bb50f9c3122ec844ad7c2b3e5')
    assert mac(prk, x('f0f1f2f3f4f5f6f7f8f9') + b'\x01') == x(
        '3cb25f25faacd57a90434f64d0362f2a'
        '2d2d0a90cf1a5a4c5db02d56ecc4c5bf')


def main():
    check_published()
    print('published answers: agree')
    texts = {
        OUT / name: json.dumps(make(), indent=1, ensure_ascii=True) + '\n'
        for name, make in (
            ('seal_1.json', vectors),
            ('seal_1_refusals.json', refusals),
            ('seal_1_resumes.json', resumes),
        )
    }
    texts[KIT / 'seal_vectors.dart'] = dart_of(
        texts, {'seal_1.json': 'sealVectorsJson'})
    texts[OUT / 'seal_1.dart'] = dart_of(
        texts, {'seal_1_refusals.json': 'sealRefusalsJson',
                'seal_1_resumes.json': 'sealResumesJson'})
    failed = False
    for path, text in texts.items():
        name = path.relative_to(ROOT)
        if '--check' in sys.argv[1:]:
            same = path.exists() and path.read_text(encoding='ascii') == text
            failed = failed or not same
            print(f'{name}: {"same" if same else "DIFFERS"}')
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding='ascii')
            print(f'{name}: {len(text)} bytes')
    return 1 if failed else 0


def dart_of(texts, constants):
    """The files of `constants` as Dart strings: a browser and a phone cannot
    open them."""
    out = [
        '/// Test vectors of the seal format as strings, for a test that runs where',
        '/// no file can be opened. Written by tool/seal_vectors.py.',
        'library;',
    ]
    for name, constant in constants.items():
        text = texts[OUT / name]
        assert "'''" not in text
        out += ['', f'/// The text of {name}.',
                f"const String {constant} = r'''\n{text}''';"]
    return '\n'.join(out) + '\n'


if __name__ == '__main__':
    sys.exit(main())
