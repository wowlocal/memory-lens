/// The text of `Skill.inspection`.
enum InspectionSkillText {
    static let source = #"""
    ---
    name: memory-lens
    description: Inspect and act on macOS memory with the tyto CLI (the Tyto app from the command line). Use when asked where RAM went, which app or process uses the most memory or compressed memory, whether the Mac is swapping or under memory pressure, to watch memory over time, to find a process by name or PID, to quit or force-kill a process or a whole app group, to find out what fills the disk or takes space in a folder, or to open/drive the Tyto app.
    ---

    # Tyto CLI

    `tyto` exposes everything the Tyto app shows, and its actions, on the command line.
    Every command takes `--json` (sizes in bytes, stable camelCase keys); prefer it when you will parse
    the output. `tyto help` prints the full reference.

    If `tyto` is not on PATH, it is inside the app: `Tyto.app/Contents/Helpers/tyto`.
    Requires macOS 26.

    ## Questions → commands

    | Question | Command |
    | --- | --- |
    | Overview: pressure, RAM, swap, top apps | `tyto` (= `summary`) |
    | Where is physical RAM? | `tyto ram` |
    | Is the Mac swapping right now? | `tyto swap -i 2` (rates over 2 s) |
    | Memory pressure only | `tyto pressure` → `normal` / `elevated` / `critical` |
    | Which apps own compressed memory? | `tyto apps` |
    | Which apps have the largest footprint? | `tyto apps -m footprint` |
    | Processes of one app | `tyto group Safari` (name, partial name, bundle path, or a PID in it) |
    | Biggest processes overall | `tyto processes -s footprint -n 20` |
    | Find a process by name or PID | `tyto search python` / `tyto processes -q 4123` |
    | Everything, for analysis | `tyto snapshot` (always JSON, includes every process) |
    | Which coding agent uses what, and for which task? | `tyto agents --json` |
    | Who uses a simulator, a port, a process or a build folder? | `tyto who port:3000 --json` (or `simulator:UDID`, a PID, a path) |
    | Track over time | `tyto watch apps -i 5 -c 12 --json` (NDJSON, one line per sample) |
    | What fills the disk or a folder? | `tyto disk ~ --json` |
    | Which build folders and caches could go? | `tyto disk ~ --builds --json` |

    ## Disk usage

    `tyto disk [PATH]` lists what a folder holds, largest first. It only reads; there is no
    command that deletes. On Linux and on Macs without the app, `tyto-agent disk` is the same.

    - Work downwards one folder at a time: `disk ~ --json`, then `disk ~/Library --json`. The first
      call scans (seconds to minutes on a big disk); calls for folders inside it answer at once from
      that scan. Asking for a parent of a scanned folder starts a new scan.
    - `-n` sets the items per folder (default 20) and `-d` the levels (default 1). Keep both small:
      `omitted` and `omittedBytes` say what was left out.
    - `ageSeconds` tells how old the scan is. After something was deleted, pass `--refresh`: on macOS it
      reads only folders that changed, so it is cheap. `--full` reads everything and is rarely needed.
    - `--builds` lists all folders inside PATH, however deep, that a build tool can make again: `target`,
      `node_modules`, `.build`, anything with a `CACHEDIR.TAG`. `usedBy` names the coding agents that work on that project now: leave those folders.
      `--untracked` lists what else git ignores.
      That may be the only copy of data or recordings: never delete it without asking the person.
    - `bytes` is space taken on the disk. Files with several names count once. Copies made by APFS
      cloning count in full, so deleting one may free less.
    - `unreadableFolders` above zero means some folders are missing from the totals, on macOS usually
      because the terminal lacks Full Disk Access.

    ## Coding agents and leases

