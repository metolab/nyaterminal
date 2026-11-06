import Foundation

// A surface frame cut into what each pane's terminal shows, and patch rows written into a kept frame.

extension EndpointFrame {
    /// The cells of `rect` as a frame of their own: what one pane's terminal shows. The cursor comes along only if it
    /// is inside, moved to the rect's origin; hyperlinks are kept.
    ///
    /// herdr's client never cuts a frame, so this is ours. A wide symbol cut by either edge of `rect` becomes a space in
    /// its style in the cells that are inside: drawn whole it would spill out of the pane or start outside it. Cells of
    /// `rect` past the frame's edge are blank. The frame's Kitty graphics are placed on the whole surface and stay
    /// behind.
    func cropped(to rect: EndpointRect) -> EndpointFrame {
        let frame = withCompleteCells()
        let (cropWidth, cropHeight) = (Int(rect.width), Int(rect.height))
        var cells = [EndpointCell](repeating: .blank, count: cropWidth * cropHeight)
        for row in 0..<min(cropHeight, max(Int(frame.height) - Int(rect.y), 0)) {
            frame.copyRow(Int(rect.y) + row, from: Int(rect.x), count: cropWidth, into: &cells, at: row * cropWidth)
        }
        let inside = cursor.map { $0.x >= rect.x && $0.y >= rect.y && Int($0.x) < Int(rect.x) + cropWidth
            && Int($0.y) < Int(rect.y) + cropHeight } ?? false
        let moved = inside ? cursor.map {
            EndpointCursor(x: $0.x - rect.x, y: $0.y - rect.y, visible: $0.visible, shape: $0.shape)
        } : nil
        return EndpointFrame(cells: cells, width: rect.width, height: rect.height, cursor: moved,
                             hyperlinks: hyperlinks, graphics: Data())
    }

    /// One row's cells from `start`, walking it from the left edge the way herdr's `write_all_cells` does so a wide
    /// symbol is known by the cells it covers.
    private func copyRow(_ line: Int, from start: Int, count: Int, into cells: inout [EndpointCell], at offset: Int) {
        let end = min(start + count, Int(width))
        var covered = 0
        var owner = 0
        for column in 0..<end {
            var cell = self.cells[line * Int(width) + column]
            let coveredHere = covered > 0
            var cellWidth = 1
            if coveredHere {
                covered -= 1
            } else if !cell.skip {
                cellWidth = EndpointCellWidth.of(cell.symbol)
                covered = max(cellWidth - 1, 0)
                owner = column
            }
            guard column >= start else { continue }
            if (coveredHere && owner < start) || column + cellWidth > start + count {
                cell.symbol = " "
            }
            cells[offset + column - start] = cell
        }
    }

    /// `rows` written over the cells they cover; the cursor replaced by `cursor`. False, with nothing changed, for a
    /// row herdr's client refuses (`apply_pane_surface_patch` and `row_fits_frame` in `src/client/shell/
    /// surface_patch.rs`): empty, or past the frame's edge. The caller then asks for a whole surface. Overlapping rows
    /// are written in order, as there. Whether each row lies in a pane it names is the caller's to check.
    mutating func apply(_ rows: [EndpointPatchRow], cursor: EndpointCursor?) -> Bool {
        let fits = rows.allSatisfy { row in
            !row.cells.isEmpty && Int(row.y) < Int(height)
                && Int(row.x) + min(row.cells.count, Int(UInt16.max)) <= Int(width)
        }
        guard fits else { return false }
        self = withCompleteCells()
        for row in rows {
            let start = Int(row.y) * Int(width) + Int(row.x)
            cells.replaceSubrange(start..<start + row.cells.count, with: row.cells)
        }
        self.cursor = cursor
        return true
    }

    /// Exactly `width` × `height` cells, blank where some are missing. herdr indexes cells unchecked; a frame short of
    /// cells from a peer is drawn blank there instead.
    func withCompleteCells() -> EndpointFrame {
        let count = Int(width) * Int(height)
        if cells.count == count { return self }
        var frame = self
        if cells.count > count {
            frame.cells.removeLast(cells.count - count)
        } else {
            frame.cells.append(contentsOf: repeatElement(.blank, count: count - cells.count))
        }
        return frame
    }
}
