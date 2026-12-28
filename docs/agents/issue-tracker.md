# Issue tracker

Issues live in [GitHub issues](https://github.com/samcat116/strato/issues). Strato
used Linear until 2026-12-28; nothing is filed or changed there any more.

- **Project or theme**: a [milestone](https://github.com/samcat116/strato/milestones).
  Its description holds the goal, the decisions and, for larger work, the stages
  with their issues.
- **Priority**: one of the labels `priority: critical`, `priority: high`,
  `priority: medium` and `priority: low`. No label means nobody has set one.
- **Order**: mark an issue as blocked by another with GitHub's issue dependencies,
  and split large work into sub-issues. In the REST API these are
  `issues/{number}/dependencies/blocked_by` and `issues/{number}/sub_issues`.
- **Area and kind**: the other labels, such as `bug`, `networking` and `storage`.
  Triage roles are in [triage labels](triage-labels.md).

## Closing issues

Write `Fixes #123` in the pull request description or in a commit message, and
GitHub closes the issue when the change reaches `main`. Write `Refs #123` when
work remains. An issue number in a title or branch name closes nothing.

## Old `STR-` numbers

Code comments, commits and documents before the move name Linear issues, such as
`STR-446`. Each one has a GitHub issue; look up its number in
[`str-issue-numbers.csv`](../internal/str-issue-numbers.csv):

```bash
grep '^STR-446,' docs/internal/str-issue-numbers.csv
```

Use GitHub numbers in new code, commits and documents.
