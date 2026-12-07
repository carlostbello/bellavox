import Foundation

// The identifier and prose lists and phonetic normalization in Hex's dictation/short_terms.rs.
enum ShortVocabularyTerms {
    static func isStopword(_ word: String) -> Bool {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        let letters = normalized(trimmed)
        return letters.unicodeScalars.count <= 1 || prose.contains(trimmed.lowercased()) || prose.contains(letters)
    }

    static func isTechnical(_ word: String) -> Bool {
        technical.contains(word.lowercased())
    }

    static func normalized(_ word: String) -> String {
        var result = ""
        for scalar in word.unicodeScalars {
            if !scalar.isASCII {
                result.unicodeScalars.append(scalar)
            } else if scalar.isVocabularyAlphanumeric {
                result += String(scalar).lowercased()
            }
        }
        return result
    }

    static func skeleton(_ letters: String) -> String {
        let vowels = "aeiouy"
        var result = ""
        let chars = Array(letters)
        var index = 0
        func put(_ char: Character) {
            if result.last != char { result.append(char) }
        }
        while index < chars.count {
            let char = chars[index]
            defer { index += 1 }
            if index == 0 && vowels.contains(char) {
                put("*")
                continue
            }
            switch char {
            case "a", "e", "i", "o", "u", "y", "w": break
            case "h" where index > 0: break
            case "b", "v": put("p")
            case "d": put("t")
            case "g", "c", "q": put("k")
            case "z": put("s")
            case "x":
                put("k")
                put("s")
            case "p" where index + 1 < chars.count && chars[index + 1] == "h":
                put("f")
                index += 1
            default: put(char)
            }
        }
        return result
    }

    static func distance(_ left: String, _ right: String) -> Int {
        let right = Array(right.unicodeScalars)
        var previous = Array(0...right.count)
        var current = previous
        for (row, lhs) in left.unicodeScalars.enumerated() {
            current[0] = row + 1
            for (column, rhs) in right.enumerated() {
                current[column + 1] = min(previous[column + 1] + 1, current[column] + 1,
                                          previous[column] + (lhs == rhs ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[right.count]
    }

    private static let technical = words("""
    abi aot api asr ast awk cdn cli cpp cpu cuda deno dns dom env eof ffi gguf git gpu grpc hmac hpp ide ipc
    itn jest jit json jsx jwt lldb llm lua mcp mdx nan nix npm nvim nvme oidc onnx orm pnpm rgba rocm rpc
    saml scp sdk sed simd sql srgb ssh ssl tcp tdt tls tmux toml totp trpc tsx udp ulid uri url utf8 uuid
    vad vite wasm wer wgsl yaml yml zer zig zod zsh zstd
    """)

    private static let prose = words("""
    a act add age ago aid aim air all also am an and any are area arm army art as ask at away baby back bad
    bag ball band bank bar base bath be bear beat bed been bell belt best bet bid big bill bird bit blow
    blue boat body bond bone book born boss both bowl box boy bug burn bus busy but buy by cab call calm
    came camp can cap car card care case cash cast cat cell chat chip city club coal coat code cold come
    cook cool cope copy core cost cow crew crop cry cup cut dad dark data date dawn day days dead deal dear
    debt deep deny desk dial did die diet dig dim dip dirt disc disk do does dog done door dose dot down
    draw drew drop dry dual due dust duty each ear earn ease east easy eat edge edit egg else end era even
    ever exit eye face fact fail fair fall fan far farm fast fat fate fear fed fee feed feel feet fell felt
    few file fill film find fine fire firm fish fit five fix flat flew flow fly fog folk food foot for form
    fort four fox free from fuel full fun fund fur gain game gap gas gate gave gear gene get gift girl give
    glad go goal goes gold gone good got gray grew grey grow gulf gum gun guy gym had hair half hall ham
    hand hang hard harm has hat hate have he head hear heat held help hen her here hero hey hi high hill him
    hip hire his hit hold hole home hop hope host hot hour how hug huge hung hunt hurt hut i iam ice idea if
    ill in inch info ink inn into iron is it item its jam jar jaw jet job join joy jug jump jury just keen
    keep kept key kick kid kind king knee knew know lack lady laid lake land lane last late law lay lead
    left leg less let lie life lift like line link lip list live load loan lock log long look lose loss lost
    lot love low luck mad made mail main make male man many map mass may me meal mean meat meet men menu
    mere mile milk mill mind mine miss mix mode mom mood moon more most move much mud must my name navy near
    neck need net new news next nice nine no none noon nor nose not note now of off oil ok okay old on once
    one only onto open or oral our out over own pace pack pad page paid pain pair palm pan park part pass
    past path pay peak pen per pet pick pie pig pin pink pipe pit plan play plot plug plus poem poet poll
    pool poor pop port post pot pull pure push put quit race rail rain rank rare rate raw read real rear red
    rely rent rest rice rich rid ride ring rise risk road rock rod role roll roof room root rope rose row
    rub rule run rush sad safe said sake sale salt same sand save say sea seat see seed seek seem seen self
    sell send sent set she ship shop shot show shut sick side sign sir sit site six size skin sky slip slow
    snow so soft soil sold sole some son song soon sort soul spot star stay step stop such suit sum sun sure
    sync tab tabs tail take tale talk tall tank tap tape task tax tea team tell ten tend term test text than
    that the them then they thin this thus tide tie tier till time tiny tip to toe told toll ton tone too
    took tool top tour town toy tree trip true try tune turn twin two type unit up upon us use used user
    uses van vary vast very via view vote wage wait wake walk wall want war ward warm warn was wash wave way
    ways we weak wear week well went were west wet what when who whom why wide wife wild will win wind wine
    wing wire wise wish with won wood word wore work worn wrap yard yeah year yes yet you your zero zip zone
    """)

    static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

extension Unicode.Scalar {
    var isVocabularyAlphanumeric: Bool { properties.isAlphabetic || properties.numericType != nil }
    var isASCIIDigit: Bool { (48...57).contains(value) }
}
