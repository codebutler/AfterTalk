import Foundation

/// SC 880 6.40E PFIL/J5MT spool file, reconstructed from the two Mac OS 9.0.4
/// guests in docs/reverse-engineering/05-printers.md §4.7.
struct EpsonSpool {
    /// TPrint, page index and QuickDraw pictures (§4.7).
    let data: Data
    /// Monitor3 job metadata and printer settings (§4.7).
    let resources: Data

    /// The data fork starts with TPrint, a page count and 129 big-endian offsets.
    /// Each entry points to the page rectangle followed by its QuickDraw picture (§4.7).
    init(job: Data, object: String) throws {
        guard let file = StyleWriterPrintFile(dataFork: job), let forks = StyleWriterPrintFile.forks(of: job),
              (1...128).contains(file.pages.count) else { throw EpsonSharedPrinterDriver.Failure.invalidJob }
        let title = StyleWriterPrintFile.names(inResourceFork: forks.resources).title ?? "AfterTalk"
        var body = Self.printRecord()
        body.append(contentsOf: [0, UInt8(file.pages.count)])
        body.append(Data(count: 516))
        for (index, picture) in file.pages.enumerated() {
            guard picture.count >= 10, body.count + picture.count < Int(Int32.max) - 8 else {
                throw EpsonSharedPrinterDriver.Failure.invalidJob
            }
            body.put32(body.count, at: 122 + index * 4)
            body.append(picture[2..<10])
            body.append(picture)
        }
        body.put32(body.count, at: 122 + file.pages.count * 4)
        data = body

        // PREC 40 identifies the document and application; 41 indexes pages and
        // 44 mirrors the complete 638-byte header. Never copy guest memory handles.
        var document = Data("JMZePICT".utf8) + Data(count: 330)
        document.put32(file.pages.count, at: 8)
        document[13] = 1
        document.replaceSubrange(14..<270, with: title.pascalField(256))
        document.replaceSubrange(270..<302, with: "AfterTalk".pascalField(32))
        document.replaceSubrange(334..<338, with: "TEXT".utf8)
        let model = "Stylus COLOR 880"
        let queue = object.pascalField(34) + model.pascalField(34)
        var destination = Data(count: 4) + queue + Data(count: 136)
        destination[73] = 42
        destination[72] = 1
        var routing = Data([0, 8, 0, 1, 255, 255]) + queue + Data(count: 72)
        routing[74] = 1
        routing[75] = 42
        // §4.7: receiver rewrites PREC 505 when converting the remote job to local.
        resources = StyleWriterPrintFile.resourceFork([
            ("PREC", [
                (40, document), (41, Data(body[122..<638])), (42, model.pascalField(32)),
                (43, Self.words([0, 1502, 0, 0])), (44, Data(body.prefix(638))), (45, Data(count: 516)),
                (50, Self.paperList()), (505, routing), (506, object.pascalField(256)), (600, destination),
            ]),
            ("ESRC", [(0, Self.settings(pages: file.pages.count))]),
            ("PRVW", [(99, Data([0, 1]))]), ("CSCN", [(0, Data([0, 5]))]),
        ])
    }

    /// The SC 880 keeps print options in big-endian 16-bit fields (§4.7).
    private static func words(_ values: [UInt16]) -> Data {
        var data = Data()
        for value in values {
            data.append(UInt8(value >> 8))
            data.append(UInt8(truncatingIfNeeded: value))
        }
        return data
    }

    /// PREC 50 (§4.7) lists the available paper rectangles in device pixels.
    /// Offer just Letter and use the first entry in the Styl settings below.
    private static func paperList() -> Data {
        let sizes = words([360, 360, 1, 0, 0, 3715, 2970, 0xffd3, 0xffd3, 3915, 3015])
        return sizes + "Letter".pascalField(7) + Data([3, 27, 67, 0, 0, 0, 0])
    }

    /// ESRC 0, Mac OS 9.0.4 SC 880 6.40E (§4.7). Each record counts its
    /// four-character tag and length. Text records have no Pascal prefix or padding.
    private static func settings(pages: Int) -> Data {
        var settings = Data()
        func add(_ tag: String, _ value: Data) {
            settings.append(contentsOf: tag.utf8)
            settings.append(words([0, UInt16(value.count + 8)]))
            settings.append(value)
        }
        // Automatic, 360 dpi, portrait, 100 percent, one copy, all pages.
        add("Core", words([2, 1, 2, 4, 1, 0, 2, 0, 0, 0, 0, 40]))
        add("Std ", words([1, 2, 1, 0, 0, 1, 0, 0, 1, 0, 0, 0]))
        add("Colo", words([1, 0, 1, 0, 0, 0, 0, 0, 0, 3, 0, 513]))
        add("Styl", words([1, 1, 0, 1, 100, 0, 0, 1, 0, 0, 0, 4]))
        add("Job ", words([1, 1, 1, 9999, 0, 0, 0, 1, 0, 0, 0, 0]))
        add("Misc", words([360, 360, 360, 360, 1, 1, 0, 1, 2, 0, 0, 0]))
        add("Prio", words([0, 1502, 0, 0]))
        add("ABnd", words([201]))
        add("PNam", Data("Letter".utf8))
        add("MNam", Data("Plain Paper".utf8))
        add("UNam", Data("AfterTalk".utf8))
        add("JInf", Data("Paper Size : Letter\rMedia Type : Plain Paper\rCopies : 1\rPages : \(pages)\rUser : AfterTalk".utf8))
        settings.append(words([0, 0, 0, 8]))
        return settings
    }

    /// SC 880 Letter geometry from PREC 44 (§4.7). TPrint field order follows
    /// Inside Macintosh: Imaging With QuickDraw, ch. 9, The Print Record.
    private static func printRecord() -> Data {
        var record = Data(count: 120)
        func words(_ values: [Int], at start: Int) {
            for (index, value) in values.enumerated() {
                record[start + index * 2] = UInt8(truncatingIfNeeded: value >> 8)
                record[start + index * 2 + 1] = UInt8(truncatingIfNeeded: value)
            }
        }
        words([40, 0, 72, 72, 0, 0, 743, 594, -9, -9, 783, 603], at: 0)
        words([0x2002, 1320, 1020, 0, 0, 360, 360, 0, 0, 3715, 2970], at: 24)
        words([372, 50, 2970, 0x48a8, 75, 1, 0x0101], at: 46)
        words([1, 9999, 1, 1], at: 62)
        words([1, 100, 0x0300], at: 90)
        record.replaceSubrange(116..<120, with: "6Mz ".utf8)
        return record
    }
}

extension Data {
    /// Big-endian 32-bit file fields in SC 880 commands and PREC 41 (§4.7).
    mutating func put32(_ value: Int, at offset: Int) {
        for index in 0..<4 {
            self[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - index * 8))
        }
    }
}
