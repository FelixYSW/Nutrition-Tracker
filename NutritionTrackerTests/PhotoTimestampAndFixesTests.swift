import XCTest
import SwiftData
import ImageIO
import UniformTypeIdentifiers
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import NutritionTracker

final class PhotoTimestampAndFixesTests: XCTestCase {

    // MARK: - EXIF photo timestamp extraction

    func testParseExifDateWithAndWithoutOffset() throws {
        let kl = TimeZone(identifier: "Asia/Kuala_Lumpur")!
        let withOffset = try XCTUnwrap(
            ImageMetadata.parseExifDate("2026:12:16 12:45:00", offset: "+08:00", timeZone: TimeZone(secondsFromGMT: 0)!))
        let withoutOffset = try XCTUnwrap(
            ImageMetadata.parseExifDate("2026:12:16 12:45:00", offset: nil, timeZone: kl))
        XCTAssertEqual(withOffset, withoutOffset)

        let utc = try XCTUnwrap(
            ImageMetadata.parseExifDate("2026:12:16 04:45:00", offset: "Z", timeZone: kl))
        XCTAssertEqual(utc, withOffset)

        XCTAssertNil(ImageMetadata.parseExifDate("0000:00:00 00:00:00", timeZone: kl))
        XCTAssertNil(ImageMetadata.parseExifDate("", timeZone: kl))
    }

    func testCaptureDateReadsExifFromJPEGData() throws {
        let kl = TimeZone(identifier: "Asia/Kuala_Lumpur")!
        let calendar = TestSupport.calendar("Asia/Kuala_Lumpur")
        let expected = TestSupport.date(2026, 12, 16, 13, 25, 10, calendar: calendar)
        let now = TestSupport.date(2026, 12, 16, 18, 0, 0, calendar: calendar)

        let jpegWithExif = try makeJPEG(exifDateTimeOriginal: "2026:12:16 13:25:10", offset: "+08:00")
        let parsed = ImageMetadata.captureDate(from: jpegWithExif, now: now, timeZone: kl)
        XCTAssertEqual(parsed, expected)

        let jpegWithoutExif = try makeJPEG(exifDateTimeOriginal: nil, offset: nil)
        XCTAssertNil(ImageMetadata.captureDate(from: jpegWithoutExif, now: now, timeZone: kl))

        // Far-future EXIF clock is rejected.
        let futureJPEG = try makeJPEG(exifDateTimeOriginal: "2027:05:01 12:00:00", offset: "+08:00")
        XCTAssertNil(ImageMetadata.captureDate(from: futureJPEG, now: now, timeZone: kl))
    }

    @MainActor
    func testSendIncludesPerPhotoCaptureTimestampsInOrder() async throws {
        let calendar = TestSupport.calendar("Asia/Kuala_Lumpur")
        let breakfast = TestSupport.date(2026, 12, 16, 8, 15, 0, calendar: calendar)
        let lunch = TestSupport.date(2026, 12, 16, 13, 30, 0, calendar: calendar)

        let context = TestSupport.makeContext()
        let service = ScriptedAssistantService([AssistantResponse(text: "Logged.", toolCalls: [])])
        let viewModel = AssistantViewModel(service: service,
                                           executor: AssistantToolExecutor(context: context),
                                           contextBuilder: AssistantContextBuilder(context: context))

        let id1 = try XCTUnwrap(viewModel.beginAttachment())
        let id2 = try XCTUnwrap(viewModel.beginAttachment())
        viewModel.finishAttachment(id: id1, data: Data([1, 2, 3]), capturedAt: breakfast)
        viewModel.finishAttachment(id: id2, data: Data([4, 5, 6]), capturedAt: lunch)
        viewModel.composerText = "Log these"

        await viewModel.send()

        let sentBlocks = try XCTUnwrap(service.receivedTurns.first?.last?.blocks)
        // Expected order: image1 -> photo 1 timestamp -> image2 -> photo 2 timestamp -> user text
        XCTAssertGreaterThanOrEqual(sentBlocks.count, 5)
        XCTAssertEqual(sentBlocks[0], .image(Data([1, 2, 3])))
        guard case .text(let note1) = sentBlocks[1] else {
            return XCTFail("Expected timestamp note after first photo")
        }
        XCTAssertTrue(note1.contains("Photo 1 of 2 taken:"))

        XCTAssertEqual(sentBlocks[2], .image(Data([4, 5, 6])))
        guard case .text(let note2) = sentBlocks[3] else {
            return XCTFail("Expected timestamp note after second photo")
        }
        XCTAssertTrue(note2.contains("Photo 2 of 2 taken:"))
    }

    // MARK: - P0 / P1 / P3 regression tests

    @MainActor
    func testFileOnlyChatIsPersistedToHistory() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-only-chat-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatHistoryStore(directory: directory)
        let context = TestSupport.makeContext()
        let service = ScriptedAssistantService([AssistantResponse(text: "Looks good.", toolCalls: [])])
        let viewModel = AssistantViewModel(service: service,
                                           executor: AssistantToolExecutor(context: context),
                                           contextBuilder: AssistantContextBuilder(context: context),
                                           historyStore: store)

