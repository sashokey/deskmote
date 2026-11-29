import AppKit

@MainActor
final class AppKitDashboard: NSView {
    private let charge = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let sampleDate = NSTextField(labelWithString: "")
    private let symbol = NSImageView()
    private let estimates = NSBox()
    private let estimateFields = [Estimate(), Estimate()]
    private let session = DetailCard(title: "Current Session")
    private let forecast = DetailCard(title: "Forecast")

    override var isFlipped: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        let descriptor = NSFont.systemFont(ofSize: 40, weight: .semibold).fontDescriptor
        charge.font = NSFont(descriptor: descriptor.withDesign(.rounded) ?? descriptor, size: 40)
        status.font = .systemFont(ofSize: 14, weight: .medium)
        sampleDate.font = .systemFont(ofSize: 12)
        sampleDate.textColor = .secondaryLabelColor
        symbol.contentTintColor = .controlAccentColor
        symbol.imageScaling = .scaleProportionallyUpOrDown
        Self.configureCard(estimates)
        estimateFields.forEach { estimates.addSubview($0.view) }
        for view in [symbol, charge, status, sampleDate, estimates, session.view, forecast.view] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }

    func update(model: DashboardModel) {
        charge.stringValue = model.percent
        status.stringValue = model.status
        sampleDate.stringValue = model.asOf ?? ""
        sampleDate.isHidden = model.asOf == nil
        symbol.image = NSImage(systemSymbolName: model.batterySymbol, accessibilityDescription: nil)
        for (field, model) in zip(estimateFields, model.estimates) { field.update(model) }
        session.update(model.session)
        forecast.update(model.forecast)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inside = bounds.insetBy(dx: 24, dy: 27)
        let gap: CGFloat = 20
        let heroHeight: CGFloat = 90
        let estimatesHeight: CGFloat = 112
        let detailsHeight = max(0, (inside.height - heroHeight - estimatesHeight - 3 * gap) / 2)

        symbol.frame = CGRect(x: inside.minX, y: inside.minY + 22, width: 56, height: 36)
        let headingLeft = inside.minX + 72
        let headingWidth = max(0, inside.width - 72)
        charge.frame = CGRect(x: headingLeft, y: inside.minY, width: headingWidth, height: 50)
        status.frame = CGRect(x: headingLeft, y: inside.minY + 50, width: headingWidth, height: 18)
        sampleDate.frame = CGRect(x: headingLeft, y: inside.minY + 70, width: headingWidth, height: 18)

        estimates.frame = CGRect(x: inside.minX, y: inside.minY + heroHeight + gap,
                                 width: inside.width, height: estimatesHeight)
        let estimateArea = estimates.bounds.insetBy(dx: 16, dy: 15)
        let columnSpacing: CGFloat = 16
        let columnWidth = max(0, (estimateArea.width - columnSpacing) / 2)
        for (index, field) in estimateFields.enumerated() {
            field.layout(in: CGRect(x: estimateArea.minX + CGFloat(index) * (columnWidth + columnSpacing),
                y: estimateArea.minY, width: columnWidth, height: estimateArea.height))
        }

        let sessionFrame = CGRect(x: inside.minX, y: estimates.frame.maxY + gap, width: inside.width, height: detailsHeight)
        session.layout(in: sessionFrame)
        forecast.layout(in: sessionFrame.offsetBy(dx: 0, dy: detailsHeight + gap))
    }

    private static func configureCard(_ card: NSBox) {
        card.boxType = .custom
        card.titlePosition = .noTitle
        card.borderWidth = 0
        card.cornerRadius = 12
        card.fillColor = .controlColor
        card.contentViewMargins = .zero
    }

    @MainActor
    private final class Estimate {
        let view = FlippedSection()
        private let label = NSTextField(labelWithString: "")
        private let value = NSTextField(labelWithString: "")
        private let caption = NSTextField(labelWithString: "")

        init() {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            value.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
            value.isSelectable = true
            caption.font = .systemFont(ofSize: 11)
            caption.textColor = .secondaryLabelColor
            for field in [label, value, caption] { view.addSubview(field) }
        }

        func update(_ model: DashboardField) {
            label.stringValue = model.label
            value.stringValue = model.value
            caption.stringValue = model.caption ?? ""
            caption.isHidden = model.caption == nil
        }

        func layout(in frame: CGRect) {
            view.frame = frame
            label.frame = CGRect(x: 0, y: 0, width: frame.width, height: 20)
            value.frame = CGRect(x: 0, y: 24, width: frame.width, height: 32)
            caption.frame = CGRect(x: 0, y: 60, width: frame.width, height: 18)
        }
    }

    @MainActor
    private final class DetailCard {
        let view = NSBox()
        private let section = FlippedSection()
        private let heading: NSTextField
        private let rows = (0..<4).map { _ in
            (label: NSTextField(labelWithString: ""), value: NSTextField(labelWithString: ""))
        }

        init(title: String) {
            heading = NSTextField(labelWithString: title)
            heading.font = .systemFont(ofSize: 14, weight: .semibold)
            AppKitDashboard.configureCard(view)
            view.contentView = section
            section.addSubview(heading)
            for row in rows {
                row.label.font = .systemFont(ofSize: 13)
                row.label.textColor = .secondaryLabelColor
                row.value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
                row.value.alignment = .right
                row.value.isSelectable = true
                section.addSubview(row.label)
                section.addSubview(row.value)
            }
        }

        func update(_ fields: [DashboardField]) {
            for (row, field) in zip(rows, fields) {
                row.label.stringValue = field.label
                row.value.stringValue = field.value
            }
        }

        func layout(in frame: CGRect) {
            view.frame = frame
            section.frame = view.bounds
            let inside = section.bounds.insetBy(dx: 16, dy: 15)
            let headingHeight: CGFloat = 24
            let rowHeight = max(0, (inside.height - headingHeight) / CGFloat(rows.count))
            let columnWidth = max(0, (inside.width - 12) / 2)
            heading.frame = CGRect(x: inside.minX, y: inside.minY, width: inside.width, height: headingHeight)
            for (index, row) in rows.enumerated() {
                let top = heading.frame.maxY + CGFloat(index) * rowHeight + 7
                let height = max(0, rowHeight - 14)
                row.label.frame = CGRect(x: inside.minX, y: top, width: columnWidth, height: height)
                row.value.frame = CGRect(x: inside.maxX - columnWidth, y: top, width: columnWidth, height: height)
            }
        }
    }
}

private final class FlippedSection: NSView {
    override var isFlipped: Bool { true }
}
