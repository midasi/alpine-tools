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

## Open questions for the infra team

1. **Versioned packages** (`clang16` ... `clang23`, `llvm16`, `lua5.1` ...
   `lua5.4`): mapped to the general project, all but the newest would be
   flagged outdated for good, so they are in `review`, with a per-major project
   proposed where the family already uses one (`clang16`, `llvm16` ->
   `llvm~16`, so `clang21` -> `llvm~21`). But `llvm16` is mapped to `llvm~16`
   in Anitya, and pkgs.alpinelinux.org still shows it as "not found in
   Anitya"; `llvm~16` also reports 23.1.8 as its newest version, so its
   version filter does not work. How does pkgs.alpinelinux.org look a
   mapping up, and are per-major projects (with a working version filter) the
   way you want versioned packages handled, or should they stay unmapped?
