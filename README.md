# SyncKit

One collection of records on all of a person's devices, with no server of ours. Files meet in a place the person owns:

- **Google Drive**: signed in with the same account on each device, there's nothing else to set up. The files are in the
  app's own hidden folder, which no other app sees.
- **A bucket** that works like Amazon S3 (Cloudflare R2, Backblaze B2, MinIO), locked with a passphrase.
- **A folder** that some service keeps the same everywhere (iCloud Drive, Syncthing).

Changes merge field by field: edits to different fields of one record both stay, and the newest change to one field wins.
Nothing is lost offline, and a deleted record doesn't come back. The format came from Slipway's sync, and AndroidLib's
`:sync` reads and writes the same files: [docs/FORMAT.md](docs/FORMAT.md).

macOS 14 or iOS 17 or later. No strings: an app words each `SyncProblem` in its own languages.

## Add it to an app

```swift
.package(url: "https://github.com/matguitarist/SyncKit", from: "0.1.0"),
.product(name: "SyncKit", package: "SyncKit"),
```

## Use it

**1. A store.** The app gives its records and takes others in:

```swift
struct LibrarySync: SyncStore {
    func records() throws -> SyncRecords          // every live record by "kind/id", every field, empty ones as .null
    func join(_ remote: SyncRecords) throws -> Set<String>    // once, on a device's first sync: two collections become one
    func apply(_ incoming: SyncRecords, sent: SyncRecords, known: SyncRecords) throws -> Set<String>
    var files: Set<String> { get throws }         // the person's own pictures, with readFile and keepFile
}
```

`join` and `apply` give back the records that can't be kept yet. They come again with every sync, and are never taken for
deleted. Keep a copy of what was here before a `join`.

**2. A keeper**, one for each store:

```swift
let keeper = SyncKeeper(.init(app: "collecium", googleClient: "123-abc.apps.googleusercontent.com",
                              keychain: Keychain(service: "…"), folder: supportFolder), store: store)
keeper.onArrival = { model.reload() }   // another device's changes are in the store
keeper.changed()                        // after each change made here: it syncs two seconds later
keeper.setActive(true)                  // in front: every 30 seconds. Behind: every 5 minutes
```

**3. Settings.** `canUseDrive`, then `useDrive(from: window)`. For a bucket or a folder, `check(.bucket(key))`, then
`finish(passphrase:)` when `setup` says whether it's a new one (`.new`, at least `shortestPassphrase` characters) or the
one it already has (`.join`). Show `status`, `problem` and `isWorking`. `turnOff()` removes nothing, here or there.

`googleClient` nil hides Google Drive.

## Google Drive

An app needs a Google Cloud project, made by its owner, with the Google Drive API on:

1. The consent screen, with the scope `.../auth/drive.appdata` and nothing else. It isn't a sensitive scope. Publish it:
   while it's in testing, a sign-in ends after 7 days.
2. A client of type **iOS** for the Mac, iPhone and iPad app, with its bundle ID. Its ID goes in `googleClient`. It isn't a
   secret.
3. A client of type **Android** for each package name and signing key. Its ID isn't needed in the app.

All of them in one project: the hidden folder belongs to the project's app. `driveFolder` keeps a debug copy's files apart.

What Google could read: without a passphrase, the key is beside the files. Say so in the app.

## In tests

`SyncKeeper(_:store:google:open:)` takes any `SyncFolder`, such as a `SyncFileFolder` in a temporary folder, with
`startDrive()` for the sign-in and `Keychain.inMemory`.

## License

MIT. See [LICENSE](LICENSE).
