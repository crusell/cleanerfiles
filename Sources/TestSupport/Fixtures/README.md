# Fixtures

Read through `Fixtures`. The subdirectories of `docs/testing.md` section 4.5 are created by the task that adds their first file:

- `listings/` (FTP)
- `transcripts/`
- `sftp/` (packet captures)
- `sigv4/`
- `webdav/<server>-<version>/`: replies of real servers, captured by spike S11 (December 2026). `<request>.headers` has the status line and the headers, `<request>.xml` the 207 document, `<request>.body` any other body. `depth0` and `depth1` are of one folder with 18 entries, the same on every server; `depth1-odd` has names that some servers change or leave out. Host names are replaced by `dav.example`; cookies and nonces are redacted.
- `askpass/`
- `archives/`: all made for this project.
  - `seed.*`: `SeedTree` in each format, with the time 2017-07-14 02:40:01 UTC, modes 644, 755 and 777, and the owner `owner` (501) and group `group` (20) where the format has them. The zip, tar.gz and tar.bz2 are compressed once more with xz, because they are large; the tar is inside `seed.tar.xz`. `seed.7z` is written by our own libarchive: the `bsdtar` of macOS changes accented names.
  - `encrypted-links.zip`: `file` and the link `link`, encrypted with ZipCrypto and the password `password`.
  - `unreadable-link.zip`: `before`, `link` and `after`, encrypted with AES and the same password. `link` was turned into a link afterwards, so libarchive fails for it.
  - `text-1MiB.zst`: 1 MiB of made-up words, for the benchmark.
- `shell-ls/` (legacy SCP)

## `askpass/`

`prompts.tsv`: one prompt of `ssh` per row, with a tab between the columns. `observed` is `no` for a text that is taken from the `ssh` program and was not seen: no hardware key was tested, and nothing was found that makes `ssh` say that it knows a key of another type. `hint` is `SSH_ASKPASS_PROMPT`; `(unset)` means none. `account` is the user and host that the connection expects. `class` is what the first prompt of an attempt with password authentication counts as. `<SPIKE>` in a prompt stands for a folder that the test fills in.

## `listings/`

Each file starts with lines `# Source:`, `# Licence:`, `# Taken:` and `# Command:` (`LIST` or `MLSD`). After that comes each line of the listing, as raw bytes, and below it what `Unit_FTP_ListParser` expects:

- `=> kind`, size, time, link target and name, with a tab between them and `-` for a value that is unknown. The time shows its precision: `2016-01-12` (day), `2016-01-12 14:30` (minute), or `2016-01-12 14:30:00Z` (second, zone known). For dates without a year, now is 2017-03-10 23:00 UTC.
- `=> dropped`: part of the listing but no entry (`total`, `.`, `..`).
- `=> skipped`: the line does not parse.
- `=> unsafe`: dropped because of its name.

The licence texts of the sources are in `listings-licences/`, unchanged.
