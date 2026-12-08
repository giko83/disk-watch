# Roadmap

Planned work lives in the [GitHub issues](https://github.com/giko83/disk-watch/issues); each issue has its goal and acceptance criteria. This page only gives the order. Nothing here is implemented until its issue is closed.

| Order | Issue | Goal | Why this order |
| --- | --- | --- | --- |
| 1 | — | No open issue | New work starts from a GitHub issue |

Design rules for every change:

- Bash and standard GNU tools only; `smartctl`, `curl` and `sendmail` stay optional.
- Nothing wakes a disk unless the user explicitly allows it.
- Offline tests with mocks for every change; no test touches real disks, journals or notification services.
- One pull request per issue, with README and docs updated in the same change.
- Hosts update with `sudo bash /opt/disk-watch/update.sh`; that command keeps working across releases.

Done so far is listed in the [changelog](../CHANGELOG.md).
