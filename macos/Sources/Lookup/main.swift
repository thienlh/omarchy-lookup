import AppKit
import LookupCore

/// `Lookup --print WORD`, `--setup` and `--build` run without a window, for
/// scripting and for checking the engine against the Linux tool.
func runCommandLine(_ arguments: [String]) -> Int32 {
    let engine = Engine()
    var words = arguments
    let offline = words.contains("--no-wiki")
    words.removeAll { $0 == "--no-wiki" }
    let command = words.removeFirst()
    let done = DispatchSemaphore(value: 0)
    var status: Int32 = 0
    Task.detached {
        defer { done.signal() }
        do {
            switch command {
            case "--setup":
                try await Setup(paths: engine.paths).run { FileHandle.standardError.write(Data(($0.message + "\n").utf8)) }
            case "--build":
                try Index.build(paths: engine.paths) { FileHandle.standardError.write(Data("indexing \($0)\n".utf8)) }
            default:
                guard engine.hasIndex else {
                    print("Chưa có dữ liệu từ điển / no dictionary index yet. Run: Lookup --setup")
                    status = 1
                    return
                }
                let query = cleanQuery(words.joined(separator: " "))
                guard !query.isEmpty else { return }
                let result = try engine.search(query)
                // The same rules and switches as the panel; --no-wiki turns
                // every online source off for this one run.
                let plan = await engine.plan(result, sources: offline ? .none : .saved())
                let hanViet = plan.hanViet ? await engine.hanViet.entry(query) : nil
                let article = plan.wikipedia ? await Wikipedia.summary(query) : nil
                print(renderPlain(result, hanViet: hanViet, article: article))
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            status = 1
        }
    }
    done.wait()
    return status
}

let arguments = Array(CommandLine.arguments.dropFirst())
if let first = arguments.first, ["--print", "--setup", "--build"].contains(first) {
    exit(runCommandLine(arguments))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
