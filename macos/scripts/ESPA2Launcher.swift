// SPDX-License-Identifier: MIT
import AppKit

// The command owns the service groups and waits for the sandboxed client to exit.
let task = Process()
let bundle = Bundle.main
let runtime = bundle.bundleURL.appendingPathComponent("Contents/Resources/Runtime")
task.executableURL = URL(fileURLWithPath: "/bin/sh")
task.arguments = [runtime.appendingPathComponent("espa2").path, "mac"]
task.currentDirectoryURL = runtime
task.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory()]
func failure(_ status: Int32 = 1) -> Never {
    let alert = NSAlert()
    alert.messageText = "ESPA 2"
    if status == 78 {
        alert.informativeText = """
        客户端未连接到本机服务。请检查 macOS 的应用容器授权，核实应用来源后从最外层 ESPA 2.app 重新打开。现有数据已保留。
        The client did not connect. Check macOS container access and reopen the outer ESPA 2.app.
        """
    } else {
        alert.informativeText = "启动失败。请退出其他 ESPA 2 实例，并检查本机服务和应用完整性。\nCheck the local services and app integrity, and close any other ESPA 2 instance."
    }
    alert.runModal()
    exit(1)
}
let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signal(SIGTERM, SIG_IGN)
signalSource.setEventHandler { if task.isRunning { task.terminate() } }
signalSource.resume()
do { try task.run() } catch { failure() }
task.waitUntilExit()
if task.terminationStatus != 0 { failure(task.terminationStatus) }
