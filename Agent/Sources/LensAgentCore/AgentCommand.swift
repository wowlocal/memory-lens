import LensDisk
import LensSampling
import LensWire
import LensWork

/// The command line of `tyto-agent`.
public enum AgentCommand {
    static let usage = """
    tyto-agent \(AgentServer.version): lets your devices see this machine’s resources in Tyto.
    Viewing is the default. Process termination and permanent deletion each need local approval on the managed computer.

    Usage: tyto-agent COMMAND [options]

      install     Start the agent at boot and print a pairing link. With sudo it starts
                  before anyone logs in.
      uninstall   Stop the agent and remove it. Keys and paired devices are kept.
      pair        Print a new pairing link. It works once, for 10 minutes.
      clients     List paired devices
      control     List, approve or revoke user-agent control requests. See control help
      revoke KEY  Remove a paired device, by the start of its key or by its name
      status      Print one reading and check whether the agent is running
      access      On macOS, show how to let the agent look into all folders
      disk PATH   Show what takes space in a folder; see disk --help
      agents      Coding agents such as Claude Code and Codex: what each uses and for which task
      who NAME    Who uses a port, a simulator or a process; see who --help
      lease       Take turns over shared resources; see lease --help
      skill       Teach the coding agents here to do so; see skill --help
      mcp         Offer the same to them as an MCP server; see mcp --help
      hook        Let them name their task after each request; see hook --help
      run         Run in the foreground
      connect     Join standard input and output with the agent. Tyto runs this over ssh

    Options:
      --port N          Port to listen on (default \(Wire.defaultPort))
      --bind ADDRESS    Listen on this address only; repeat for several (default: all)
      --name NAME       Name shown on your devices (default: the host name)
      --address HOST    Extra address to put into the pairing link; repeatable
      --state DIR       Folder for keys and lists
      --local           Accept connections from this machine only, so that devices come in over
                        ssh: in Tyto on a Mac add ssh://user@host
      --no-tailnet      Do not let in devices of the same Tailscale or Headscale account
                        without a pairing link
      --no-history      Do not record CPU, GPU and memory use once a minute
    """

    struct Options {
        var command = ""
        var arguments: [String] = []
        var port: UInt16?
        var bind: [String] = []
        var name: String?
        var addresses: [String] = []
        var state: String?
        var trustsTailnet = true
        var keepsHistory = true
        var folder: String?
        var always = false
        var noInteraction = false
        var json = false
        var gui = false
        var terminal = false

        init(_ arguments: [String]) throws {
            var rest = arguments[...]
            func value(_ option: String) throws -> String {
                guard let value = rest.popFirst() else { throw AgentError("\(option) needs a value") }
                return value
            }
            while let argument = rest.popFirst() {
                switch argument {
                case "--port":
                    guard let number = UInt16(try value(argument)), number > 0 else {
                        throw AgentError("--port needs a number from 1 to 65535")
                    }
                    port = number
                case "--bind": bind.append(try value(argument))
                case "--name": name = try value(argument).singleLine()
                case "--address":
                    let address = try value(argument)
                    guard HostRecord.isAddress(address) else { throw AgentError("\(address) is not a host name or an IP address") }
                    addresses.append(address)
                case "--state": state = try value(argument)
                case "--local":
                    bind = ["127.0.0.1"]
                    trustsTailnet = false
                case "--no-tailnet": trustsTailnet = false
                case "--no-history": keepsHistory = false
                case "--folder" where command == "control": folder = try value(argument)
                case "--always" where command == "control": always = true
                case "--non-interactive" where command == "control": noInteraction = true
                case "--json" where command == "control": json = true
                case "--gui" where command == "control": gui = true
                case "--terminal" where command == "control": terminal = true
                case "--help" where command == "control": self.arguments = ["help"]
                case "--help", "-h": command = "help"
                case "--version": command = "version"
                default:
                    guard !argument.hasPrefix("-") else { throw AgentError("Unknown option \(argument)") }
                    if command.isEmpty { command = argument } else { self.arguments.append(argument) }
                }
            }
        }
    }

    public static func main() -> Never {
        // The disk command has options of its own.
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "disk" { exit(DiskCommand.run(Array(CommandLine.arguments.dropFirst(2)), users: WorkCommand.builders)) }
        if CommandLine.arguments.count > 1, WorkCommand.names.contains(CommandLine.arguments[1]) { exit(WorkCommand.run(Array(CommandLine.arguments.dropFirst()), isApp: false, version: AgentServer.version)) }
        if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "disk-worker" { DiskWorker.run(Array(CommandLine.arguments.dropFirst(2))) }
        do {
            let options = try Options(Array(CommandLine.arguments.dropFirst()))
            switch options.command {
            case "run": try run(options)
            case "connect": try connect(options)
            case "pair": try pair(options)
            case "clients": try clients(options)
            case "control": try control(options)
            case "revoke": try revoke(options)
            case "status": try status(options)
            case "access": try access(options)
            case "benchmark": benchmark()
            case "install": try Service.install(options)
            case "uninstall": try Service.uninstall(options)
            case "version": print(AgentServer.version)
            case "help": print(usage)
            case "" where CommandLine.arguments.first?.split(separator: "/").last == "tyto":
                try status(options)
            case "": throw AgentError("No command given. Try tyto-agent help")
            default: throw AgentError("Unknown command \(options.command). Try tyto-agent help")
            }
            exit(0)
        } catch {
            log("\(error)")
            exit(1)
        }
    }
}
