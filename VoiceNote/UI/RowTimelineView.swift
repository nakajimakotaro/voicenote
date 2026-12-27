import Domain
import SwiftUI

/// 1行に描くブロックの一部
struct BlockPiece: Hashable {
    let piece: RowPiece
    let item: BlockItem
}

extension BlockStatus {
    var label: String {
        switch self {
        case .candidate: "候補"
        case .selected: "採用"
        case .excluded: "除外"
        }
    }

    var color: Color {
        switch self {
        case .candidate: .blue
        case .selected: .green
        case .excluded: .gray
        }
    }
}

/// 折り返しタイムラインの1行。波形、発話区間、ブロックの帯を重ねて描く。
/// タップでその位置を知らせ、再生位置のバーと選択中のブロックの端はドラッグで動かせる
struct RowTimelineView: View {
    static let height: CGFloat = 52
    static let rowSpacing: CGFloat = 6
    static let playheadSpace = "overviewRows"

    let row: Int
    let rowMs: Int
    let totalMs: Int
    /// この行のピーク（1秒1点）
    let peaks: [UInt8]
    let regions: [RowPiece]
    let blocks: [BlockPiece]
    let removed: [RowPiece]
    let selectedId: UUID?
    let player: PlayerModel
    var onTap: (Int) -> Void
    /// 端のドラッグ。最後の引数は指を離したときtrue
    var onDragEdge: ((UUID, BlockEdge, Int, Bool) -> Void)?

    private var rowStartMs: Int { row * rowMs }

    var body: some View {
        HStack(spacing: 6) {
            Text(Format.duration(ms: rowStartMs))
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .trailing)
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    canvas
                        .contentShape(Rectangle())
                        .onTapGesture { location in onTap(ms(atX: location.x, width: geo.size.width)) }
                    handles(width: geo.size.width)
                    RowPlayhead(
                        player: player,
                        rowStartMs: rowStartMs,
                        rowMs: rowMs,
                        totalMs: totalMs,
                        rowFrame: geo.frame(in: .named(Self.playheadSpace))
                    )
                }
                .coordinateSpace(.named(spaceName))
            }
            .frame(height: Self.height)
        }
    }

    private var spaceName: String { "row-\(row)" }

    private func ms(atX x: CGFloat, width: CGFloat) -> Int {
        let ratio = min(max(0, x / max(1, width)), 1)
        return min(totalMs, rowStartMs + Int(ratio * CGFloat(rowMs)))
    }

    private var canvas: some View {
        let rowStartMs = rowStartMs, rowMs = rowMs, totalMs = totalMs
        let peaks = peaks, regions = regions, blocks = blocks, removed = removed, selectedId = selectedId
        return Canvas { ctx, size in
            let w = size.width, h = size.height
            func x(_ ms: Int) -> CGFloat { CGFloat(ms - rowStartMs) / CGFloat(rowMs) * w }
            let usedWidth = min(w, x(totalMs))
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: 0, width: usedWidth, height: h), cornerRadius: 4),
                     with: .color(Color(.secondarySystemFill)))

            for bp in blocks {
                let rect = CGRect(x: x(bp.piece.startMs), y: 0, width: max(1, x(bp.piece.endMs) - x(bp.piece.startMs)), height: h)
                ctx.fill(Path(rect), with: .color(bp.item.status.color.opacity(0.28)))
            }

            for piece in removed {
                let rect = CGRect(x: x(piece.startMs), y: 0, width: max(1, x(piece.endMs) - x(piece.startMs)), height: h)
                ctx.fill(Path(rect), with: .color(.gray.opacity(0.24)))
                var hatch = Path()
                var lineX = rect.minX - h
                while lineX < rect.maxX {
                    hatch.move(to: CGPoint(x: lineX, y: h))
                    hatch.addLine(to: CGPoint(x: lineX + h, y: 0))
                    lineX += 6
                }
                ctx.drawLayer { layer in
                    layer.clip(to: Path(rect))
                    layer.stroke(hatch, with: .color(.gray.opacity(0.55)), lineWidth: 1)
                }
            }

            // 波形。1ピクセルの列に入るピークの最大値を描く
            let waveHeight = h - 8
            let mid = waveHeight / 2 + 1
            let perRow = Double(rowMs) / 1000
            var wave = Path()
            if !peaks.isEmpty {
                for col in 0 ..< Int(usedWidth.rounded(.up)) {
                    let lo = Int(Double(col) / Double(w) * perRow)
                    let hi = min(peaks.count, max(lo + 1, Int(Double(col + 1) / Double(w) * perRow)))
                    guard lo < hi else { break }
                    let peak = peaks[lo ..< hi].max() ?? 0
                    let amp = CGFloat(peak) / 255 * waveHeight / 2
                    wave.addRect(CGRect(x: CGFloat(col), y: mid - amp, width: 1, height: max(0.5, amp * 2)))
                }
            }
            ctx.fill(wave, with: .color(.primary.opacity(0.55)))

            // 発話区間は下端の細い帯
            var speech = Path()
            for p in regions {
                speech.addRect(CGRect(x: x(p.startMs), y: h - 4, width: max(1, x(p.endMs) - x(p.startMs)), height: 3))
            }
            ctx.fill(speech, with: .color(.orange))

            for bp in blocks where bp.item.id == selectedId {
                let rect = CGRect(x: x(bp.piece.startMs), y: 1, width: max(1, x(bp.piece.endMs) - x(bp.piece.startMs)), height: h - 2)
                ctx.stroke(Path(rect), with: .color(.accentColor), lineWidth: 2)
            }
        }
    }

    /// 選択中のブロックの端。行の中でだけ動かせる
    @ViewBuilder
    private func handles(width: CGFloat) -> some View {
        if let onDragEdge {
            // 範囲はドラッグ中に変わるので、IDにはブロックのidを使う（変わるとジェスチャーが途切れる）
            ForEach(blocks.filter { $0.item.id == selectedId && !$0.item.locked }, id: \.item.id) { bp in
                if bp.piece.containsStart {
                    handle(bp.item.id, .start, at: bp.piece.startMs, width: width, onDrag: onDragEdge)
                }
                if bp.piece.containsEnd {
                    handle(bp.item.id, .end, at: bp.piece.endMs, width: width, onDrag: onDragEdge)
                }
            }
        }
    }

    private func handle(_ id: UUID, _ edge: BlockEdge, at ms: Int, width: CGFloat,
                        onDrag: @escaping (UUID, BlockEdge, Int, Bool) -> Void) -> some View {
        let x = CGFloat(ms - rowStartMs) / CGFloat(rowMs) * width
        return Capsule()
            .fill(Color.accentColor)
            .frame(width: 6, height: Self.height - 8)
            .frame(width: 30, height: Self.height)
            .contentShape(Rectangle())
            .position(x: x, y: Self.height / 2)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(spaceName))
                    .onChanged { onDrag(id, edge, self.ms(atX: $0.location.x, width: width), false) }
                    .onEnded { onDrag(id, edge, self.ms(atX: $0.location.x, width: width), true) }
            )
            .accessibilityLabel(edge == .start ? "ブロックの開始" : "ブロックの終了")
    }
}

