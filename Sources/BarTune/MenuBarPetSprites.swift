import CoreGraphics
import Foundation

/// Playable pixel-art companions that walk across the menu bar and jam to the beat.
enum MenuBarPetCharacter: String, CaseIterable, Identifiable, Sendable {
    case cat
    case dog
    case duck
    case frog
    case slime

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cat: return "Cat"
        case .dog: return "Dog"
        case .duck: return "Duck"
        case .frog: return "Frog"
        case .slime: return "Slime"
        }
    }
}

/// Animation poses shared by every menu bar pet character.
enum MenuBarPetPose: String, CaseIterable, Sendable {
    case sleep
    case walkA
    case walkB
    case beatLeft
    case beatRight
    case hype
    /// Eyes closed: blinks on a walk, grooms while chilling, and the first frame of waking up.
    case blink
    /// Low, stretched stride for sprints and pounces.
    case dash
    /// Limbs tucked or spread for leaps, flips, and notch crossings.
    case air
}

/// Code-baked 18x16 pixel-art sprite tables and RGBA CGImage renderer with adaptive Light/Dark outlines.
enum MenuBarPetSprites {
    struct RGBA: Equatable, Sendable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    struct Palette: Equatable, Sendable {
        let primary: RGBA
        let secondary: RGBA
        let accent: RGBA
    }

    static let pixelWidth = 18
    static let pixelHeight = 16

    static let lightOutline = RGBA(r: 24, g: 26, b: 34, a: 255)
    static let darkOutline = RGBA(r: 238, g: 242, b: 250, a: 255)
    static let eyeDark = RGBA(r: 20, g: 22, b: 30, a: 255)
    static let white = RGBA(r: 255, g: 255, b: 255, a: 255)
    static let blushPink = RGBA(r: 255, g: 122, b: 168, a: 255)
    static let hypeGold = RGBA(r: 255, g: 214, b: 68, a: 255)
    static let lightDust = RGBA(r: 128, g: 132, b: 142, a: 255)
    static let darkDust = RGBA(r: 200, g: 204, b: 214, a: 255)
    static let clear = RGBA(r: 0, g: 0, b: 0, a: 0)

    static func palette(for character: MenuBarPetCharacter) -> Palette {
        switch character {
        case .cat:
            return Palette(
                primary: RGBA(r: 255, g: 159, b: 67, a: 255),
                secondary: RGBA(r: 224, g: 118, b: 34, a: 255),
                accent: RGBA(r: 255, g: 244, b: 224, a: 255)
            )
        case .dog:
            return Palette(
                primary: RGBA(r: 234, g: 163, b: 72, a: 255),
                secondary: RGBA(r: 194, g: 118, b: 42, a: 255),
                accent: RGBA(r: 40, g: 205, b: 118, a: 255)
            )
        case .duck:
            return Palette(
                primary: RGBA(r: 255, g: 214, b: 59, a: 255),
                secondary: RGBA(r: 242, g: 158, b: 18, a: 255),
                accent: RGBA(r: 255, g: 107, b: 43, a: 255)
            )
        case .frog:
            return Palette(
                primary: RGBA(r: 76, g: 217, b: 100, a: 255),
                secondary: RGBA(r: 42, g: 163, b: 66, a: 255),
                accent: RGBA(r: 216, g: 248, b: 178, a: 255)
            )
        case .slime:
            return Palette(
                primary: RGBA(r: 56, g: 189, b: 248, a: 255),
                secondary: RGBA(r: 14, g: 132, b: 204, a: 255),
                accent: RGBA(r: 194, g: 238, b: 255, a: 255)
            )
        }
    }

    static func rgba(for symbol: UInt8, palette: Palette, isDarkAppearance: Bool) -> RGBA {
        switch symbol {
        case UInt8(ascii: "O"): return isDarkAppearance ? darkOutline : lightOutline
        case UInt8(ascii: "E"): return eyeDark
        case UInt8(ascii: "W"): return white
        case UInt8(ascii: "P"): return blushPink
        case UInt8(ascii: "S"): return hypeGold
        case UInt8(ascii: "D"): return isDarkAppearance ? darkDust : lightDust
        case UInt8(ascii: "1"): return palette.primary
        case UInt8(ascii: "2"): return palette.secondary
        case UInt8(ascii: "3"): return palette.accent
        default: return clear
        }
    }

