import AppKit
import Foundation

struct QuickCommand: Codable, Equatable {
    var id: String
    var group: String
    var name: String
    var command: String
    var requiresSudo: Bool
}

final class QuickCommandStore {
    private let file: URL
    private(set) var items: [QuickCommand] = []
    var onChange: (() -> Void)?

    init() {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ez-clipboard", isDirectory: true)
        file = directory.appendingPathComponent("commands.json")
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([QuickCommand].self, from: data)
        else { return }
        items = saved.filter {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func add(group: String, name: String, command: String, requiresSudo: Bool) -> QuickCommand {
        let item = QuickCommand(
            id: UUID().uuidString.lowercased(),
            group: group.trimmingCharacters(in: .whitespacesAndNewlines),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            command: command,
            requiresSudo: requiresSudo
        )
        items.append(item)
        persist()
        return item
    }

    func update(_ item: QuickCommand) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index] = item
        persist()
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        let directory = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: [.atomic])
        onChange?()
    }
}

private final class SudoCredential {
    static let shared = SudoCredential()
    private var password: String?

    /// 第一次需要 sudo 时弹一次密码框，之后本次运行内的命令直接复用。
    func ensure(completion: @escaping (String?) -> Void) {
        if let password {
            completion(password)
            return
        }
        let alert = NSAlert()
        alert.messageText = "输入 sudo 密码"
        alert.informativeText = "本次运行只输入一次，后续 sudo 命令自动复用。"
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else {
            completion(nil)
            return
        }
        let value = field.stringValue
        guard !value.isEmpty else {
            completion(nil)
            return
        }
        password = value
        completion(value)
    }

    func clear() {
        password = nil
    }
}

enum QuickCommandRunner {
    static func run(_ item: QuickCommand) {
        guard item.requiresSudo else {
            execute(item, sudoPassword: nil)
            return
        }
        SudoCredential.shared.ensure { password in
            guard let password else { return }
            execute(item, sudoPassword: password)
        }
    }

    private static func execute(_ item: QuickCommand, sudoPassword: String?) {
        let process = Process()
        let errorPipe = Pipe()
        var inputPipe: Pipe?
        if sudoPassword != nil {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-S", "-p", "", "/bin/zsh", "-c", item.command]
            let input = Pipe()
            inputPipe = input
            process.standardInput = input
        } else {
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", item.command]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.terminationHandler = { finished in
            guard finished.terminationStatus != 0 else { return }
            let data = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let message = output.isEmpty ? "退出码 \(finished.terminationStatus)" : output
            if message.localizedCaseInsensitiveContains("try again") {
                SudoCredential.shared.clear()
            }
            guard !isCancellation(message) else { return }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "命令执行失败"
                alert.informativeText = "\(item.name)：\(message)"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        }
        do {
            try process.run()
            if let sudoPassword, let inputPipe {
                inputPipe.fileHandleForWriting.write(Data((sudoPassword + "\n").utf8))
                try? inputPipe.fileHandleForWriting.close()
            }
        } catch {
            DispatchQueue.main.async { presentError("\(item.name)：\(error.localizedDescription)") }
        }
    }

    private static func isCancellation(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("canceled")
            || message.localizedCaseInsensitiveContains("cancelled")
            || message.contains("取消")
    }

