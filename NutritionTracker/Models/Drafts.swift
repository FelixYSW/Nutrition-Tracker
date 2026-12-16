import Foundation
import SwiftData

/// Editable, non-persisted representation of a food about to be saved.
///
/// Every path into the database goes through a draft - manual entry, the photo
/// pipeline, barcode lookup and the assistant - so the mandatory review step
/// has exactly one implementation (spec sections 12, 18, 28, 29A).
struct FoodEntryDraft: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var consumedAt: Date = .now
    var quantity: Double = 1
    var servingSize: Double = 1
    var unit: ServingUnit = .serving
    /// Used only when `ingredients` is empty (a simple food).
    var nutritionPerServing: Nutrition = .zero
    var ingredients: [IngredientDraft] = []
    var source: FoodSource = .manual
    var photoPath: String?
    var barcode: String?
    var canonicalID: String?
    /// Carried through from the photo pipeline so the review UI can show it.
    var confidence: Double?
    /// Where a single-item assistant draft's figures came from (label/brand/estimate),
    /// kept when a one-item proposal is flattened out of `ingredients`.
    var provenance: NutritionProvenance? = nil
    /// The pipeline's raw `PhotoAnalysisResult`, JSON-encoded, kept so the
    /// user's confirmed version can be paired with it as a correction record
    /// (spec section 24). Never persisted on the entry itself.
    var predictionJSON: Data?

    var isComposite: Bool { !ingredients.isEmpty }

    var nutritionForOneServing: Nutrition {
        isComposite ? ingredients.reduce(.zero) { $0 + $1.total } : nutritionPerServing
    }

    var total: Nutrition {
        nutritionForOneServing * NutritionMath.scaleFactor(quantity: quantity,
                                                           servingSize: servingSize)
    }

    /// A draft is saveable once it has a name and some actual nutrition. An
    /// all-zero entry is almost always an accident.
    var isSaveable: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard quantity > 0 else { return false }
        return total.calories > 0 || total.protein > 0 || total.carbs > 0 || total.fat > 0
    }

    /// The untouched starter card Add Meal always shows. A scanned or
    /// photographed food replaces it rather than stacking on top of it.
    var isBlank: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && nutritionPerServing == .zero
            && ingredients.isEmpty
            && source == .manual
            && barcode == nil
            && photoPath == nil
    }

    var hasLowConfidenceItems: Bool {
        if let confidence, confidence < NutritionConstants.lowConfidenceThreshold { return true }
        return ingredients.contains(where: \.isLowConfidence)
    }

    // MARK: Conversion

    func makeEntry() -> FoodEntry {
        FoodEntry(id: id,
                  name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                  consumedAt: consumedAt,
                  quantity: quantity,
                  servingSize: servingSize,
                  unit: unit,
                  nutritionPerServing: nutritionPerServing.sanitised,
                  ingredients: ingredients.enumerated().map { index, draft in
                      let item = draft.makeItem()
                      item.position = index
                      return item
                  },
                  source: source,
                  photoPath: photoPath,
                  barcode: barcode)
    }

    init(id: UUID = UUID(), name: String = "", consumedAt: Date = .now,
         quantity: Double = 1, servingSize: Double = 1, unit: ServingUnit = .serving,
         nutritionPerServing: Nutrition = .zero, ingredients: [IngredientDraft] = [],
         source: FoodSource = .manual, photoPath: String? = nil,
         barcode: String? = nil, canonicalID: String? = nil, confidence: Double? = nil,
         provenance: NutritionProvenance? = nil) {
        self.id = id
        self.name = name
        self.consumedAt = consumedAt
        self.quantity = quantity
        self.servingSize = servingSize
        self.unit = unit
        self.nutritionPerServing = nutritionPerServing
        self.ingredients = ingredients
        self.source = source
        self.photoPath = photoPath
        self.barcode = barcode
        self.canonicalID = canonicalID
        self.confidence = confidence
        self.provenance = provenance
    }

    /// Round-trips an existing entry into an editable draft.
    init(entry: FoodEntry) {
        self.id = entry.id
        self.name = entry.name
        self.consumedAt = entry.consumedAt
        self.quantity = entry.quantity
        self.servingSize = entry.servingSize
        self.unit = entry.unit
        self.nutritionPerServing = entry.nutritionPerServing
        self.ingredients = entry.orderedIngredients.map(IngredientDraft.init(item:))
        self.source = entry.source
        self.photoPath = entry.photoPath
        self.barcode = entry.barcode
    }

    /// A fresh copy of this food for logging it again ("the same as on the
    /// 23rd"): every ingredient, portion and figure as it was, but new ids -
    /// so it saves as a separate entry with its own ingredient rows - at a new
    /// time, scaled by `servings`, and without the original's photo file.
    func repeated(at date: Date, servings: Double = 1) -> FoodEntryDraft {
        repeated(at: date, quantity: quantity * max(servings, 0.01))
    }

    /// A fresh copy of this food at a new time with an explicit amount in the
    /// food's own unit (e.g. 2 pc of a food previously logged as 4 pc, or 120 g
    /// of a food previously logged as 150 g).
    func repeated(at date: Date, quantity newQuantity: Double) -> FoodEntryDraft {
        var copy = self
        copy.id = UUID()
        copy.consumedAt = date
        copy.quantity = max(newQuantity.isFinite ? newQuantity : quantity, 0.01)
        copy.photoPath = nil
        copy.source = .assistant
        copy.ingredients = ingredients.map { ingredient in
            var item = ingredient
            item.id = UUID()
            return item
        }
        return copy
    }

    /// Re-expresses this food as `count` discrete units (e.g. turning a lumped
    /// 15 g entry of 4 crackers into `servingSize = 1 pc`, `quantity = 4 pc`),
    /// preserving the exact total nutrition.
    mutating func splitIntoUnits(count: Double, unit newUnit: ServingUnit = .piece) {
        guard count.isFinite, count > 0 else { return }
        let currentTotal = total
        if isComposite {
            let currentScale = NutritionMath.scaleFactor(quantity: quantity,
                                                         servingSize: servingSize)
            let factor = currentScale / count
            ingredients = ingredients.map { item in
                var scaled = item
                scaled.quantity = max(item.quantity * factor, 0.01)
                return scaled
            }
            nutritionPerServing = .zero
        } else {
            nutritionPerServing = currentTotal * (1 / count)
        }
        servingSize = 1
        quantity = count
        unit = newUnit
    }

    /// Detects a parenthetical unit count in a saved food name such as
    /// `"Soda crackers (4 pieces)"` or `"Chicken nuggets (6 pcs)"` and returns
    /// the extracted count, unit and cleaned name (`"Soda crackers"`).
    static func inferredCountAndCleanName(from name: String) -> (count: Double, unit: ServingUnit, cleanName: String)? {
        let pattern = #"\s*\(\s*(\d+(?:\.\d+)?)\s*(pieces?|pcs\.?|pc|biscuits?|crackers?|cookies?|slices?|eggs?|nuggets?|dumplings?|scoops?|tablespoons?|tbsp\.?|teaspoons?|tsp\.?|sticks?|bars?|buns?|wings?|rolls?|balls?)\s*\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let countRange = Range(match.range(at: 1), in: name),
              let unitRange = Range(match.range(at: 2), in: name),
              let fullRange = Range(match.range(at: 0), in: name),
              let count = Double(name[countRange]),
              count > 0 else {
            return nil
        }
        let unitWord = name[unitRange].lowercased()
        let unit: ServingUnit
        if unitWord.hasPrefix("scoop") {
            unit = .scoop
        } else if unitWord.hasPrefix("tbsp") || unitWord.hasPrefix("tablespoon") {
            unit = .tablespoon
        } else if unitWord.hasPrefix("tsp") || unitWord.hasPrefix("teaspoon") {
            unit = .teaspoon
        } else {
            unit = .piece
        }
        var cleaned = name
        cleaned.removeSubrange(fullRange)
        cleaned = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (count, unit, cleaned.isEmpty ? name : cleaned)
    }

    /// Writes the draft back onto a persisted entry, reusing ingredient rows
    /// where the identifier still matches so SwiftData does not churn objects.
    /// Pass `context` to delete removed ingredient rows instead of leaving orphans.
    func apply(to entry: FoodEntry, in context: ModelContext? = nil) {
        entry.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.consumedAt = consumedAt
        entry.quantity = quantity
        entry.servingSize = servingSize
        entry.unit = unit
        entry.nutritionPerServing = nutritionPerServing.sanitised
        entry.source = source
        entry.photoPath = photoPath
        entry.barcode = barcode

        var existing = Dictionary(uniqueKeysWithValues: entry.ingredients.map { ($0.id, $0) })
        var rebuilt: [IngredientItem] = []
        for (index, draft) in ingredients.enumerated() {
            let item: IngredientItem
            if let reused = existing.removeValue(forKey: draft.id) {
                draft.apply(to: reused)
                item = reused
            } else {
                item = draft.makeItem()
            }
            item.position = index
            rebuilt.append(item)
        }
        entry.ingredients = rebuilt
        for removed in existing.values {
            context?.delete(removed)
        }
        entry.touch()
    }
}