        let id = try XCTUnwrap(viewModel.beginAttachment(fileName: "blood-test.pdf"))
        viewModel.finishAttachment(id: id, data: Data("PDF".utf8))
        await viewModel.send()

        let saved = store.all()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.title, "blood-test.pdf")
    }

    @MainActor
    func testEscapeProducesValidJSONWithControlCharacters() throws {
        let raw = "Line 1\nLine 2\r\t\"quoted\" \\slash"
        let json = "{\"msg\":\"\(AssistantViewModel.escape(raw))\"}"
        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String]
        XCTAssertEqual(parsed?["msg"], raw)
    }

    @MainActor
    func testNumericEntryFieldParseHandlesThousandsAndDecimals() {
        XCTAssertEqual(NumericEntryField.parse("1,200"), 1200)
        XCTAssertEqual(NumericEntryField.parse("1,200.5"), 1200.5)
        XCTAssertEqual(NumericEntryField.parse("1.200,5"), 1200.5)
        XCTAssertEqual(NumericEntryField.parse("1,5"), 1.5)
        XCTAssertEqual(NumericEntryField.parse("2.75"), 2.75)
        XCTAssertEqual(AppFormatters.editableQuantity(1200, unit: .gram), "1200")
        XCTAssertEqual(AppFormatters.editableDecimal(2.75), "2.75")
    }

    @MainActor
    func testDraftApplyDeletesRemovedIngredientsFromContext() throws {
        let context = TestSupport.makeContext()
        let entry = FoodEntryDraft(name: "Bowl", ingredients: [
            IngredientDraft(name: "Rice", quantity: 150, servingSize: 100, unit: .gram,
                            nutritionPerServing: Nutrition(calories: 130)),
            IngredientDraft(name: "Egg", quantity: 50, servingSize: 100, unit: .gram,
                            nutritionPerServing: Nutrition(calories: 155))
        ]).makeEntry()
        context.insert(entry)
        try context.save()

        var edited = FoodEntryDraft(entry: entry)
        edited.ingredients.removeLast()
        edited.apply(to: entry, in: context)
        try context.save()

        let allIngredients = try context.fetch(FetchDescriptor<IngredientItem>())
        XCTAssertEqual(allIngredients.count, 1)
        XCTAssertEqual(allIngredients.first?.name, "Rice")
    }

    func testSingleItemLabelPreservesDeclaredProvenance() throws {
        let draft = try AssistantArgumentParser.parseAdd(arguments: [
            "name": .string("McChicken"),
            "items": .array([.object([
                "name": .string("McChicken"),
                "grams": .number(143),
                "kcalPer100g": .number(280),
                "proteinPer100g": .number(10),
                "carbsPer100g": .number(28),
                "fatPer100g": .number(14),
                "nutritionSource": .string("brand")
            ])])
        ])
        XCTAssertTrue(draft.ingredients.isEmpty)
        XCTAssertEqual(draft.provenance, .brandPublished)
        XCTAssertTrue(draft.provenance?.isDeclared == true)
    }

    func testImageStoreSanitizesRelativePathTraversal() {
        XCTAssertNil(ImageStore.url(forRelativePath: ".."))
        XCTAssertNil(ImageStore.url(forRelativePath: "."))
        XCTAssertNil(ImageStore.url(forRelativePath: ""))
        if let url = ImageStore.url(forRelativePath: "../../escape.jpg") {
            XCTAssertEqual(url.lastPathComponent, "escape.jpg")
            XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, ImageStore.directoryName)
        }
    }

    @MainActor
    func testAssistantContextIncludesRecentWeights() throws {
        let context = TestSupport.makeContext()
        let calendar = TestSupport.calendar("Asia/Kuala_Lumpur")
        context.insert(WeightEntry(date: TestSupport.date(2026, 12, 10, 8, calendar: calendar), weightKg: 75.5))
        context.insert(WeightEntry(date: TestSupport.date(2026, 12, 15, 8, calendar: calendar), weightKg: 74.8))
        try context.save()

        let built = AssistantContextBuilder(context: context, calendar: calendar)
            .build(now: TestSupport.date(2026, 12, 16, 12, calendar: calendar))
        XCTAssertEqual(built.recentWeights?.count, 2)
        XCTAssertEqual(built.recentWeights?.first?.weightKg, 75.5)
        XCTAssertEqual(built.recentWeights?.last?.weightKg, 74.8)
    }

    // MARK: - Helpers

    private func makeJPEG(exifDateTimeOriginal: String?, offset: String?) throws -> Data {
        let width = 2
        let height = 2
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let cgContext = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let cgImage = cgContext.makeImage()
        else {
            throw NSError(domain: "Test", code: 1)
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else {
            throw NSError(domain: "Test", code: 2)
        }
        var properties: [CFString: Any] = [:]
        if let exifDateTimeOriginal {
            var exif: [CFString: Any] = [kCGImagePropertyExifDateTimeOriginal: exifDateTimeOriginal]
            if let offset { exif[kCGImagePropertyExifOffsetTimeOriginal] = offset }
            properties[kCGImagePropertyExifDictionary] = exif
        }
        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }
}