    private static func presentError(_ detail: String) {
        let alert = NSAlert()
        alert.messageText = "命令无法启动"
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

final class CommandManagerWindowController: NSWindowController {
    private let store: QuickCommandStore

    init(store: QuickCommandStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "快捷命令管理"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = CommandManagerView(store: store)
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        guard let window else { return }
        NSApplication.shared.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

private final class CommandManagerView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum Layout {
        static let width: CGFloat = 592
        static let rowHeight: CGFloat = 24
    }

    private let store: QuickCommandStore
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let groupField = NSTextField()
    private let nameField = NSTextField()
    private let commandField = NSTextField()
    private let sudoButton = NSButton(
        checkboxWithTitle: "需要 sudo 权限", target: nil, action: nil
    )
    private var selectedId: String?

    init(store: QuickCommandStore) {
        self.store = store
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 460))

        let title = NSTextField(labelWithString: "快捷命令")
        title.font = .boldSystemFont(ofSize: 20)
        title.frame = NSRect(x: 24, y: 414, width: 300, height: 26)
        addSubview(title)

        let hint = NSTextField(
            labelWithString: "分组用 / 表示多级子菜单，可留空。sudo 密码本次运行只输入一次。"
        )
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.frame = NSRect(x: 24, y: 394, width: Layout.width, height: 18)
        addSubview(hint)

        for (identifier, title, width) in [
            ("group", "分组", CGFloat(100)),
            ("name", "名称", CGFloat(150)),
            ("command", "命令", CGFloat(286)),
            ("sudo", "sudo", CGFloat(56))
        ] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier))
            column.title = title
            column.width = width
            tableView.addTableColumn(column)
        }
        tableView.rowHeight = Layout.rowHeight
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(saveCommand)
        scrollView.frame = NSRect(x: 24, y: 170, width: Layout.width, height: 210)
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        addSubview(scrollView)

        for (label, x) in [("分组", 24), ("名称", 164), ("命令", 314)] {
            let fieldLabel = NSTextField(labelWithString: label)
            fieldLabel.font = .systemFont(ofSize: 11)
            fieldLabel.textColor = .secondaryLabelColor
            fieldLabel.frame = NSRect(x: x, y: 148, width: 100, height: 16)
            addSubview(fieldLabel)
        }
        groupField.placeholderString = "可留空"
        groupField.frame = NSRect(x: 24, y: 122, width: 130, height: 26)
        addSubview(groupField)
        nameField.placeholderString = "菜单显示名称"
        nameField.frame = NSRect(x: 164, y: 122, width: 140, height: 26)
        addSubview(nameField)
        commandField.placeholderString = "要执行的 zsh 命令"
        commandField.frame = NSRect(x: 314, y: 122, width: 302, height: 26)
        addSubview(commandField)

        sudoButton.frame = NSRect(x: 24, y: 82, width: 220, height: 28)
        addSubview(sudoButton)

        let addButton = NSButton(
            title: "添加", target: self, action: #selector(addCommand)
        )
        addButton.bezelStyle = .rounded
        addButton.frame = NSRect(x: 258, y: 80, width: 90, height: 30)
        addSubview(addButton)

        let saveButton = NSButton(
            title: "保存修改", target: self, action: #selector(saveCommand)
        )
        saveButton.bezelStyle = .rounded
        saveButton.frame = NSRect(x: 356, y: 80, width: 100, height: 30)
        addSubview(saveButton)

        let deleteButton = NSButton(
            title: "删除", target: self, action: #selector(deleteCommand)
        )
        deleteButton.bezelStyle = .rounded
        deleteButton.frame = NSRect(x: 464, y: 80, width: 76, height: 30)
        addSubview(deleteButton)

        let doneButton = NSButton(
            title: "完成", target: self, action: #selector(closeWindow)
        )
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        doneButton.frame = NSRect(x: 530, y: 20, width: 86, height: 32)
        addSubview(doneButton)

        reload(selecting: nil)
    }

    required init?(coder: NSCoder) { nil }

    func numberOfRows(in tableView: NSTableView) -> Int { store.items.count }

    func tableView(
        _ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int
    ) -> Any? {
        guard store.items.indices.contains(row) else { return nil }
        let item = store.items[row]
        switch tableColumn?.identifier.rawValue {
        case "group": return item.group.isEmpty ? "（无分组）" : item.group
        case "name": return item.name
        case "command": return item.command.replacingOccurrences(of: "\n", with: " ")
        case "sudo": return item.requiresSudo ? "是" : "否"
        default: return nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard tableView.selectedRow >= 0,
              store.items.indices.contains(tableView.selectedRow) else {
            selectedId = nil
            clearFields()
            return
        }
        let item = store.items[tableView.selectedRow]
        selectedId = item.id
        groupField.stringValue = item.group
        nameField.stringValue = item.name
        commandField.stringValue = item.command
        sudoButton.state = item.requiresSudo ? .on : .off
    }

    @objc private func addCommand() {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = commandField.stringValue
        guard !name.isEmpty, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presentMessage("名称和命令都不能为空")
            return
        }
        let item = store.add(
            group: groupField.stringValue,
            name: name,
            command: command,
            requiresSudo: sudoButton.state == .on
        )
        clearFields()
        reload(selecting: item.id)
    }

    @objc private func saveCommand() {
        guard let id = selectedId,
              var item = store.items.first(where: { $0.id == id }) else {
            presentMessage("请先在表格中选择一条命令")
            return
        }
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = commandField.stringValue
        guard !name.isEmpty, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presentMessage("名称和命令都不能为空")
            return
        }
        item.group = groupField.stringValue
        item.name = name
        item.command = command
        item.requiresSudo = sudoButton.state == .on
        store.update(item)
        reload(selecting: id)
    }

    @objc private func deleteCommand() {
        guard let id = selectedId else {
            presentMessage("请先在表格中选择一条命令")
            return
        }
        let alert = NSAlert()
        alert.messageText = "删除这条命令？"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.remove(id: id)
        selectedId = nil
        clearFields()
        reload(selecting: nil)
    }

    @objc private func closeWindow() {
        window?.close()
    }

    private func reload(selecting id: String?) {
        tableView.reloadData()
        let height = max(
            CGFloat(store.items.count) * Layout.rowHeight,
            scrollView.contentSize.height
        )
        tableView.frame = NSRect(x: 0, y: 0, width: Layout.width, height: height)
        if let id, let row = store.items.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
            selectedId = nil
            clearFields()
        }
    }

    private func clearFields() {
        groupField.stringValue = ""
        nameField.stringValue = ""
        commandField.stringValue = ""
        sudoButton.state = .off
    }

    private func presentMessage(_ text: String) {
        NSSound.beep()
        let alert = NSAlert()
        alert.messageText = text
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