    `agents` finds coding agents (Claude Code, Codex and others) by their process trees and adds up what
    they started, with programs that outlived a session under `state: ended` or `unknown`. `lease` lets
    agents take turns over simulators, ports and heavy builds; see the skill `memory-lens-leases`, which
    `tyto skill install` gives to the agents on a computer. Run that only when the user asks.
    A null task or an empty `usedBy` means the owner or task is unknown. Watching process trees works
    without leases. Installing a skill gives instructions and does not book resources. For a remote
    build, check `tyto-agent agents --json` on the worker. Look in `leases` for commands run
    there with `lease run`, even when `agentPid` is null. A zero is a measured idle interval. A null
    rate is unavailable. Build folder sizes come from the latest disk scan of the project.

    ## Reading the numbers

    - **RAM categories** (`ram`) are disjoint and sum to installed RAM: uncompressed data (anonymous),
      compressed data in RAM (what the compressor physically occupies), wired, files in RAM (cache and
      mapped files, partly reclaimable), other, free. Units are binary (GiB).
    - **Memory Used** (`usedBytes`) excludes free and file-backed pages. Activity Monitor's
      `cachedFilesBytes` includes those file pages plus `purgeableBytes`, which also count as used.
      Never add the two totals. `appMemoryBytes` is anonymous memory less purgeable pages.
      `reusableBytes` describes resident pages that are available for reuse. They can still count
      as used after macOS drops them from a process's footprint. These details can be null.
    - **compressed** (per group or process) is the size of its compressed pages *before* compression.
      The sum across apps is therefore larger than "compressed data in RAM". Example: an app with 6 GiB
      compressed may occupy only 3 GiB of RAM in the compressor.
    - **footprint** is macOS `phys_footprint`. It already includes compressed pages; sums over groups
      can differ from physical RAM.
    - **share** in `apps --json` is a fraction of total compressed size (metric `compressed`) or of the
      largest group (metric `footprint`).
    - **Groups** follow the app bundle and the process tree: helpers join their app, everything under
      CoreSimulator becomes `iOS Simulator`, the Android `qemu-system-*` becomes `Android Emulator`;
      other processes are grouped by executable (`kind: executable`).
    - **Swap**: `usedBytes` is swap space on disk; `readPagesPerSecond` / `writtenPagesPerSecond` are
      swap-ins/outs per second over the sampling window. Non-zero writes mean the Mac is swapping now.
      The first line of `watch swap --json` has null rates (no previous sample yet).
    - Root daemons cannot be inspected by an ordinary process, so the CLI runs `top` (~0.5 s) to fill
      them in. `--fast` skips that; then `missingCompressedCount` in JSON tells how many lack data.

    ## Acting

    **Terminating processes is destructive. Only do it when the user asked for it, and name exactly
    what will be ended before running it.**

    ```sh
    tyto kill 4123 --yes                   # one process
    tyto kill "iOS Simulator" --yes        # every process of a group
    tyto kill 4123 --force --yes           # SIGKILL immediately
    tyto kill Safari --no-escalate --yes   # ask politely only, report survivors
    ```

    - Numbers are PIDs; anything else is a group query (resolved like `group`). Check an ambiguous
      name with `tyto group <name>` first; ambiguous queries fail with the candidates listed.
    - Default: GUI apps get a normal Quit (they may show a save dialog), other processes get SIGTERM;
      whatever is still running after `--timeout` seconds (default 5) gets SIGKILL ("force if needed").
    - Without `--yes` the CLI asks on a terminal and refuses when not interactive (exit 2).
    - PID 0/1 are refused. Other users' processes (root daemons) fail with "permission denied".
    - `--json` returns `results[]` with `pid`, `name`, `outcome` (`exited`, `running`, `failed`),
      `forced`, `error`. Exit status 1 when anything survived or failed.

    Other actions:

    ```sh
    tyto reveal Xcode                          # show the app bundle / executable in Finder
    tyto open                                  # open the Tyto app
    tyto open --group Safari -m footprint      # open (or drive the running app) on a group
    tyto open --search python --refresh
    ```

    ## Exit status

    `0` success · `1` sampling failed or a process survived · `2` usage error, nothing matched,
    or an ambiguous group query.

    """#
}