    /// Renders an 18x16 RGBA CGImage directly from the character's static pixel grid.
    static func renderImage(
        character: MenuBarPetCharacter,
        pose: MenuBarPetPose,
        facingLeft: Bool = false,
        isDarkAppearance: Bool = true
    ) -> CGImage? {
        image(
            rows: grid(for: character, pose: pose),
            size: (pixelWidth, pixelHeight),
            facingLeft: facingLeft,
            palette: palette(for: character),
            isDarkAppearance: isDarkAppearance
        )
    }

    /// Renders a 6x6 particle icon, tinted with the character's palette where the icon uses it.
    static func renderParticleImage(
        kind: MenuBarPetParticleKind,
        character: MenuBarPetCharacter,
        isDarkAppearance: Bool = true
    ) -> CGImage? {
        image(
            rows: particleGrid(for: kind),
            size: (particlePixelSize, particlePixelSize),
            facingLeft: false,
            palette: palette(for: character),
            isDarkAppearance: isDarkAppearance
        )
    }

    private static func image(
        rows: [String],
        size: (width: Int, height: Int),
        facingLeft: Bool,
        palette colorPalette: Palette,
        isDarkAppearance: Bool
    ) -> CGImage? {
        let (width, height) = size
        var bytes = [UInt8](repeating: 0, count: width * height * 4)

        for y in 0..<min(height, rows.count) {
            let row = Array(rows[y].utf8)
            for x in 0..<min(width, row.count) {
                let sourceX = facingLeft ? (width - 1 - x) : x
                let pixel = rgba(for: row[sourceX], palette: colorPalette, isDarkAppearance: isDarkAppearance)
                let offset = (y * width + x) * 4
                bytes[offset] = pixel.r
                bytes[offset + 1] = pixel.g
                bytes[offset + 2] = pixel.b
                bytes[offset + 3] = pixel.a
            }
        }

        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    static let particlePixelSize = 6

    static func particleGrid(for kind: MenuBarPetParticleKind) -> [String] {
        switch kind {
        case .note:
            return [
                "..P...",
                "..PP..",
                "..P.P.",
                "..P...",
                "PPP...",
                "PP....",
            ]
        case .doubleNote:
            return [
                ".11111",
                ".1...1",
                ".1...1",
                "11..11",
                "11..11",
                "......",
            ]
        case .sparkle:
            return [
                "..S...",
                "..S...",
                "SSWSS.",
                "..S...",
                "..S...",
                "......",
            ]
        case .dust:
            return [
                "......",
                "......",
                ".DD...",
                "DDDD..",
                ".DDDD.",
                "......",
            ]
        case .sleepZ:
            return [
                "OOOOO.",
                "...O..",
                "..O...",
                ".O....",
                "OOOOO.",
                "......",
            ]
        }
    }

    static func grid(for character: MenuBarPetCharacter, pose: MenuBarPetPose) -> [String] {
        switch character {
        case .cat: return catGrid(for: pose)
        case .dog: return dogGrid(for: pose)
        case .duck: return duckGrid(for: pose)
        case .frog: return frogGrid(for: pose)
        case .slime: return slimeGrid(for: pose)
        }
    }

    // MARK: - Cat (Orange Tabby / Bongo Cat)

    private static func catGrid(for pose: MenuBarPetPose) -> [String] {
        switch pose {
        case .sleep:
            return [
                "..................",
                ".............OOO..",
                "...............O..",
                "..............O...",
                ".............OOO..",
                "....OO....OO......",
                "...O1POOOO1PO.....",
                "..O1121112111O....",
                "..O1111111111O....",
                ".O11EE1111EE11O...",
                ".O1P333EE333P1O...",
                ".O111333333111OO..",
                ".O21113333111121O.",
                "..O111111111112O..",
                "...OOOOOOOOOOOO...",
                "..................",
            ]
        case .walkA:
            return [
                "..................",
                "..................",
                ".....OO....OO.....",
                "....O1POOOO1PO....",
                "...O1121112111O...",
                "...O1111111111O...",
                "...O11E1111E11O...",
                "..OO1P33EE33P1O...",
                ".O21O11333311O....",
                ".O1O1113333111O...",
                "..OO2113333112O...",
                "...O1111111111O...",
                "...O11OO..OO11O...",
                "..O33O......O33O..",
                "..OOO........OOO..",
                "..................",
            ]
        case .walkB:
            return [
                "..................",
                ".....OO....OO.....",
                "....O1POOOO1PO....",
                "...O1121112111O...",
                "...O1111111111O...",
                "...O11E1111E11O...",
                "..OO1P33EE33P1O...",
                ".O12O11333311O....",
                ".O1O1113333111O...",
                "..OO2113333112O...",
                "...O1111111111O...",
                "....O11O..O11O....",
                "....O33O..O33O....",
                "....OOO....OOO....",
                "..................",
                "..................",
            ]
        case .beatLeft:
            return [
                "..................",
                "..................",
                "....OO....OO......",
                "...O1POOOO1PO.....",
                "..O1121112111O....",
                "..O1111111111O....",
                ".OO11E1111E11O....",
                "O3PO1P33EE33P1O...",
                "O33O1113333111O...",
                ".OO12113333112O...",
                "..O11113333111OO..",
                "..O1111111111133O.",
                "...O1111111111PPO.",
                "...OOOOOOOOOOOOOO.",
                "..................",
                "..................",
            ]
        case .beatRight:
            return [
                "..................",
                "..................",
                "......OO....OO....",
                ".....O1POOOO1PO...",
                "....O1121112111O..",
                "....O1111111111O..",
                "....O11E1111E11OO.",
                "...O1P33EE33P1OP3O",
                "...O1113333111O33O",
                "...O21133331121OO.",
                "..OO11133331111O..",
                ".O3311111111111O..",
                ".OPP1111111111O...",
                ".OOOOOOOOOOOOOO...",
                "..................",
                "..................",
            ]
        case .hype:
            return [
                "..S............S..",
                ".SWS..........SWS.",
                "..S.OO....OO...S..",
                "...O1POOOO1PO.....",
                ".OOO112111211OOO..",
                "O3PO11E1111E1OP3O.",
                "O33O1P33PP33P1O33O",
                ".OO.O11333311O.OO.",
                "....O21333312O....",
                "....O11333311O....",
                "....O11111111O....",
                "...O33OO..OO33O...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
            ]
        case .blink:
            return [
                "..................",
                "..................",
                ".....OO....OO.....",
                "....O1POOOO1PO....",
                "...O1121112111O...",
                "...O1111111111O...",
                "...O1221111221O...",
                "..OO1P33EE33P1O...",
                ".O21O11333311O....",
                ".O1O1113333111O...",
                "..OO2113333112O...",
                "...O1111111111O...",
                "...O11OO..OO11O...",
                "..O33O......O33O..",
                "..OOO........OOO..",
                "..................",
            ]
        case .dash:
            return [
                "..................",
                "..................",
                "..................",
                ".....OO....OO.....",
                "....O1POOOO1PO....",
                "...O1121112111O...",
                "...O1111111111O...",
                "...O11E1111E11O...",
                "OOOO1P33EE33P1O...",
                "O221O1133331111O..",
                "OOOO21133331112O..",
                "...O111111111111O.",
                "..O33OOOO..OOO33O.",
                ".O33O.........OOO.",
                ".OOO..............",
                "..................",
            ]
        case .air:
            return [
                "..................",
                ".....OO....OO.....",
                "....O1POOOO1PO....",
                "...O1121112111O...",
                ".OOO11E1111E11OOO.",
                "O33O1P33EE33P1O33O",
                ".OO.O11333311O.OO.",
                "...O2113333112O...",
                "...O1113333111O...",
                "...O1111111111O...",
                "...O33O....O33O...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        }
    }

    // MARK: - Dog (Shiba Inu)

    private static func dogGrid(for pose: MenuBarPetPose) -> [String] {
        switch pose {
        case .sleep:
            return [
                "..................",
                ".............OOO..",
                "...............O..",
                "..............O...",
                ".............OOO..",
                "....OO....OO......",
                "...O21OOOO12O.....",
                "..O1111111111O....",
                "..O11WW11WW11O....",
                ".O11EEW11WEE11O...",
                ".O1WWWWWEEWWWW1O..",
                ".O113333333311OO..",
                ".O2111WWWW111121O.",
                "..O111111111112O..",
                "...OOOOOOOOOOOO...",
                "..................",
            ]
        case .walkA:
            return [
                "..................",
                "..................",
                ".....OO....OO.....",
                "....O21OOOO12O....",
                "...O1111111111O...",
                "...O11WW11WW11O...",
                "...O11EW11WE11O...",
                "..OO1WWWWEEWWW1O..",
                ".O12O133333331O...",
                ".O2O111WWWW1111O..",
                "..OO111WWWW1111O..",
                "...O1111111111O...",
                "...O11OO..OO11O...",
                "..OWWO......OWWO..",
                "..OOO........OOO..",
                "..................",
            ]
        case .walkB:
            return [
                "..................",
                ".....OO....OO.....",
                "....O21OOOO12O....",
                "...O1111111111O...",
                "...O11WW11WW11O...",
                "...O11EW11WE11O...",
                "..OO1WWWWEEWWW1O..",
                ".O21O133333331O...",
                ".O2O111WWWW1111O..",
                "..OO111WWWW1111O..",
                "...O1111111111O...",
                "....O11O..O11O....",
                "....OWWO..OWWO....",
                "....OOO....OOO....",
                "..................",
                "..................",
            ]
        case .beatLeft:
            return [
                "..................",
                "..................",
                "....OO....OO......",
                "...O21OOOO12O.....",
                "..O1111111111O....",
                "..O11WW11WW11O....",
                ".OO11EW11WE11O....",
                "OWWO1WWWEPWWW1O...",
                "O11O1133333311O...",
                ".OO1111WWWW111O...",
                "..O1111WWWW111OO..",
                "..O11111111111WWO.",
                "...O111111111111O.",
                "...OOOOOOOOOOOOOO.",
                "..................",
                "..................",
            ]
        case .beatRight:
            return [
                "..................",
                "..................",
                "......OO....OO....",
                ".....O21OOOO12O...",
                "....O1111111111O..",
                "....O11WW11WW11O..",
                "....O11EW11WE11OO.",
                "...O1WWWPEWWW1OWWO",
                "...O1133333311O11O",
                "...O111WWWW1111OO.",
                "..OO111WWWW1111O..",
                ".OWW11111111111O..",
                ".O111111111111O...",
                ".OOOOOOOOOOOOOO...",
                "..................",
                "..................",
            ]
        case .hype:
            return [
                "..S............S..",
                ".SWS..........SWS.",
                "..S.OO....OO...S..",
                "...O21OOOO12O.....",
                ".OOO111111111OOO..",
                "OWWO11EW11WE1OWWO.",
                "O11O1WWWPPWWW1O11O",
                ".OO.O13333331O.OO.",
                "....O11WWWW11O....",
                "....O11WWWW11O....",
                "....O11111111O....",
                "...OWWOO..OOWWO...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
            ]
        case .blink:
            return [
                "..................",
                "..................",
                ".....OO....OO.....",
                "....O21OOOO12O....",
                "...O1111111111O...",
                "...O11WW11WW11O...",
                "...O1122112211O...",
                "..OO1WWWWEEWWW1O..",
                ".O12O1333P3331O...",
                ".O2O111WWWW1111O..",
                "..OO111WWWW1111O..",
                "...O1111111111O...",
                "...O11OO..OO11O...",
                "..OWWO......OWWO..",
                "..OOO........OOO..",
                "..................",
            ]
        case .dash:
            return [
                "..................",
                "..................",
                "..................",
                ".......OO....OO...",
                "......O21OOOO12O..",
                ".....O1111111111O.",
                ".....O11WW11WW11O.",
                ".....O11EW11WE11O.",
                "OOO.OO1WWWWEEWWW1O",
                "O12OO133333331111O",
                "OOO1111WWWW11111O.",
                "...O111111111111O.",
                "..OWWOOOO..OOOWWO.",
                ".OWWO.........OOO.",
                ".OOO..............",
                "..................",
            ]
        case .air:
            return [
                "..................",
                ".....OO....OO.....",
                "....O21OOOO12O....",
                "...O1111111111O...",
                ".OOO11WW11WW11OOO.",
                "OWWO11EW11WE11OWWO",
                ".OO.O1WWPPWW1O.OO.",
                "...O2133333312O...",
                "...O11WWWWWW11O...",
                "...O1111111111O...",
                "...OWWO....OWWO...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        }
    }

    // MARK: - Duck (Sunny Yellow Duck)

    private static func duckGrid(for pose: MenuBarPetPose) -> [String] {
        switch pose {
        case .sleep:
            return [
                "..................",
                ".............OOO..",
                "...............O..",
                "..............O...",
                ".............OOO..",
                "......OOO.........",
                ".....O111OO.......",
                "....O111111O......",
                "....O11EE111OO....",
                "...O111P111133O...",
                "..OO11222211OOO...",
                ".O111222222111O...",
                ".O111122221111O...",
                "..O1111111111O....",
                "...OOOOOOOOOO.....",
                "..................",
            ]
        case .walkA:
            return [
                "..................",
                "......OO..........",
                ".....O11OO........",
                "....O111111O......",
                "....O1111E11O.....",
                "....O111P111OOO...",
                "....O1111111333O..",
                "..OOO1111111OOO...",
                ".O11112222111O....",
                ".O11222222211O....",
                "..O1122222111O....",
                "...O11111111O.....",
                "....O3O..O3O......",
                "...O33O...O33O....",
                "...OOO.....OOO....",
                "..................",
            ]
        case .walkB:
            return [
                "......OO..........",
                ".....O11OO........",
                "....O111111O......",
                "....O1111E11O.....",
                "....O111P111OOO...",
                "....O1111111333O..",
                "..OOO1111111OOO...",
                ".O11112222111O....",
                ".O11222222211O....",
                "..O1122222111O....",
                "...O11111111O.....",
                ".....O3OO3O.......",
                ".....O33O33O......",
                ".....OOOOOOO......",
                "..................",
                "..................",
            ]
        case .beatLeft:
            return [
                "..................",
                "......OO..........",
                ".....O11OO........",
                "....O111111O......",
                "...O11E111E1O.....",
                ".OOO1P13331P1O....",
                "O22O111333111O....",
                "O22O111111111O....",
                ".OO11111111122O...",
                "..O11111111122O...",
                "...O111111111O....",
                "....OO3OO3OO......",
                "...O333OO333O.....",
                "...OOOOOOOOOO.....",
                "..................",
                "..................",
            ]
        case .beatRight:
            return [
                "..................",
                "..........OO......",
                "........OO11O.....",
                "......O111111O....",
                ".....O1E111E11O...",
                "....O1P13331P1OOO.",
                "....O111333111O22O",
                "....O111111111O22O",
                "...O22111111111OO.",
                "...O22111111111O..",
                "....O111111111O...",
                "......OO3OO3OO....",
                ".....O333OO333O...",
                ".....OOOOOOOOOO...",
                "..................",
                "..................",
            ]
        case .hype:
            return [
                "..S....OO......S..",
                ".SWS..O11O....SWS.",
                "..S..O1111O....S..",
                "....O111111O......",
                ".OOO1E1111E1OOO...",
                "O22O1P13331P1O22O.",
                "O22O111333111O22O.",
                ".OO.O1111111O.OO..",
                "....O1111111O.....",
                "....O1111111O.....",
                "...O33OO..OO33O...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        case .blink:
            return [
                "..................",
                "......OO..........",
                ".....O11OO........",
                "....O111111O......",
                "....O1112211O.....",
                "....O111P111OOO...",
                "....O1111111333O..",
                "..OOO1111111OOO...",
                ".O11112222111O....",
                ".O11222222211O....",
                "..O1122222111O....",
                "...O11111111O.....",
                "....O3O..O3O......",
                "...O33O...O33O....",
                "...OOO.....OOO....",
                "..................",
            ]
        case .dash:
            return [
                "..................",
                ".......OO.........",
                "......O11OO.......",
                ".....O111111O.....",
                ".....O1111E11O....",
                ".....O111P111OOO..",
                ".....O1111111333O.",
                "OOOOOO1111111OOO..",
                "O2222O1222211O....",
                ".OOOO1222222O.....",
                "....O11222111O....",
                "....O11111111O....",
                "...O3OO...O3O.....",
                "..O33O.....O33O...",
                "..OOO.......OOO...",
                "..................",
            ]
        case .air:
            return [
                "..................",
                ".OO...OO.......OO.",
                "O22O.O11OO...O22O.",
                "O222O111111O.O22O.",
                ".O22O1111E11O22O..",
                "..O2O111P111OOO...",
                "...OO1111111333O..",
                "....O1111111OOO...",
                "....O1122211O.....",
                "....O1222221O.....",
                ".....O11111O......",
                ".....O3OO3O.......",
                ".....OOOOOO.......",
                "..................",
                "..................",
                "..................",
            ]
        }
    }

    // MARK: - Frog (Leafy Green Frog)

    private static func frogGrid(for pose: MenuBarPetPose) -> [String] {
        switch pose {
        case .sleep:
            return [
                "..................",
                ".............OOO..",
                "...............O..",
                "..............O...",
                ".............OOO..",
                "....OOO..OOO......",
                "...O1W1OO1W1O.....",
                "..O11EE11EE11O....",
                ".O111111111111O...",
                ".O1P11EEEE11P1O...",
                ".O111333333111O...",
                ".O211333333112O...",
                ".O221133331122O...",
                "..O2211111122O....",
                "...OOOOOOOOOO.....",
                "..................",
            ]
        case .walkA:
            return [
                "..................",
                "..................",
                "....OOO..OOO......",
                "...O1W1OO1W1O.....",
                "...O1E1111E1O.....",
                "..O1111111111O....",
                "..O1P11EE11P1O....",
                "..O1111111111O....",
                "..O2113333112O....",
                "..O2133333312O....",
                "..O1133333311O....",
                "..O2113333112O....",
                ".O22OO....OO22O...",
                ".O11O......O11O...",
                ".OOO........OOO...",
                "..................",
            ]
        case .walkB:
            return [
                "..................",
                "....OOO..OOO......",
                "...O1W1OO1W1O.....",
                "...O1E1111E1O.....",
                "..O1111111111O....",
                "..O1P11EE11P1O....",
                "..O1111111111O....",
                "..O2113333112O....",
                "..O2133333312O....",
                "..O1133333311O....",
                "...O21333312O.....",
                "...O11O..O11O.....",
                "...O22O..O22O.....",
                "...OOO....OOO.....",
                "..................",
                "..................",
            ]
        case .beatLeft:
            return [
                "..................",
                "..................",
                "....OOO..OOO......",
                "...O1W1OO1W1O.....",
                "...O1E1111E1O.....",
                ".OOO111111111O....",
                "O11O1P1EE11P1O....",
                "O11O111111111O....",
                ".OO2133333312O....",
                "..O2133333312OO...",
                "..O113333331111O..",
                "..O221133111222O..",
                "...OOOOOOOOOOOOO..",
                "..................",
                "..................",
                "..................",
            ]
        case .beatRight:
            return [
                "..................",
                "..................",
                "......OOO..OOO....",
                ".....O1W1OO1W1O...",
                ".....O1E1111E1O...",
                "....O111111111OOO.",
                "....O1P11EE1P1O11O",
                "....O111111111O11O",
                "....O2133333312OO.",
                "...OO2133333312O..",
                "..O111133333311O..",
                "..O222111331122O..",
                "..OOOOOOOOOOOOO...",
                "..................",
                "..................",
                "..................",
            ]
        case .hype:
            return [
                "..S............S..",
                ".SWS.OOO..OOO.SWS.",
                "..S.O1W1OO1W1O.S..",
                "....O1E1111E1O....",
                ".OOO1111111111OOO.",
                "O11O1P1PPPP1P1O11O",
                "O11O1113333111O11O",
                ".OO.O21333312O.OO.",
                "....O21333312O....",
                "....O11333311O....",
                "...O22OO..OO22O...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        case .blink:
            return [
                "..................",
                "..................",
                "....OOO..OOO......",
                "...O1W1OO1W1O.....",
                "...O12111121O.....",
                "..O1111111111O....",
                "..O1P11EE11P1O....",
                "..O1111111111O....",
                "..O2113333112O....",
                "..O2133333312O....",
                "..O1133333311O....",
                "..O2113333112O....",
                ".O22OO....OO22O...",
                ".O11O......O11O...",
                ".OOO........OOO...",
                "..................",
            ]
        case .dash:
            return [
                "..................",
                "..................",
                "......OOO..OOO....",
                ".....O1W1OO1W1O...",
                ".....O1E1111E1O...",
                "....O1111111111O..",
                "....O1P11EE11P1O..",
                "....O1111111111O..",
                "....O2113333112O..",
                ".OOOO2133333312O..",
                "O2222O133333311O..",
                ".OOOO2113333112OO.",
                "....OO.......O22O.",
                ".............OOO..",
                "..................",
                "..................",
            ]
        case .air:
            return [
                "..................",
                ".....OOO..OOO.....",
                "....O1W1OO1W1O....",
                "....O1E1111E1O....",
                "OOOO1111111111OOOO",
                "O11O1P11EE11P1O11O",
                ".OO.O21333312O.OO.",
                "....O13333331O....",
                "....O21111112O....",
                "...O22O....O22O...",
                "...OOO......OOO...",
                "..................",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        }
    }

    // MARK: - Slime (Juicy Sky-Cyan Jelly)

    private static func slimeGrid(for pose: MenuBarPetPose) -> [String] {
        switch pose {
        case .sleep:
            return [
                "..................",
                ".............OOO..",
                "...............O..",
                "..............O...",
                ".............OOO..",
                "..................",
                "......OOOOOO......",
                "....OO331111OO....",
                "...O3W11111111O...",
                "..O111111111111O..",
                ".O111EE1111EE111O.",
                ".O11P11111111P11O.",
                ".O21111111111112O.",
                "..O222222222222O..",
                "...OOOOOOOOOOOO...",
                "..................",
            ]
        case .walkA:
            return [
                "..................",
                "..................",
                "..................",
                ".......OOOO.......",
                ".....OO3311OO.....",
                "....O3W111111O....",
                "...O3111111111O...",
                "...O1111E11E11O...",
                "..O1111P1111P11O..",
                "..O111111EE1111O..",
                "..O211111111112O..",
                "..O221111111122O..",
                "...O2222222222O...",
                "....OOOOOOOOOO....",
                "..................",
                "..................",
            ]
        case .walkB:
            return [
                "..................",
                ".......OOOO.......",
                ".....OO3311OO.....",
                "....O3W111111O....",
                "...O3111111111O...",
                "...O1111E11E11O...",
                "...O111P1111P1O...",
                "...O11111EE111O...",
                "...O2111111112O...",
                "...O2211111122O...",
                "....O22222222O....",
                ".....OOOOOOOO.....",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        case .beatLeft:
            return [
                "..................",
                "..................",
                "..................",
                "..................",
                ".....OOOOOO.......",
                "...OO331111OO.....",
                "..O3W11111111OO...",
                ".O311E111E11111O..",
                ".O11P11EE11P1111O.",
                ".O11111111111112O.",
                ".O22111111111122O.",
                "..O222222222222O..",
                "...OOOOOOOOOOOO...",
                "..................",
                "..................",
                "..................",
            ]
        case .beatRight:
            return [
                "..................",
                "..................",
                "..................",
                "..................",
                ".......OOOOOO.....",
                ".....OO111133OO...",
                "...OO11111111W3O..",
                "..O11111E111E113O.",
                ".O1111P11EE11P11O.",
                ".O21111111111111O.",
                ".O22111111111122O.",
                "..O222222222222O..",
                "...OOOOOOOOOOOO...",
                "..................",
                "..................",
                "..................",
            ]
        case .hype:
            return [
                "..S....SSSS....S..",
                ".SWS..O3311O..SWS.",
                "..S..O3W1111O..S..",
                "....O31111111O....",
                "...O11E1111E11O...",
                "...O1P11PP11P1O...",
                "...O1111PP1111O...",
                "...O2111111112O...",
                "...O2211111122O...",
                "....O22222222O....",
                ".....OOOOOOOO.....",
                "..................",
                "..................",
                "..................",
                "..................",
                "..................",
            ]
        case .blink:
            return [
                "..................",
                "..................",
                "..................",
                ".......OOOO.......",
                ".....OO3311OO.....",
                "....O3W111111O....",
                "...O3111111111O...",
                "...O1112211221O...",
                "..O1111P1111P11O..",
                "..O111111EE1111O..",
                "..O211111111112O..",
                "..O221111111122O..",
                "...O2222222222O...",
                "....OOOOOOOOOO....",
                "..................",
                "..................",
            ]
        case .dash:
            return [
                "..................",
                "..................",
                "..................",
                "..................",
                "..................",
                ".........OOOOO....",
                "......OOO33111OO..",
                "....OO1113W11111O.",
                "..OO111111E11E11O.",
                ".O1111111P1111P1O.",
                "O22111111111EE11O.",
                "O2221111111111112O",
                ".O22222222222222O.",
                "..OOOOOOOOOOOOOO..",
                "..................",
                "..................",
            ]
        case .air:
            return [
                "..................",
                ".......OOOO.......",
                "......O3311O......",
                ".....O3W1111O.....",
                ".....O311111O.....",
                "....O11E11E11O....",
                "....O1P1111P1O....",
                "....O111EE111O....",
                "....O11111111O....",
                "....O21111112O....",
                "....O22111122O....",
                ".....O222222O.....",
                "......OOOOOO......",
                "..................",
                "..................",
                "..................",
            ]
        }
    }
}
