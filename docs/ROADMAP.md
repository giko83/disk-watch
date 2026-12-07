# Roadmap

Planned work lives in the [GitHub issues](https://github.com/giko83/disk-watch/issues); each issue has its goal and acceptance criteria. This page only gives the order. Nothing here is implemented until its issue is closed.

| Order | Issue | Goal | Why this order |
| --- | --- | --- | --- |
| 1 | [#25](https://github.com/giko83/disk-watch/issues/25) | Track self-test progress and results | Builds on `smart-test start` (#19, done) |
| 2 | [#20](https://github.com/giko83/disk-watch/issues/20) | Scheduled self-tests per disk | Needs #19, #25 and #28 |
| 3 | [#23](https://github.com/giko83/disk-watch/issues/23) | Stable disk IDs and USB/SAT capability detection | Serial/WWN IDs already work; by-id discovery and capability checks remain |
| 4 | [#21](https://github.com/giko83/disk-watch/issues/21) | SMART and self-test history | Readings, retention and export are done; self-test history follows #25 |
| 5 | [#106](https://github.com/giko83/disk-watch/issues/106) | Disk quality score: counter history, trend and weighted risk | Meaningful only with scheduled readings (#20, #28) |

Design rules for every change:

- Bash and standard GNU tools only; `smartctl`, `curl` and `sendmail` stay optional.
- Nothing wakes a disk unless the user explicitly allows it.
- Offline tests with mocks for every change; no test touches real disks, journals or notification services.
- One pull request per issue, with README and docs updated in the same change.
- Hosts update with `sudo bash /opt/disk-watch/update.sh`; that command keeps working across releases.

Done so far is listed in the [changelog](../CHANGELOG.md).
