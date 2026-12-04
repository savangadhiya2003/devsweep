<div align="center">

```
██████╗ ███████╗██╗   ██╗███████╗██╗    ██╗███████╗███████╗██████╗
██╔══██╗██╔════╝██║   ██║██╔════╝██║    ██║██╔════╝██╔════╝██╔══██╗
██║  ██║█████╗  ██║   ██║███████╗██║ █╗ ██║█████╗  █████╗  ██████╔╝
██║  ██║██╔══╝  ╚██╗ ██╔╝╚════██║██║███╗██║██╔══╝  ██╔══╝  ██╔═══╝
██████╔╝███████╗ ╚████╔╝ ███████║╚███╔███╔╝███████╗███████╗██║
╚═════╝ ╚══════╝  ╚═══╝  ╚══════╝ ╚══╝╚══╝ ╚══════╝╚══════╝╚═╝
```

**Safe & precise developer disk cleaner for Windows**

Reclaim tens of gigabytes from `node_modules`, Flutter / Gradle / Rust / .NET build output,
and package-manager & IDE caches without touching your code or private files.

**Made By [Savan Gadhiya](https://github.com/savangadhiya2003)**

</div>

---

## Install

Open **PowerShell** and run:

```powershell
irm https://raw.githubusercontent.com/savangadhiya2003/devsweep/main/install.ps1 | iex
```

Then open a new terminal (cmd, PowerShell or Windows Terminal) and run:

```
devsweep
```

No admin rights, no dependencies. Works on Windows 10/11 with the built-in Windows PowerShell 5.1 or PowerShell 7.

<details>
<summary>Install from a clone instead</summary>

```powershell
git clone https://github.com/savangadhiya2003/devsweep
cd devsweep
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

Or run it without installing: `powershell -ExecutionPolicy Bypass -File .\devsweep.ps1`
</details>

## How it works

Just run `devsweep`. Everything is driven with the arrow keys and **Enter**, with nothing to type.

**1. Choose where to look**

```
  What should DevSweep scan?

 ►  Everything                       all drives + global caches  (recommended)
    One drive
    A specific folder
    Only global caches
```

**2. Watch it scan.** A live animated progress screen shows folders checked, what was found and the size counting up.

**3. Decide what to clean**

```
  √  Scan complete in 14.6s

  Found 43.98 GB you can free up
     D:      24.86 GB   55 project folder(s)
     C:      19.12 GB   15 cache(s)

  What would you like to do?

 ►  Clean everything recommended        23.55 GB   safe defaults - caution items stay
    Clean one drive only                           pick D:, C:
    Let me choose                                  tick groups or single folders
    Show protected folders                         what DevSweep will not touch, and why
    Exit without cleaning
```

**Let me choose** opens a checklist: `Space` ticks a group, `→` opens it so you can tick single folders, `A`/`N` select all/none, `Enter` continues.

```
  PROJECT FOLDERS
 ► ▪  Flutter / Dart  (build, .dart_tool)              19 folders    19.69 GB  ! 6 with release builds
   ■  Node.js packages  (node_modules)                  6 folders     3.76 GB
   □  Python virtual envs  (.venv, venv)                1 folder     14.0 MB  ! may hold packages you installed by hand
  GLOBAL CACHES
   ■  Gradle caches                                                   5.82 GB
   □  Dart / Flutter pub cache                                        4.34 GB  ! run flutter pub get afterwards

  Selected 23.55 GB   ·   42 project folder(s)   ·   9 cache(s)
```

**4. Confirm and clean.** A summary screen asks *Yes, clean it now / Adjust selection / Back*. Nothing is deleted before you pick **Yes**. Cleaning shows an animated progress bar with the space freed so far, then a summary per group and per drive.

> In terminals without colour support, or when output is piped, DevSweep falls back to a plain text menu automatically.

## Usage

```
devsweep                        scan all drives + global caches, choose interactively
devsweep D:\Work                scan one folder only
devsweep -DryRun -Detailed      list every folder that would go, delete nothing
devsweep -Caches                global caches only
devsweep -Projects              project folders only
devsweep -OlderThan 30          only projects you haven't touched for 30+ days
devsweep -OlderThan 30 -Yes     same, no prompts (pre-selected items only)
devsweep -Gui                   pick folders in a sortable window
devsweep -Json                  machine-readable report (never deletes)
devsweep -Exclude D:\Keep,E:\Vm never scan these folders
devsweep -Update                update to the latest version
devsweep -Uninstall             remove DevSweep
devsweep -Help                  all options
```

## Safety: what DevSweep will never delete

DevSweep is built around one rule: **only delete what a build tool or package manager can recreate exactly.**

| Guard | How it works |
|---|---|
| **Name + marker file** | A folder is only a candidate if its name *and* a project marker match: `node_modules` needs a `package.json` next to it, Flutter `build` needs `pubspec.yaml`, Rust `target` needs `Cargo.toml` **and** Cargo's `CACHEDIR.TAG` inside, Composer `vendor` needs `composer.json` **and** `vendor/autoload.php`, and so on. A random folder called `build` is ignored. |
| **Git-verified** | Inside a git repo, a folder must be **ignored by your `.gitignore`** and contain **zero tracked files**, as checked by git itself. If git can't confirm it, the folder is protected. Your git status is identical before and after. |
| **Generic names need git** | Ambiguous names (`dist`, `out`, `coverage`, JS `build`) are only cleaned inside a git repo that ignores them. |
| **Private files** | A build/cache folder that contains `.env`, `*.jks`, `*.keystore`, `key.properties`, `*.pem`, `*.p12`, `*.pfx`, `*.key`, `id_rsa`, `*.db`, `*.sqlite`, `*.tfstate` … is protected, unless that file is just a copy of one that still exists in your project (e.g. Flutter copying `assets/.env` into `build`). |
| **Release builds kept** | Build folders holding release APK / AAB / IPA / MSIX files are listed but **not pre-selected**. |
| **No link following** | Symlinks and junctions are never followed. If one sits inside a deleted folder, only the link is removed, never its target. |
| **Caution items opt-in** | Python venvs, Maven `~/.m2`, NuGet packages, pub cache, Playwright/Cypress browsers and the like are shown but never pre-selected. |
| **Credentials untouched** | Only cache *sub-folders* are cleaned. `gradle.properties`, `.m2/settings.xml`, `.cargo/credentials.toml`, `.npmrc`, pub/composer credentials, VS Code settings and workspace storage are never touched. |
| **Re-checked before delete** | Every folder is re-validated (still exists, not a link, marker still present) right before deletion. |
| **Opt-out file** | Put an empty `.devsweepignore` file in any folder to protect it and everything inside it. |
| **Audit log** | Every deleted path and its size is written to `%LOCALAPPDATA%\DevSweep\logs`. |
| **Tested** | [`tests/Safety.Tests.ps1`](tests/Safety.Tests.ps1) builds a sandbox of tricky projects (tracked build folders, junctions, lone `.env` files, look-alike folders) and checks that every protected file survives. |

## What it cleans

### Project folders

| Ecosystem | Folders | Requires |
|---|---|---|
| Node.js | `node_modules` | `package.json` |
| Flutter / Dart | `build`, `.dart_tool` | `pubspec.yaml` |
| Android / Gradle | `build`, `.gradle`, `.cxx`, `.externalNativeBuild` | `build.gradle(.kts)` / `settings.gradle(.kts)` |
| Next / Nuxt / SvelteKit / Angular | `.next`, `.nuxt`, `.output`, `.svelte-kit`, `.angular` | framework config |
| JS tools | `.turbo`, `.parcel-cache`, `.nx`, `.docusaurus`, `.astro`, Gatsby `.cache` | `package.json` |
| JS build output | `dist`, `build`, `out`, `coverage`, `.nyc_output`, `storybook-static` | `package.json` + git-ignored |
| Rust | `target` | `Cargo.toml` + Cargo tag |
| Java / Scala | `target` | `pom.xml` / `build.sbt` |
| .NET | `bin`, `obj` | `*.csproj` / `*.fsproj` / `*.vbproj` |
| C / C++ | `build`, `cmake-build-*` | `CMakeLists.txt` + `CMakeCache.txt` |
| Python | `__pycache__` (only `.pyc`), `.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `.tox`, `.nox` | |
| PHP | `vendor` | `composer.json` + `autoload.php` |
| Unity | `Library`, `Temp`, `obj` | `ProjectSettings/ProjectVersion.txt` |
| Unreal | `Intermediate`, `DerivedDataCache` | `*.uproject` |
| Godot, Swift, Zig, Elixir, Haskell, CocoaPods | `.godot`, `.build`, `zig-cache`/`zig-out`, `_build`/`deps`, `.stack-work`/`dist-newstyle`, `Pods` | their project file |
| *Caution (opt-in)* | Python `.venv`/`venv`, `.terraform`, Visual Studio `.vs` | |

### Global caches

npm · Yarn · pnpm (`store prune`) · Bun · node-gyp · Electron · TypeScript · Deno · Gradle caches & daemon logs · Android build cache · Android Studio & JetBrains caches/logs · VS Code / Cursor / VSCodium / Windsurf caches · Kotlin daemon · Cargo registry · Go build cache · pip · uv · Poetry · NuGet HTTP cache · Composer · Unity · Scoop · crash dumps · temp files older than 7 days

*Opt-in:* Gradle wrapper distributions · pub cache · NuGet packages · Go modules · Maven repository · Cypress · Playwright · Puppeteer · Hugging Face · PyTorch hub · Conda (`conda clean`) · Docker build cache (`docker builder prune`)

### Reported, never deleted

Android emulators, Android SDK system images, the Docker Desktop disk and WSL distro disks are listed with their size and a hint, so you can decide for yourself.

## Configuration (optional)

`%USERPROFILE%\.devsweep.json`:

```json
{
  "roots":   ["D:\\Projects", "C:\\Users\\me\\code"],
  "exclude": ["D:\\Projects\\client-archive"]
}
```

## FAQ

**Is it safe to delete `node_modules` / `build`?** Yes, that's the point: `npm install`, `flutter pub get`, `gradle build`, `cargo build` recreate them. The first build afterwards takes a little longer.

**Some items say "partly removed".** A file was in use (a running dev server, an IDE, a Gradle daemon). Close it (`gradlew --stop`) and run DevSweep again.

**Why is a folder "protected"?** Press `p` in the menu or run `devsweep -DryRun -Detailed` to see the exact reason for every protected folder.

## Contributing

Issues and PRs are welcome, especially new ecosystems. Every rule needs a marker file, and every new rule needs a case in `tests/Safety.Tests.ps1`:

```powershell
powershell -ExecutionPolicy Bypass -File tests\Safety.Tests.ps1
```

## License

[MIT](LICENSE) © Savan Gadhiya

<div align="center">

**If DevSweep freed up space for you, please ⭐ the repo so other developers can find it.**

Made By **Savan Gadhiya** · GitHub [@savangadhiya2003](https://github.com/savangadhiya2003)

</div>