/// 再生位置の線。位置だけを読むので、再生中に描き直されるのはこのビューだけ。
/// 行の中で左右にドラッグして再生位置を動かせる
private struct RowPlayhead: View {
    let player: PlayerModel
    let rowStartMs: Int
    let rowMs: Int
    let totalMs: Int
    let rowFrame: CGRect
    private var width: CGFloat { rowFrame.width }

    @GestureState private var dragging = false

    var body: some View {
        let ms = player.positionMs
        let end = min(totalMs, rowStartMs + rowMs)
        let inRow = ms >= rowStartMs && (ms < end || (ms == totalMs && end == totalMs))
        let visible = (player.isPlaying || player.hasPosition || ms > 0) && inRow
        ZStack(alignment: .topLeading) {
            if visible || dragging {
                let x = min(max(0, CGFloat(ms - rowStartMs) / CGFloat(rowMs) * width), width)
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(.red)
                        .frame(width: dragging ? 3 : 2, height: RowTimelineView.height)
                    Circle()
                        .fill(.red)
                        .frame(width: dragging ? 10 : 8, height: dragging ? 10 : 8)
                }
                .frame(width: 32, height: 18, alignment: .top)
                .clipped()
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(RowTimelineView.playheadSpace))
                        .updating($dragging) { _, state, _ in state = true }
                        .onChanged { player.scrub(to: position(at: $0.location), ended: false) }
                        .onEnded { player.scrub(to: position(at: $0.location), ended: true) }
                )
                .position(x: x, y: 9)
                .overlay(alignment: .topLeading) {
                    Rectangle().fill(.red).frame(width: 2, height: RowTimelineView.height)
                        .offset(x: x - 1).allowsHitTesting(false)
                }
                .accessibilityLabel("再生位置")
            }
        }
        .onChange(of: dragging) { was, now in
            if was, !now { player.cancelScrub() }
        }
    }

    private func position(at location: CGPoint) -> Int {
        let stride = RowTimelineView.height + RowTimelineView.rowSpacing
        let offset = Int(floor((location.y - rowFrame.minY) / stride))
        let lastRow = max(0, totalMs - 1) / rowMs
        let targetRow = min(lastRow, max(0, rowStartMs / rowMs + offset))
        let fraction = min(1, max(0, (location.x - rowFrame.minX) / max(1, width)))
        return min(totalMs, targetRow * rowMs + Int(fraction * CGFloat(rowMs)))
    }
}
