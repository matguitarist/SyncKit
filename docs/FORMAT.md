# Sync format, version 1

SyncKit (Swift) and AndroidLib's `:sync` (Kotlin) read and write this. It is Slipway's format, with a vault that can open
without a passphrase and pictures under `files/`. `docs/vectors/` has the same sync written by each side: every reader must
end with the same records from both. Their passphrase is `café vector phrase`.

## What's there

```text
vault.json
devices/<device id>/0000000001.batch
devices/<device id>/0000000203.snapshot
files/<name>.sealed
```

A device writes only in its own folder, so no two devices write the same file. `files/` is the exception, and it's safe: a
name is one picture for good.

In Google Drive the app's hidden folder (`appDataFolder`) has no folders of its own here: a file's name is its whole path,
after the app's name (`collecium/devices/…`). Drive lets two files have one name: the first made (by `createdTime`, then
`id`) is the one, on every device. In a bucket, paths are keys under the key's prefix.

## vault.json

| Field | Means |
| --- | --- |
| `format` | 1 |
| `kdf` | `pbkdf2-sha256`, or `none` for an open vault |
| `iterations` | PBKDF2 rounds, 1,000,000 on a new vault. 0 when open |
| `salt` | 32 random bytes, base64. It also names the vault: another salt is another vault |
| `check` | The text `<app>-vault`, sealed under the name `vault`, base64 |
| `key` | Open vaults only: the 32 bytes of the key, base64 |

With a passphrase the key is PBKDF2-HMAC-SHA256 of it, normalized to Unicode NFC, in UTF-8, 32 bytes, and the file holds no
secret. An **open** vault is for a place only the person's account opens, Google Drive's hidden folder: whoever runs that
place could read the files.

Two devices can set up at once. A bucket refuses the second vault. In Drive both look again, and the one that wasn't first
removes its own.

## Sealed files

`"TMB1"`, a random 12-byte nonce, the ciphertext, and the 16-byte tag. AES-256-GCM, with the file's path from the top, in
UTF-8, as additional data, so a file can't be swapped for another. In Drive that's the path without the app's name.

## Batches and snapshots

JSON, then spaces up to a multiple of 1024 bytes:

```json
{"format":1,"ops":[{"k":"item","id":"UUID","f":"title","v":"Tin Whistle","c":{"ms":1793000000000,"n":0,"d":"device id"}}]}
```

| Op field | Means |
| --- | --- |
| `k`, `id` | The record's kind, and its name: `item/UUID` |
| `f` | The field. `_deleted` true removes a record, false brings it back |
| `v` | Its value: text, a number, true or false, a list, an object. Null is an empty field. One that was never anything isn't sent |
| `c` | Its clock: milliseconds since 1970, a counter, and the device |

Clocks compare by `ms`, then `n`, then `d`. Before stamping a change, a device moves its clock past every clock it has seen
and past the current time.

**Merging.** For each record and field, the highest clock wins, in any order.

**Deletes.** When `_deleted` true wins, every other field of the record is forgotten. Changes to a deleted record are
ignored unless `_deleted` false has a higher clock: a device bringing a record back writes that first, then every field.

**Reading.** For each other device, its newest snapshot if it's past what was read, then batches in order, stopping at a gap
or at a file that hasn't come. A device writes a snapshot of everything after 200 batches, then removes its older files.

**The first sync** reads everything there before it says anything, and stops if a file can't be read. The app then makes one
of the two collections. After that, what differs from what was agreed is a change made here.

**What a version doesn't know** passes through: a field it doesn't list, and a record it can't keep yet, stay in what it
remembers, and are never sent as deleted.
