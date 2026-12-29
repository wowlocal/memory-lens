/// A skill that coding agents can be given. Tests compare the texts with `skills/NAME/SKILL.md`:
/// the agent for Linux is a single file and can only carry them inside.
public struct Skill: Sendable, Equatable {
    public let name: String
    let source: String

    /// Taking turns over what agents share.
    public static let leases = Skill(name: "memory-lens-leases", source: SkillText.leases)
    /// Reading memory and disks with the command line of the Mac app.
    public static let inspection = Skill(name: "memory-lens", source: InspectionSkillText.source)

    static func all(isApp: Bool) -> [Skill] { isApp ? [leases, inspection] : [leases] }
}

enum SkillText {

    static let leases = #"""
    ---
    name: memory-lens-leases
    description: Use tyto lease run before starting builds, tests, benchmarks, UI automation, simulators, emulators, physical device installs or shared servers. Covers swift build, swift test, xcodebuild, cargo, Gradle, npm, make and jobs sent through Rex, SSH or mojo-run. Claim the resource on the worker running the command. Also use to identify who holds a device, port or build.
    ---

    # Leases between coding agents

    Before a build, test, benchmark, UI automation run or shared device session, wrap the
    command in `tyto lease run`. The lease records the task on the machine doing the work
    and releases its resources on exit. This includes failed commands. Tyto passes the exit
    status back to the caller. A skill, task label or observed build alone takes no lease.

    ## Claim resources on the worker

    Follow the project's existing build and offloading instructions. Use the same resource
    names as other jobs on that worker. If a wrapper already holds the right resources,
    keep that wrapper. For example, replace `shop` and `UDID` with the project and device in use.

    ```sh
    tyto lease run build:shop --task "Shop tests" --wait 120s -- swift test --jobs 4
    tyto lease run build:shop simulator:UDID --task "Check login" --wait 120s -- xcodebuild test -destination id=UDID
    tyto lease run device:UDID --task "Install Shop" --wait 120s -- xcrun devicectl device install app --device UDID Shop.app
    ```

    With Rex, SSH or mojo-run, put the lease **inside** the worker command. The worker with
    only Tyto Agent installed has `tyto-agent`. Use its absolute path if needed. For example,
    the following commands run on the worker, after connecting or transferring the project.

    ```sh
    "$HOME/.local/bin/tyto-agent" lease run build:shop --task "Shop tests" --wait 120s -- cargo test
    "$HOME/.local/bin/tyto-agent" lease list
    ```

    Use a short, non-sensitive task label. Leave prompts, credentials and command lines out of it.
    When several resources are needed at once, list them in one command. Exit status 75 means
    busy. Wait for the lease or use another available resource.

    ## Hold a resource across several commands

    ```sh
    tyto lease take simulator:UDID --task "Fix login" --for 30m --wait 90s
    # … use exactly that simulator …
    tyto lease release simulator:UDID
    ```

    The lease belongs to your session and ends with it, or after `--for` (default 30 min). Take it again
    with the same `--task` to renew. Release it as soon as you are done.

    ## Names

    `simulator:UDID` · `emulator:AVD` · `device:UDID` · `port:3000` · `build` (compiling or tests that keep
    all cores busy) · `desktop` (mouse, keyboard and windows). Any other name works if all agents use the
    same one, such as `build:shop`. Name several to get all of them or none.

    - `--task` is a few words a person understands. Helpers working side by side need different tasks:
      the same agent with the same task is let in again, with another task it waits its turn.
    - `--slots 2` lets two hold it at once, `--shared` any number that only read.

    ## When it is busy

    Exit status 75 means that somebody else holds it; the message says who, for what and how long at most.

    - Wait with `--wait` (first come, first served), shorter than the time limit of your own tool.
    - Or do something else first, or use another simulator or port.
    - Never use `release --force` on your own. Ask the person, and say whose lease it is.

    ## Say what you work on, and see the others

    ```sh
    tyto lease task "Fix login"      # shown next to the memory and CPU you use
    tyto agents --json               # agents, tasks, memory, ports, simulators, leftovers
    tyto who simulator:UDID --json   # or port:3000, a PID, or a folder
    tyto lease list --json
    ```

    Build folders (`target`, `node_modules`, `.build`, DerivedData) need no lease: they count as used by the
    agents that work in that repository or worktree. Before you delete one that is not yours, ask
    `tyto who PATH`, and leave it alone while somebody works there.

    ## Mark what belongs to a task

    What you start is counted as yours by itself. Mark the rest: servers or training runs started elsewhere,
    and folders outside of your project. With several tasks at once, give each its own mark.

    ```sh
    tyto lease mark 4123 5177 --task "Fix login" --folder /tmp/login-build
    tyto lease unmark --task "Fix login"
    ```

    The person sees memory, CPU, GPU and disk traffic of each task, and what its folders take on the disk. Run
    the same command again after the folders have grown. A process has one task. A mark ends with your session.

    `agents` also finds agents that take no leases, by their process trees. `task` or `usedBy` that is
    null or empty means unknown, not free: ask before you stop something you did not start.

    Exit status: `0` done · `1` failed · `2` wrong usage, or `who` found nobody · `75` busy.

    """#
}
