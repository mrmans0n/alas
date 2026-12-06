import Foundation

/// A project's worktrees rolled up for its header: how many there are and
/// how many of them are working, waiting on you or watched by a shepherd.
/// Each counts worktrees, so the terms never add up past the first.
public struct RemoteProjectGlance: Equatable, Sendable {
    public var worktrees: Int
    /// Running, and not waiting on you.
    public var working: Int
    public var needsYou: Int
    /// Watched by a pull request (or stack) shepherd.
    public var inReview: Int

    public init(worktrees: Int, working: Int, needsYou: Int, inReview: Int) {
        self.worktrees = worktrees
        self.working = working
        self.needsYou = needsYou
        self.inReview = inReview
    }

    public init(_ entries: some Collection<RemoteWorktreeEntry>) {
        // A session waiting on you, or a shepherd that is: what the row itself calls out.
        func needsYou(_ entry: RemoteWorktreeEntry) -> Bool {
            entry.needsAttention || entry.summary?.glance?.shepherd?.isLoud == true
        }
        self.init(worktrees: entries.count,
                  working: entries.count { $0.isRunning && !needsYou($0) },
                  needsYou: entries.count(where: needsYou),
                  inReview: entries.count { $0.summary?.glance?.shepherd != nil })
    }

    /// Nothing running, waiting or in review.
    public var isIdle: Bool { working == 0 && needsYou == 0 && inReview == 0 }
}

/// The colour a project's header wash takes from its icon image.
public enum RemoteProjectIconPalette {
    public struct RGB: Equatable, Sendable {
        public var red: Double
        public var green: Double
        public var blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }
    }

    private static let hueBins = 12

    /// The image's dominant colour: the average of the hue band its vivid
    /// pixels weigh most in. `rgba` is 8-bit RGBA, premultiplied. Nil when
    /// no pixel is vivid enough, such as a grey glyph on white, so the
    /// caller falls back to the icon's own colour instead of washing grey.
    public static func dominant(rgba: [UInt8]) -> RGB? {
        var weight = [Double](repeating: 0, count: hueBins)
        var sums = [(r: Double, g: Double, b: Double)](repeating: (0, 0, 0), count: hueBins)
        var index = 0
        while index + 3 < rgba.count {
            defer { index += 4 }
            let alpha = Double(rgba[index + 3]) / 255
            guard alpha > 0.5 else { continue }
            let r = Double(rgba[index]) / 255 / alpha
            let g = Double(rgba[index + 1]) / 255 / alpha
            let b = Double(rgba[index + 2]) / 255 / alpha
            let maxC = max(r, g, b), minC = min(r, g, b)
            let chroma = maxC - minC
            // Near-black, near-white and greys say nothing about the brand.
            guard chroma > 0.15, maxC > 0.2, minC < 0.92 else { continue }
            let hue: Double = if maxC == r {
                ((g - b) / chroma).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                (b - r) / chroma + 2
            } else {
                (r - g) / chroma + 4
            }
            let bin = (Int(((hue < 0 ? hue + 6 : hue) / 6 * Double(hueBins)).rounded(.down)) % hueBins + hueBins) % hueBins
            let w = chroma * alpha
            weight[bin] += w
            sums[bin].r += r * w
            sums[bin].g += g * w
            sums[bin].b += b * w
        }
        guard let best = weight.indices.max(by: { weight[$0] < weight[$1] }), weight[best] > 0 else { return nil }
        let w = weight[best]
        return RGB(red: min(1, sums[best].r / w), green: min(1, sums[best].g / w), blue: min(1, sums[best].b / w))
    }
}
