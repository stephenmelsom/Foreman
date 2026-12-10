import Testing
@testable import Foreman

@Suite struct ProjectColorTests {
    @Test func sequentialProjectsGetDistinctColours() {
        let count = Theme.projectPalette.count
        let indices = (1...Int64(count)).map(Theme.projectPaletteIndex)
        #expect(Set(indices).count == count)
        #expect(Set(Theme.projectPalette.map(\.description)).count == count)
    }

    @Test func colourIsStableAndWrapsAround() {
        let count = Int64(Theme.projectPalette.count)
        #expect(Theme.projectPaletteIndex(3) == Theme.projectPaletteIndex(3))
        #expect(Theme.projectPaletteIndex(3) == Theme.projectPaletteIndex(3 + count))
        #expect(Theme.color(forProject: 3) == Theme.color(forProject: 3 + count))
    }

    @Test func fallbackIdStaysInPalette() {
        for id: Int64 in [-1, -count, 0, .min, .max] {
            #expect(Theme.projectPalette.indices.contains(Theme.projectPaletteIndex(id)))
        }
    }

    private var count: Int64 { Int64(Theme.projectPalette.count) }
}
