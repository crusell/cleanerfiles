# Fixtures

Read through `Fixtures`. The subdirectories of `docs/testing.md` section 4.5 are created by the task that adds their first file:

- `listings/` (FTP)
- `transcripts/`
- `sftp/` (packet captures)
- `sigv4/`
- `webdav/`
- `askpass/`
- `archives/`
- `shell-ls/` (legacy SCP)

## `listings/`

Each file starts with lines `# Source:`, `# Licence:`, `# Taken:` and `# Command:` (`LIST` or `MLSD`). After that comes each line of the listing, as raw bytes, and below it what `Unit_FTP_ListParser` expects:

- `=> kind`, size, time, link target and name, with a tab between them and `-` for a value that is unknown. The time shows its precision: `2016-01-12` (day), `2016-01-12 14:30` (minute), or `2016-01-12 14:30:00Z` (second, zone known). For dates without a year, now is 2017-03-10 23:00 UTC.
- `=> dropped`: part of the listing but no entry (`total`, `.`, `..`).
- `=> skipped`: the line does not parse.
- `=> unsafe`: dropped because of its name.

The licence texts of the sources are in `listings-licences/`, unchanged.
