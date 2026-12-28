# Changelog

All notable changes to this project are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
While the version stays below `1.0.0`, breaking changes to configuration and
keys may land in a minor release; they will always be listed here.

## [Unreleased]

## [0.4.1] - 2026-12-28

### Fixed

- Closing the window while packages are being updated, installed or removed no
  longer stops half way with an error: the operation goes on to its end, says how
  it went and tells other plugins. A window opened meanwhile shows that it is busy
  ([#11](https://github.com/alessandropietrobelli/nuget.nvim/issues/11)).
- Closing the window while the versions of a package are fetched no longer raises
  an error ([#11](https://github.com/alessandropietrobelli/nuget.nvim/issues/11)).
- The packages appear as soon as they are read from the solution, instead of "No
  packages" until every quick check has finished; newer versions, vulnerabilities
  and deprecations fill in as they arrive
  ([#15](https://github.com/alessandropietrobelli/nuget.nvim/issues/15)).
- The text `Not found at the sources`, which `dotnet` can answer in place of a
  version, is no longer shown as the latest one. The details say when a package
  only has prereleases. Thanks to
  [@jayantkjais](https://github.com/jayantkjais)
  ([#16](https://github.com/alessandropietrobelli/nuget.nvim/issues/16)).
- Several small problems ([#18](https://github.com/alessandropietrobelli/nuget.nvim/issues/18)):
  - The solution is found when its path contains `,`, `[…]` or `{…}`.
  - Versions their authors unlisted are not offered as updates in project files.
  - A `Directory.Packages.props` created while Neovim runs is noticed by the
    project files.
  - Items with a `>` inside an attribute, such as a `Condition`, are seen.
  - Removing a package from a props file with Windows line endings leaves no
    blank line.
  - The window and its help fit editors smaller than 80×24.
- With central package management, installing a package at another version than the
  one in `Directory.Packages.props` no longer changes the other projects without
  asking: the version already there can be used, or changed for all of them
  ([#12](https://github.com/alessandropietrobelli/nuget.nvim/issues/12)).
- Central package management is recognised when it is turned on in
  `Directory.Build.props`, in an imported file, in the project or under a
  condition, so changing a shared version asks first there too. A version kept in
  a file that `Directory.Packages.props` imports can be changed
  ([#12](https://github.com/alessandropietrobelli/nuget.nvim/issues/12)).
- A project with a different version of a package per target framework shows all
  of them, not only the last: each is checked for updates and vulnerabilities, the
  details say which framework uses which, and changing the version says that it
  changes every framework
  ([#13](https://github.com/alessandropietrobelli/nuget.nvim/issues/13)).
- `U` leaves out the versions that are there on purpose, and names them: a pin
  (`[12.0.1]`), a range, a floating version, or one per target framework. `u` asks
  before replacing one
  ([#14](https://github.com/alessandropietrobelli/nuget.nvim/issues/14)).
- Large solutions no longer block the editor: with 300 projects of 40 references
  each, putting the list together takes 0.1 s instead of 1.9, and marking a
  package or typing in the filter 30 ms instead of 700
  ([#17](https://github.com/alessandropietrobelli/nuget.nvim/issues/17)).
- In a folder without a solution at most four `dotnet` read the packages at once,
  instead of one per project all together
  ([#17](https://github.com/alessandropietrobelli/nuget.nvim/issues/17)).

## [0.4.0] - 2026-12-26

### Added

- For an installed package with a newer version, the details link its release
  notes and, when its repository is on GitHub and both versions have a tag, the
  comparison between them (this needs `git`). `c` opens either
  ([#4](https://github.com/alessandropietrobelli/nuget.nvim/issues/4)).
- Packages from private feeds get details, release notes and quick update checks
  too, in the window and in project files: each package is asked about on the
  feed it comes from. Feeds that need no credentials work, and those with a
  clear-text password or an environment variable in `packageSourceCredentials`;
  credential providers (Azure Artifacts) do not. Project files only use the
  credentials in your own `NuGet.Config`, not those in a repository's.
  `:checkhealth nuget` says which feeds are asked and why the others are not
  ([#3](https://github.com/alessandropietrobelli/nuget.nvim/issues/3)).

### Changed

- With several feeds configured, a package that was never restored and has no
  `packageSourceMapping` is not asked about directly: newer versions come
  from `dotnet`, and the details say why there is nothing else.
- `o` opens nuget.org only for packages that come from there, and says so for the
  others.

### Fixed

- The ids of packages from private feeds are no longer sent to nuget.org by the
  quick checks, the details pane and the versions in project files
  ([#3](https://github.com/alessandropietrobelli/nuget.nvim/issues/3)).
- Without `curl`, selecting a package no longer raises an error.

## [0.3.0] - 2026-11-14

### Added

- Each update is labelled `patch`, `minor` or `major`, majors highlighted, and a
  package whose latest version is a major update also shows the highest one on
  the same major, once its versions are known. `⏎` on it in the Updates tab,
  and the menu on the Installed tab, offer both; `v` tags it `same major`
  ([#1](https://github.com/alessandropietrobelli/nuget.nvim/issues/1)).
- `U` can be limited to updates within the major or the minor version: `b` on
  the Updates tab cycles the limit for the session, and `updates.max_bump`
  sets it (`"major"` by default, as before). Each project goes to the highest
  version the limit allows from the one it is at, leaving out versions their
  authors unlisted. Packages with nothing within the limit are dimmed and
  skipped, and the confirmation groups the updates as patch, minor and major,
  naming what it skips and the packages whose versions could not be fetched
  ([#1](https://github.com/alessandropietrobelli/nuget.nvim/issues/1)).
- Versions inside project files, opt-in with `inline.enabled` or `:Nuget inline`:
  `.csproj`, `.fsproj`, `.vbproj`, `Directory.Packages.props`,
  `Directory.Build.props` and `Directory.Build.targets` show at the end of each
  package line its latest version and kind, vulnerabilities and deprecation,
  from nuget.org and never from `dotnet list package`.
  `:Nuget update` and `:Nuget version` change the version of the package under
  the cursor in the buffer itself, or go to its `PackageVersion` under central
  package management; `inline.keys` maps them
  ([#2](https://github.com/alessandropietrobelli/nuget.nvim/issues/2)).

### Fixed

- A request to nuget.org that fails (no network, a timeout) is no longer taken
  for a package or version nuget.org does not have: details and deprecations
  are asked again instead of staying empty for the session.
- The nuget.org vulnerability database is downloaded once when it is asked for
  from several places at the same time.

## [0.2.0] - 2026-11-02

### Added

- `open({ package = "Id" })` opens the window on that package, in the
  Installed tab; with the window already open, it moves the cursor there.
- `open({ project = ... })` also updates the project picked for installs when
  the window is already open.
- A `User NugetPackagesChanged` event after every change, with the solution
  in `data.target`, so other plugins can reload the files `dotnet` rewrote.
  dotnet-tree.nvim uses both: its `a` key opens this window.

### Fixed

- A `dotnet` command whose working folder no longer exists (a project moved
  while the window was open) runs from the current directory instead of
  failing before it starts.

## [0.1.1] - 2026-11-02

No change to the plugin's code.

### Added

- `:help nuget`: the help file, generated from the README with panvimdoc, so the
  documentation is there inside Neovim. Sections have short tags, such as
  `nuget-usage` and `nuget-configuration`.
- A "See also" section pointing to dotnet-tree.nvim and dotnet-counters.nvim.

## [0.1.0] - 2026-11-02

First public release.

### Added

- One floating window over the whole solution, with four tabs:
  - **Browse**: search every configured feed as you type, and install into the
    projects you pick, at the version you pick.
  - **Installed**: every package with its versions per project, a newer
    version when there is one, advisories, deprecations, and the vulnerable
    packages that only come in transitively.
  - **Updates**: vulnerable packages first; update one, the marked ones or all.
  - **Consolidate**: packages referenced at different versions across projects,
    brought to one version.
- A details pane: description, license, authors, release date, project site,
  dependencies for the frameworks in use, advisories with their links, and the
  replacement suggested for deprecated packages.
- Quick answers from nuget.org — newer versions, the vulnerability database
  NuGet audit uses (checked against every resolved version, transitive ones
  included), deprecations — in seconds, while `dotnet list package --outdated`
  confirms them in the background and adds private feeds.
- Versions changed where they are written: in the project, in
  `Directory.Packages.props` (once for every project), as a `VersionOverride`,
  in `Directory.Build.props` or as a `GlobalPackageReference`. The last two,
  which `dotnet add` refuses to edit, are changed in the file itself, followed
  by a restore. A version that is an MSBuild property is never overwritten.
- A confirmation before changing a shared version that also affects projects
  that were not picked.
- `:Nuget`, `:Nuget <tab>` and `:Nuget <query>`, and a Lua API
  (`require("nuget").open({ tab, query, project, solution })`).
- Prerelease versions on demand (`p`), refresh (`r`), links to nuget.org, the
  project site and advisories, `?` for every key.
- Highlight groups linked to standard ones, and `:checkhealth nuget`.

### Known limitations

- Feeds without NuGet's search service cannot be searched; they are reported
  once per session, and installing from them still works.
- Package details come from nuget.org only.
- Newer versions on private feeds appear when `dotnet list package --outdated`
  finishes, which takes a couple of minutes on a large solution.
- Where a version is written is read from the files, not from an MSBuild
  evaluation: conditions are not decided and only the `Directory.Build.props`
  chain and `Directory.Build.targets` are followed.
- `packages.config` projects are not supported.

[Unreleased]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.4.1...HEAD
[0.4.1]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/alessandropietrobelli/nuget.nvim/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/alessandropietrobelli/nuget.nvim/releases/tag/v0.1.0
