# State files of a released agent

These files are what an agent keeps on its host, with nearly every field set, as
the code on `main` at `62e1b6cd` (2026-12-29) wrote them.
`StateFileCompatibilityTests` reads each one, writes it again and fails if
something of it is gone or changed: an agent that comes back after a failed
update reads what the new version wrote in the meantime.

- **Adding a field:** nothing to do for the test. Add the field here once a
  release writes it, so that it can't disappear later.
- **Removing or renaming a field, or changing its values:** keep writing the old
  form until every version that an update can come from does without it. Only
  then change the file here.
