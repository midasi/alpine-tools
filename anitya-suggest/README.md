# Anitya mapping suggestions for aports

These files list every aport of main and community (edge, `upstream/master`,
Dec 18, 2026) that has no Alpine mapping in Anitya (release-monitoring.org),
with a suggestion for each. Generated read-only by `anitya-suggest`; nothing
was written to Anitya.

| file | content |
| --- | --- |
| `anitya-<repo>-map.csv` | `map` |
| `anitya-<repo>-new.csv` | `new` |
| `anitya-<repo>-review.csv` | `review` |
| `anitya-<repo>-skip.csv` | `skip` |

`<repo>` is `main` or `community`. The lists are split by suggestion so that
GitHub can show each file as a table; each file leaves out the columns that
are empty for its suggestion.

## Suggestions

| suggestion | meaning |
| --- | --- |
| `map` | An existing Anitya project is the upstream (same repository, registry name or homepage, or the project other distributions map the package to) and lists the APKBUILD's version. Map the package to `project_id`. |
| `new` | No project exists; the upstream has a known backend. Create the project (`new_name`, `new_backend`, `new_version_url`), then map it. |
| `review` | Needs a person: no backend, only name matches, several matches, or the version is missing. `reason` says why; a folder backend is suggested where the download directory could work. |
| `skip` | Alpine's own package or no upstream source. |

## Columns

| column | content |
| --- | --- |
| `repo`, `origin`, `pkgver` | the aport |
| `maintainer` | from the APKBUILD (empty: unmaintained) |
| `suggestion`, `reason` | the class above and the evidence |
| `project_id`, `project`, `ecosystem` | the Anitya project (`map`, some `review`) |
| `new_name`, `new_backend`, `new_version_url` | the project to create (`new`; folder suggestions in `review`) |
| `homepage` | the APKBUILD's `url` |
| `candidates` | other Anitya projects found by name |

`new_version_url` holds what Anitya's `version_url` field expects for the
backend, which is not always a URL:

| backend | `new_version_url` |
| --- | --- |
| GitHub, SourceHut | `owner/project` (e.g. `rsyslog/libfastjson`) |
| Sourceforge | the SourceForge RSS feed name |
| GitLab, Gitea, Cgit, folder | the full URL |
| PyPI, CPAN, crates.io, npmjs, PECL, GNU project, GNOME | empty: `new_name` is the registry name |

Notes in `reason`: "its version check needs a look" means the project is right
but Anitya does not list the APKBUILD's version; "Alpine is behind" means
Anitya already knows a newer version. New projects are best verified with
Anitya's dry-run version check before they are created.

## Open question for the infra team

**Versioned packages** (`clang20` ... `clang23`, `llvm18` ... `llvm23`,
`ffmpeg6` ... `ffmpeg8`, ...) are in `review` with a per-major project proposed
(`llvm~20`, `ffmpeg~6`): mapped to the general project, all but the newest
would be flagged outdated for good. Is that the way you want them, or should
they stay unmapped? (pkgs.alpinelinux.org shows `llvm16` as "not found in
Anitya", although it is mapped to `llvm~16`.)

A per-major project must keep one major only. `llvm~16` ([#369425](https://release-monitoring.org/project/369425/)) does not:
it uses the GitHub backend with a regex, but Anitya applies a regex only with
the `custom` backend, so it sees every tag and reports 23.1.8.

**Our suggestion for LLVM:** keep the GitHub backend and filter instead of the
regex, for `llvm~16` and for each new `llvm~NN` alike:

| field | value |
| --- | --- |
| backend | `GitHub` |
| version_url | `llvm/llvm-project` |
| version_prefix | `llvmorg-` |
| version_filter | every other major: `17.;18.;19.;20.;21.;22.;23.;24` (for `llvm~16`) |
| pre_release_filter | `rc;init` |

`version_filter` matches substrings and has no negation (`!16.` does not
work), so each new LLVM major has to be added to the filters of the existing
projects. Paging is no problem here: new tags come first, so a new 16.x or
21.x release is seen, and Anitya keeps every version it once found. Only the
older versions of a new project may be missing at first.

Where upstream has a complete download directory, the `custom` backend needs
no maintenance: `ceph~16` ([#320486](https://release-monitoring.org/project/320486/)) reads `https://download.ceph.com/tarballs/`
with the regex `ceph-(16\..*?)\.tar\.gz`. LLVM has no such list.
