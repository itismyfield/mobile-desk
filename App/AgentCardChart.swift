import Charts
import SwiftUI

struct AgentCardChart: View {
    let node: CardValue
    @Environment(\.colorScheme) private var scheme
    @State private var selected: Double?
    @State private var table = false
    @State private var width: CGFloat = 0
    @State private var angle: Double?
    private var kind: String { node["kind"].text }
    private var unit: String { node["unit"].text }
    private var series: [CardValue] { node["series"].items }
    private var labels: [String] { node["labels"].items.map(\.text) }
    private var positions: [Double] { node["x"].items.compactMap { Double($0.text) } }

    private struct Point: Identifiable {
        let id: String
        let series: String
        let segment: String
        let label: String
        let x: Double
        let y: Double
    }

    private func label(_ i: Int) -> String {
        if labels.indices.contains(i) { return labels[i] }
        return positions.indices.contains(i) ? positions[i].formatted() : String(i + 1)
    }

    private var points: [Point] {
        var result = [Point]()
        for (index, line) in series.enumerated() {
            var segment = 0
            for (i, value) in line["values"].items.enumerated() {
                guard let y = Double(value.text) else { segment += 1; continue }
                let name = kind == "pie" ? label(i) : line["name"].text
                result.append(Point(id: "\(index).\(i)", series: name, segment: "\(index).\(segment)", label: label(i),
                                    x: positions.indices.contains(i) ? positions[i] : Double(i), y: y))
            }
        }
        return result
    }

    private func highlighted(_ data: [Point]) -> [Point] {
        if kind == "pie", let angle {
            var total = 0.0
            for p in data { total += p.y; if total >= angle { return [p] } }
        } else if let selected, let nearest = data.min(by: { abs($0.x - selected) < abs($1.x - selected) }) {
            return data.filter { $0.x == nearest.x }
        }
        return []
    }

    @ChartContentBuilder private func mark(_ p: Point) -> some ChartContent {
        let x = PlottableValue.value("X", p.x)
        let y = PlottableValue.value("Y", p.y)
        let group = PlottableValue.value("Series", p.series)
        switch kind {
        case "pie": SectorMark(angle: y, angularInset: 1).foregroundStyle(by: group)
        case "bar": BarMark(x: x, y: y).position(by: group).foregroundStyle(by: group)
        case "stackedBar": BarMark(x: x, y: y).foregroundStyle(by: group)
        default:
            if kind == "area" {
                AreaMark(x: x, y: y, series: .value("Segment", p.segment), stacking: .unstacked).foregroundStyle(by: group).opacity(0.16)
            }
            if kind != "scatter" {
                LineMark(x: x, y: y, series: .value("Segment", p.segment)).foregroundStyle(by: group)
            }
            PointMark(x: x, y: y).foregroundStyle(by: group).symbol(by: group).symbolSize(52)
        }
    }

    private func ticks(_ count: Int) -> [Double] {
        guard count > 1 else { return [0] }
        let font = UIFont.preferredFont(forTextStyle: .caption1)
        let widest = (0..<count).map { (label($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let slots = min(count, max(2, Int((width - 40) / (widest + 10))))
        return (0..<slots).map { (Double($0 * (count - 1)) / Double(slots - 1)).rounded() }
    }

    var body: some View {
        let data = points
        let active = highlighted(data)
        let colors = scheme == .dark ? [0x338ced, 0xe76624, 0x00a888, 0xd28e05, 0xe24d8b, 0x0aac23, 0x9887ef, 0xeb6263] : [0x257de0, 0xf47230, 0x00b894, 0xf2a600, 0xee7fac, 0x008a17, 0x6a4ce2, 0xec4647]
        let count = series.first?["values"].items.count ?? 0
        VStack(alignment: .leading, spacing: 8) {
            if let title = node.fields["title"] { Text(verbatim: title.text).font(CardFont.title).accessibilityAddTraits(.isHeader) }
            if series.count == 1 { Text(verbatim: series[0]["name"].text + (unit.isEmpty ? "" : " · " + unit)).font(CardFont.note).foregroundStyle(.secondaryText) }
            Chart {
                ForEach(data) { p in
                    mark(p).accessibilityLabel(Text(verbatim: p.label + ", " + p.series)).accessibilityValue(Text(verbatim: p.y.formatted() + unit))
                }
                if let p = active.first, kind != "pie" { RuleMark(x: .value("X", p.x)).foregroundStyle(.secondaryText) }
            }
            .chartForegroundStyleScale(range: colors.map(Color.init(cardRGB:)))
            .chartXAxis {
                if positions.isEmpty && kind != "pie" {
                    AxisMarks(values: ticks(count)) { tick in
                        if let x = tick.as(Double.self) { AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled) { Text(verbatim: label(Int(x))) } }
                    }
                } else if kind != "pie" { AxisMarks() }
            }
            .chartXScale(range: .plotDimension(startPadding: kind == "bar" || kind == "stackedBar" ? 24 : 14, endPadding: kind == "bar" || kind == "stackedBar" ? 24 : 14))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .chartXAxisLabel { if let x = node.fields["xLabel"] { Text(verbatim: x.text) } }
            .chartYAxisLabel { if let y = node.fields["yLabel"] { Text(verbatim: y.text) } }
            .chartLegend(series.count > 1 || kind == "pie" ? .visible : .hidden)
            .chartXSelection(value: $selected).chartAngleSelection(value: $angle)
            .frame(height: 206)
            ForEach(active) { p in
                Text(verbatim: "\(p.label) · \(kind == "pie" ? "" : p.series + " ")\(p.y.formatted()) \(unit)").monospacedDigit()
            }
            DisclosureGroup(isExpanded: $table) {
                AgentCardTable(headers: [node["xLabel"].text] + series.map { $0["name"].text }, rows: (0..<count).map { i in
                    [label(i)] + series.map { line in
                        let values = line["values"].items
                        return values.indices.contains(i) && values[i] != .null ? values[i].text : "–"
                    }
                })
            } label: { Text("card.data") }
            .padding(.top, -6)
        }
        #if DEBUG && CARD_GALLERY
        .onAppear {
            if GalleryMode.current == "value" { selected = 6 }
            if GalleryMode.current == "table" { table = true }
        }
        #endif
    }
}
