import AppKit

@MainActor
enum FastShellBrand {
    static let icon: NSImage? = {
        // Read the packaged artwork directly; the running app's system icon can still be the placeholder.
        let bundle = Bundle.main
        let file = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String ?? "AppIcon"
        let name = file.hasSuffix(".icns") ? String(file.dropLast(5)) : file
        return bundle.url(forResource: name, withExtension: "icns").flatMap { NSImage(contentsOf: $0) }
    }()

    static func showAbout() {
        let github = "https://github.com/LYX9527"
        let email = "fp4u5h7k@gmail.com"
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        centered.lineSpacing = 3
        let credits = NSMutableAttributedString(string: WorkbenchLocalization.string("一个不止 Shell 的 Shell 工具\n\n"), attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
        ])
        credits.append(aboutLink(github, destination: github, iconName: "AboutGitHub"))
        credits.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        credits.append(aboutLink(email, destination: "mailto:\(email)", iconName: "AboutMail"))
        credits.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: credits.length))
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.credits: credits]
        if let icon { options[.applicationIcon] = icon }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    private static func aboutLink(_ title: String, destination: String, iconName: String) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 11)
        let line = NSMutableAttributedString()
        if let icon = NSImage(named: iconName) {
            let attachment = NSTextAttachment()
            attachment.image = icon
            attachment.bounds = CGRect(x: 0, y: -2, width: 13, height: 13)
            line.append(NSAttributedString(attachment: attachment))
            line.append(NSAttributedString(string: "\u{00a0}\u{00a0}"))
        }
        line.append(NSAttributedString(string: title))
        let range = NSRange(location: 0, length: line.length)
        line.addAttribute(.font, value: font, range: range)
        if let url = URL(string: destination) { line.addAttribute(.link, value: url, range: range) }
        return line
    }
}
