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
    description: Take turns with other coding agents on this computer over simulators, emulators, heavy builds, ports and the desktop, and see which agent uses what and for which task. Use before booting or using a simulator or emulator, before a heavy build or test run, before UI automation, or when a port, device or memory is taken and you need to know by whom.
    ---

    # Leases between coding agents

    Several agents may work on this computer at once. A lease says that a resource is taken, by whom and
    for which task. The person sees it in Memory Lens. Leases are advice: nothing is blocked or ended.

    ## Hold a resource while a command runs (best)

    ```sh
    memory-lens lease run build --task "Fix login" --wait 90s -- make test
    memory-lens lease run simulator:UDID --task "Fix login" -- xcodebuild test -destination id=UDID …
    ```

    The lease ends with the command, even after a crash. The exit status is that of the command.

    Run this on the computer doing the work. For a build over Rex or SSH, put the lease inside the
    remote command. Where only the server is installed, use `memory-lens-agent` on that host.
    The task and the command's usage then appear on the worker, even without a local coding agent.
    Use a short, non-sensitive task name. Do not copy prompts, credentials or command lines into it.

    ## Hold a resource across several commands

    ```sh
    memory-lens lease take simulator:UDID --task "Fix login" --for 30m --wait 90s
    # … use exactly that simulator …
    memory-lens lease release simulator:UDID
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
    memory-lens lease task "Fix login"      # shown next to the memory and CPU you use
    memory-lens agents --json               # agents, tasks, memory, ports, simulators, leftovers
    memory-lens who simulator:UDID --json   # or port:3000, a PID, or a folder
    memory-lens lease list --json
    ```

    Build folders (`target`, `node_modules`, `.build`, DerivedData) need no lease: they count as used by the
    agents that work in that repository or worktree. Before you delete one that is not yours, ask
    `memory-lens who PATH`, and leave it alone while somebody works there.

    ## Mark what belongs to a task

    What you start is counted as yours by itself. Mark the rest: servers or training runs started elsewhere,
    and folders outside of your project. With several tasks at once, give each its own mark.

    ```sh
    memory-lens lease mark 4123 5177 --task "Fix login" --folder /tmp/login-build
    memory-lens lease unmark --task "Fix login"
    ```

    The person sees memory, CPU, GPU and disk traffic of each task, and what its folders take on the disk. Run
    the same command again after the folders have grown. A process has one task; a mark ends with your session.

    `agents` also finds agents that take no leases, by their process trees. `task` or `usedBy` that is
    null or empty means unknown, not free: ask before you stop something you did not start.

    Exit status: `0` done · `1` failed · `2` wrong usage, or `who` found nobody · `75` busy.

    """#
}