struct IngredientDraft: Identifiable, Codable, Equatable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var quantity: Double = 1
    var servingSize: Double = 1
    var unit: ServingUnit = .gram
    var nutritionPerServing: Nutrition = .zero
    var confidence: Double?
    var canonicalID: String?
    /// Where the numbers came from, shown in the review UI so the user knows
    /// which rows are lab-measured and which are a model estimate.
    var provenance: NutritionProvenance = .manual

    var total: Nutrition {
        nutritionPerServing * NutritionMath.scaleFactor(quantity: quantity,
                                                        servingSize: servingSize)
    }

    var isLowConfidence: Bool {
        guard let confidence else { return false }
        return confidence < NutritionConstants.lowConfidenceThreshold
    }

    func makeItem() -> IngredientItem {
        IngredientItem(id: id,
                       name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       quantity: quantity,
                       servingSize: servingSize,
                       unit: unit,
                       nutritionPerServing: nutritionPerServing.sanitised,
                       confidence: confidence,
                       canonicalID: canonicalID)
    }

    func apply(to item: IngredientItem) {
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        item.quantity = quantity
        item.servingSize = servingSize
        item.unit = unit
        item.nutritionPerServing = nutritionPerServing.sanitised
        item.confidence = confidence
        item.canonicalID = canonicalID
    }

    init(id: UUID = UUID(), name: String = "", quantity: Double = 1,
         servingSize: Double = 1, unit: ServingUnit = .gram,
         nutritionPerServing: Nutrition = .zero, confidence: Double? = nil,
         canonicalID: String? = nil, provenance: NutritionProvenance = .manual) {
        self.id = id
        self.name = name
        self.quantity = quantity
        self.servingSize = servingSize
        self.unit = unit
        self.nutritionPerServing = nutritionPerServing
        self.confidence = confidence
        self.canonicalID = canonicalID
        self.provenance = provenance
    }

    init(item: IngredientItem) {
        self.id = item.id
        self.name = item.name
        self.quantity = item.quantity
        self.servingSize = item.servingSize
        self.unit = item.unit
        self.nutritionPerServing = item.nutritionPerServing
        self.confidence = item.confidence
        self.canonicalID = item.canonicalID
        self.provenance = item.canonicalID == nil ? .manual : .myFCD
    }
}

/// Which tier of the nutrition data layer produced a set of numbers
/// (spec section 23). Surfaced in the UI so an estimate is never mistaken for a
/// measured value.
enum NutritionProvenance: String, Codable, Equatable, Sendable {
    case manual
    case localVerified
    case barcode
    case myFCD
    case genericDatabase
    case modelEstimate
    /// Read off a nutrition table the user typed out or photographed.
    case nutritionLabel
    /// The brand's own published figures, found by a web search.
    case brandPublished

    var displayName: String {
        switch self {
        case .manual: "Entered by you"
        case .nutritionLabel: "Nutrition label"
        case .brandPublished: "Brand's published values"
        case .localVerified: "Your saved food"
        case .barcode: "Product label"
        case .myFCD: "MyFCD"
        case .genericDatabase: "Generic database"
        case .modelEstimate: "AI estimate"
        }
    }

    /// True where the figures are an estimate rather than a measured or
    /// label-declared value.
    var isEstimate: Bool {
        self == .modelEstimate
    }

    /// Figures declared on a product's nutrition label, read by the user or
    /// published by the brand - the most accurate source there is.
    var isDeclared: Bool {
        self == .nutritionLabel || self == .brandPublished || self == .barcode
    }
}
