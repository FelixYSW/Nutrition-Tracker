import Foundation
import SwiftData

/// Outcome of handing a tool call to the executor.
enum AssistantToolOutcome: Equatable, Sendable {
    /// A read-only tool ran; the JSON string goes back to the model.
    case result(String)
    /// A write was proposed and is waiting for the user. Nothing has been
    /// written yet.
    case awaitingConfirmation(PendingAssistantWrite)
    /// Several separate foods from one call, one card each.
    case awaitingConfirmations([PendingAssistantWrite])
    /// The tool call could not be used at all.
    case failure(String)

    var isWriteProposal: Bool {
        switch self {
        case .awaitingConfirmation, .awaitingConfirmations: true
        default: false
        }
    }
}

/// Executes assistant tool calls against the same SwiftData operations the rest
/// of the app uses (spec section 29A).
///
/// The confirmation gate lives here and nowhere else: `execute` can only ever
/// *propose* a write, and `commit` is the single method that mutates the
/// database. There is no code path from a model response to a saved entry that
/// skips it - not even for a "simple" edit.
@MainActor
final class AssistantToolExecutor {

    private let context: ModelContext
    private let calendar: Calendar

    init(context: ModelContext, calendar: Calendar = .autoupdatingCurrent) {
        self.context = context
        self.calendar = calendar
    }

    // MARK: Execute (never writes)

    func execute(_ call: AssistantToolCall) -> AssistantToolOutcome {
        do {
            switch call.tool {
            case .queryEntries:
                return .result(try queryEntries(arguments: call.arguments))
            case .getTrends:
                return .result(try getTrends(arguments: call.arguments))
            case .calculateNutrition:
                return .result(try calculateNutrition(arguments: call.arguments))
            case .findFoodNearby, .lookUpProductNutrition, .findProducts:
                // Needs the network: the view model runs it through the service.
                return .failure("Web search is not run by the local executor.")
            case .addFoodEntry:
                let writes = try proposeAdd(call: call)
                return writes.count == 1 ? .awaitingConfirmation(writes[0]) : .awaitingConfirmations(writes)
            case .repeatFoodEntry:
                return .awaitingConfirmation(try proposeRepeat(call: call))
            case .editFoodEntry:
                return .awaitingConfirmation(try proposeEdit(call: call))
            case .deleteFoodEntry:
                return .awaitingConfirmation(try proposeDelete(call: call))
            case .updateProfile:
                return .awaitingConfirmation(try proposeProfile(call: call))
            case .updateDailyRanges:
                return .awaitingConfirmation(try proposeRanges(call: call))
            case .saveHealthNotes:
                return .awaitingConfirmation(try proposeHealthNotes(call: call))
            }
        } catch let error as AssistantToolError {
            return .failure(error.localizedDescription)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: Read tools

    private func queryEntries(arguments: [String: JSONValue]) throws -> String {
        let now = Date.now
        let start = AssistantArgumentParser.parseDate(arguments["startDate"])
            ?? LocalDay.start(of: now, calendar: calendar)
        var end = AssistantArgumentParser.parseDate(arguments["endDate"])
            ?? LocalDay.interval(containing: now, calendar: calendar).end
        // A plain date as the end means through that whole day, so
        // "2026-10-23" to "2026-10-23" is the 23rd, as people mean it.
        if let raw = arguments["endDate"]?.stringValue?.trimmingCharacters(in: .whitespaces),
           raw.count == 10, let next = calendar.date(byAdding: .day, value: 1, to: end) {
            end = next
        }

        guard end > start else {
            throw AssistantToolError.malformedArguments(
                tool: AssistantTool.queryEntries.rawValue,
                detail: "endDate must be after startDate")
        }

        let entries = context.fetchEntries(from: start, to: end)
        let total = LocalDay.total(entries)

        struct Payload: Encodable {
            struct Row: Encodable {
                let id: String
                let name: String
                let consumedAt: String
                let quantity: Double
                let unit: String
                let calories: Double
                let protein: Double
                let carbs: Double
                let fat: Double
                let fibre: Double
                /// A composite entry's components, in addFoodEntry's own item
                /// shape, so "the same as yesterday" can be logged again exactly.
                let ingredients: [SavedIngredientRow]?
            }
            let startDate: String
            let endDate: String
            let entryCount: Int
            let totals: [String: Double]
            let entries: [Row]
        }

        let payload = Payload(
            startDate: AssistantArgumentParser.isoFormatter.string(from: start),
            endDate: AssistantArgumentParser.isoFormatter.string(from: end),
            entryCount: entries.count,
            totals: ["calories": total.calories.rounded(),
                     "protein": total.protein.rounded(),
                     "carbs": total.carbs.rounded(),
                     "fat": total.fat.rounded(),
                     "fibre": total.fibre.rounded()],
            entries: entries.map { entry in
                .init(id: entry.id.uuidString,
                      name: entry.name,
                      consumedAt: AssistantArgumentParser.isoFormatter
                          .string(from: entry.consumedAt),
                      quantity: entry.quantity,
                      unit: entry.unitRaw,
                      calories: entry.total.calories.rounded(),
                      protein: entry.total.protein.rounded(),
                      carbs: entry.total.carbs.rounded(),
                      fat: entry.total.fat.rounded(),
                      fibre: entry.total.fibre.rounded(),
                      ingredients: entry.isComposite
                          ? entry.orderedIngredients.map(Self.ingredientRow) : nil)
            })

        return try encode(payload)
    }

    /// One saved component as addFoodEntry would take it. Weighed components
    /// get per-100 g figures; ones counted otherwise give only their total.
    private static func ingredientRow(_ item: IngredientItem) -> SavedIngredientRow {
        let isWeighed = (item.unit == .gram || item.unit == .millilitre) && item.servingSize > 0
        let per100g = isWeighed ? item.nutritionPerServing * (100 / item.servingSize) : nil
        func round1(_ value: Double?) -> Double? { value.map { ($0 * 10).rounded() / 10 } }
        return .init(name: item.name,
                     grams: isWeighed ? item.quantity : nil,
                     amount: "\(AppFormatters.quantity(item.quantity, unit: item.unit)) "
                        + item.unit.shortLabel,
                     kcalPer100g: round1(per100g?.calories),
                     proteinPer100g: round1(per100g?.protein),
                     carbsPer100g: round1(per100g?.carbs),
                     fatPer100g: round1(per100g?.fat),
                     fibrePer100g: round1(per100g?.fibre),
                     kcal: item.total.calories.rounded())
    }

    /// The figures a card would show for these foods, with nothing logged, so
    /// what the assistant says matches the card it later proposes.
    private func calculateNutrition(arguments: [String: JSONValue]) throws -> String {
        struct Food: Encodable {
            struct Item: Encodable {
                let name: String
                let grams: Double
                let calories: Double
                let source: String
            }
            let name: String
            let calories: Double
            let protein: Double
            let carbs: Double
            let fat: Double
            let fibre: Double
            let items: [Item]
        }
        let foods = try Self.foods(in: arguments).map { food -> Food in
            let draft = try proposeDraft(food)
            let total = draft.total
            let scale = draft.isComposite
                ? NutritionMath.scaleFactor(quantity: draft.quantity, servingSize: draft.servingSize)
                : 1
            let items = draft.isComposite
                ? draft.ingredients
                : [IngredientDraft(name: draft.name, quantity: draft.quantity,
                                   servingSize: draft.servingSize, unit: draft.unit,
                                   nutritionPerServing: draft.nutritionPerServing,
                                   provenance: draft.provenance ?? .modelEstimate)]
            return Food(name: draft.name,
                        calories: total.calories.rounded(),
                        protein: total.protein.rounded(),
                        carbs: total.carbs.rounded(),
                        fat: total.fat.rounded(),
                        fibre: total.fibre.rounded(),
                        items: items.map {
                            .init(name: $0.name, grams: ($0.quantity * scale),
                                  calories: ($0.total.calories * scale).rounded(),
                                  source: $0.provenance.isEstimate ? "estimate"
                                      : $0.provenance.displayName)
                        })
        }
        return try encode(["foods": foods])
    }

    private func getTrends(arguments: [String: JSONValue]) throws -> String {
        let scale = AssistantArgumentParser.parseTrendScale(arguments["timeframe"])
        let now = Date.now
        let periods = min(AssistantTool.maxTrendPeriods,
                          max(1, Int(arguments["periods"]?.doubleValue ?? Double(scale.bucketCount))))

        let intervals = TrendAggregator.intervals(scale: scale, endingOn: now,
                                                   count: periods,
                                                   calendar: calendar)
        guard let windowStart = intervals.first?.start,
              let windowEnd = intervals.last?.end else {
            return try encode(["buckets": [String]()])
        }

        let entries = context.fetchEntries(from: windowStart, to: windowEnd)
        let buckets = TrendAggregator.buckets(entries: entries, scale: scale,
                                               endingOn: now, count: periods, calendar: calendar)
        // Each period and day is judged against the ranges in force then.
        let allTargets = context.fetchNutritionTargets()
        func rangesOn(_ date: Date) -> NutritionTargetRanges? {
            allTargets.effective(on: date, calendar: calendar)?.ranges
        }

        // Each logged day's totals: weekly and monthly views need more than
        // one average per period - how consistently each range was met.
        let dayTotals = Dictionary(grouping: entries) {
            LocalDay.start(of: $0.consumedAt, calendar: calendar)
        }.mapValues { $0.reduce(Nutrition.zero) { $0 + $1.total } }

        struct Payload: Encodable {
            struct Bucket: Encodable {
                let label: String
                let startDate: String
                let hasData: Bool
                let isSparse: Bool
                let daysWithEntries: Int
                let elapsedDays: Int
                let calories: Double
                let protein: Double
                let carbs: Double
                let fat: Double
                let fibre: Double
                let states: [String: String]?
                /// Per nutrient, how many logged days were under, within or over.
                let dayStates: [String: [String: Int]]?
            }
            struct Summary: Encodable {
                let daysLogged: Int
                let averagePerLoggedDay: [String: Double]
                let weekdayAverage: [String: Double]?
                let weekendAverage: [String: Double]?
                let dayStates: [String: [String: Int]]?
            }
            let timeframe: String
            let plots: String
            let buckets: [Bucket]
            let summary: Summary
        }

        func averages(_ days: [Nutrition]) -> [String: Double]? {
            guard !days.isEmpty else { return nil }
            let total = days.reduce(Nutrition.zero, +)
            let count = Double(days.count)
            return Dictionary(uniqueKeysWithValues: Nutrient.allCases.map {
                ($0.rawValue, (total[$0] / count).rounded())
            })
        }

        func tallies(_ days: [(day: Date, total: Nutrition)]) -> [String: [String: Int]]? {
            guard !days.isEmpty, days.contains(where: { rangesOn($0.day) != nil }) else { return nil }
            return Dictionary(uniqueKeysWithValues: Nutrient.allCases.map { nutrient in
                var counts = ["under": 0, "within": 0, "over": 0]
                for day in days {
                    guard let ranges = rangesOn(day.day) else { continue }
                    counts[ranges[nutrient].state(consumed: day.total[nutrient]).rawValue,
                           default: 0] += 1
                }
                return (nutrient.rawValue, counts)
            })
        }

        func days(in interval: DateInterval) -> [(day: Date, total: Nutrition)] {
            // Half-open: the next period's first day starts exactly at `end`.
            dayTotals.filter { $0.key >= interval.start && $0.key < interval.end }
                .map { (day: $0.key, total: $0.value) }
        }

        let allDays = Array(dayTotals.values)
        let datedDays = dayTotals.map { (day: $0.key, total: $0.value) }
        let weekend = dayTotals.filter { calendar.isDateInWeekend($0.key) }.map(\.value)
        let weekday = dayTotals.filter { !calendar.isDateInWeekend($0.key) }.map(\.value)
        let summary = Payload.Summary(daysLogged: allDays.count,
                                      averagePerLoggedDay: averages(allDays) ?? [:],
                                      weekdayAverage: averages(weekday),
                                      weekendAverage: averages(weekend),
                                      dayStates: tallies(datedDays))

        let dateFormatter = DateFormatter()
        dateFormatter.calendar = calendar
        // A formatter ignores its calendar's time zone and uses the device's
        // unless told otherwise (UTC on CI), which can shift the date by a day.
        dateFormatter.timeZone = calendar.timeZone
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"

        let payload = Payload(
            timeframe: scale.rawValue,
            plots: scale.plotsDailyAverage ? "daily average" : "daily total",
            buckets: buckets.map { bucket in
                let value = bucket.plotValue(for: scale)
                var states: [String: String]?
                // The range in force on the period's last day so far.
                let lastDay = min(bucket.interval.end.addingTimeInterval(-1), now)
                if let ranges = rangesOn(lastDay), bucket.hasData {
                    states = Dictionary(uniqueKeysWithValues: Nutrient.allCases.map {
                        ($0.rawValue, ranges[$0].state(consumed: value[$0]).rawValue)
                    })
                }
                return .init(label: bucket.label,
                             startDate: dateFormatter.string(from: bucket.interval.start),
                             hasData: bucket.hasData,
                             isSparse: bucket.isSparse,
                             daysWithEntries: bucket.daysWithEntries,
                             elapsedDays: bucket.elapsedDays,
                             calories: value.calories.rounded(),
                             protein: value.protein.rounded(),
                             carbs: value.carbs.rounded(),
                             fat: value.fat.rounded(),
                             fibre: value.fibre.rounded(),
                             states: states,
                             dayStates: scale == .daily ? nil : tallies(days(in: bucket.interval)))
            },
            summary: summary)

        return try encode(payload)
    }

    // MARK: Write proposals (still no writes)

    /// One card per food. A call listing several separate foods in `foods`
    /// gives each its own card, with ids "<call id>#1", "#2", ...; a single
    /// food (or the older name + items form) keeps the call id.
    private func proposeAdd(call: AssistantToolCall) throws -> [PendingAssistantWrite] {
        let foods = Self.foods(in: call.arguments)
        return try foods.enumerated().map { index, arguments in
            let id = foods.count == 1 ? call.id : "\(call.id)#\(index + 1)"
            return PendingAssistantWrite(id: id, tool: .addFoodEntry,
                                         action: .add(try proposeDraft(arguments)))
        }
    }

    /// The separate foods in an add call. Each inherits the call-wide time
    /// when it has none of its own.
    static func foods(in arguments: [String: JSONValue]) -> [[String: JSONValue]] {
        guard let list = arguments["foods"]?.arrayValue, !list.isEmpty else { return [arguments] }
        return list.compactMap(\.objectValue).map { food in
            var food = food
            if food["consumedAt"] == nil, let shared = arguments["consumedAt"] {
                food["consumedAt"] = shared
            }
            return food
        }
    }

    private func proposeDraft(_ arguments: [String: JSONValue]) throws -> FoodEntryDraft {
        try AssistantArgumentParser.checkItems(arguments["items"], tool: .addFoodEntry)
        try Self.checkLabelFigures(arguments["items"], tool: .addFoodEntry)
        let items = AssistantArgumentParser.parseItems(arguments["items"]) ?? []
        try Self.requireNutrition(items, tool: .addFoodEntry)
        return try AssistantArgumentParser.parseAdd(arguments: arguments)
    }

    // MARK: Sanity checks on the model's figures

    /// Words for drinks and foods that really have next to no energy, so zero
    /// figures for them are believable.
    static let nearZeroEnergyWords: Set<String> = [
        "water", "tea", "coffee", "americano", "espresso", "diet", "zero", "sparkling",
        "ice", "unsweetened", "sugarless"
    ]

    /// Items with no energy at all - no figures from the model - would log as
    /// 0 kcal. The model is asked to supply them.
    static func requireNutrition(_ items: [IngredientDraft], tool: AssistantTool) throws {
        let missing = items.filter { item in
            let value = item.nutritionPerServing
            guard value.calories <= 0, value.energyFromMacros <= 0 else { return false }
            let words = Set(item.name.lowercased().split { !$0.isLetter }.map(String.init))
            return words.isDisjoint(with: nearZeroEnergyWords)
        }.map(\.name)
        guard !missing.isEmpty else { return }
        throw AssistantToolError.malformedArguments(
            tool: tool.rawValue,
            detail: "no nutrition figures for \(missing.joined(separator: ", ")). Send "
                + "kcalPer100g, proteinPer100g, carbsPer100g and fatPer100g for each - for a "
                + "brand, the figures from lookUpProductNutrition with nutritionSource \"brand\"")
    }

    /// Label and brand figures are used exactly as given, so they must be
    /// complete and add up: a label always states energy, protein, carbs and
    /// fat, and its energy is close to 4/4/9 kcal per gram of them. A missing
    /// value (e.g. protein left out, showing as 0 g) or a big mismatch means the
    /// label was misread, and the model is asked to read it again.
    static func checkLabelFigures(_ itemsValue: JSONValue?, tool: AssistantTool) throws {
        var problems: [String] = []
        for value in itemsValue?.arrayValue ?? [] {
            guard let item = value.objectValue,
                  let source = item["nutritionSource"]?.stringValue?.lowercased(),
                  source == "label" || source == "brand" else { continue }
            let name = item["name"]?.stringValue ?? "an item"
            let keys = ["kcalPer100g", "proteinPer100g", "carbsPer100g", "fatPer100g"]
            let absent = keys.filter { item[$0]?.doubleValue == nil }
            if !absent.isEmpty {
                problems.append("\(name) is missing \(absent.joined(separator: ", "))")
                continue
            }
            let kcal = item["kcalPer100g"]?.doubleValue ?? 0
            let fromMacros = 4 * (item["proteinPer100g"]?.doubleValue ?? 0)
                + 4 * (item["carbsPer100g"]?.doubleValue ?? 0)
                + 9 * (item["fatPer100g"]?.doubleValue ?? 0)
            if kcal > 20, abs(kcal - fromMacros) / kcal > Self.labelEnergyTolerance {
                problems.append("\(name): \(Int(kcal)) kcal doesn't match its protein, carbs "
                                + "and fat (about \(Int(fromMacros.rounded())) kcal)")
            }
        }
        guard !problems.isEmpty else { return }
        throw AssistantToolError.malformedArguments(
            tool: tool.rawValue,
            detail: "label figures look misread - \(problems.joined(separator: "; ")). Read "
                + "the label again and send every value per 100 g (convert from per serving "
                + "if needed)")
    }

    /// Before and after photos: each component has its own share eaten. The
    /// same "about 85% eaten" on every item means one share was applied to
    /// the whole meal - salmon and egg scaled down although none was left.
    /// Returns what to tell the model, or nil when the shares differ. The view
    /// model asks only once per chat: a plate shared half and half really is
    /// 50% of everything.
    static func uniformEatenShareProblem(in arguments: [String: JSONValue]) -> String? {
        let items = foods(in: arguments).flatMap { $0["items"]?.arrayValue ?? [] }
        let names = items.compactMap { $0.objectValue?["name"]?.stringValue }
        let shares = names.compactMap(eatenShare(in:))
        guard shares.count >= 3, Set(shares).count == 1, let share = shares.first, share < 100 else {
            return nil
        }
        return "Every item says about \(share)% eaten - one share for the whole meal. Look at the "
            + "after photo again component by component: anything not visible there was eaten "
            + "in full (plain name, full grams); only the parts with food left get a share. If "
            + "every part really was eaten to the same share (a shared plate), send it again "
            + "unchanged. Nothing was logged."
    }

    /// "Brown rice (about 85% eaten)" -> 85.
    static func eatenShare(in name: String) -> Int? {
        guard let range = name.range(of: #"(\d{1,3})\s*%\s*eaten"#, options: .regularExpression)
        else { return nil }
        return Int(name[range].prefix { $0.isNumber })
    }

    /// Fibre, sugar alcohols and rounding make real labels differ from 4/4/9
    /// a little, but rarely by this much.
    static let labelEnergyTolerance = 0.3

    // MARK: Profile, ranges and health notes

    /// New profile values, checked against believable bounds, with a line per
    /// change for the card.
    private func proposeProfile(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let tool = AssistantTool.updateProfile.rawValue
        guard let profile = context.loadUserProfile() else {
            throw AssistantToolError.malformedArguments(tool: tool, detail: "there is no profile yet")
        }
        let arguments = call.arguments
        var update = ProfileUpdate(lines: [], reason: arguments["reason"]?.stringValue)

        func number(_ key: String, in range: ClosedRange<Double>) throws -> Double? {
            guard let value = arguments[key]?.doubleValue else { return nil }
            guard range.contains(value) else {
                throw AssistantToolError.malformedArguments(
                    tool: tool, detail: "\(key) must be between \(Int(range.lowerBound)) and "
                        + "\(Int(range.upperBound))")
            }
            return (value * 10).rounded() / 10
        }
        if let weight = try number("weightKg", in: 30...300), weight != profile.weightKg {
            update.weightKg = weight
            update.lines.append("Weight \(AppFormatters.amount(profile.weightKg)) -> "
                                + "\(AppFormatters.amount(weight)) kg")
        }
        if let height = try number("heightCm", in: 120...230), height != profile.heightCm {
            update.heightCm = height
            update.lines.append("Height \(AppFormatters.amount(profile.heightCm)) -> "
                                + "\(AppFormatters.amount(height)) cm")
        }
        if let target = try number("targetWeightKg", in: 30...300),
           target != profile.targetWeightKg {
            update.targetWeightKg = target
            let old = profile.targetWeightKg.map { "\(AppFormatters.amount($0)) kg" } ?? "none"
            update.lines.append("Target weight \(old) -> \(AppFormatters.amount(target)) kg")
        }
        if let raw = arguments["goal"]?.stringValue, let goal = FitnessGoal(rawValue: raw),
           goal != profile.goal {
            update.goal = goal
            update.lines.append("Goal \(profile.goal.displayName) -> \(goal.displayName)")
        }
        if let raw = arguments["activityLevel"]?.stringValue,
           let activity = ActivityLevel(rawValue: raw), activity != profile.activity {
            update.activity = activity
            update.lines.append("Activity \(profile.activity.displayName) -> \(activity.displayName)")
        }
        guard !update.lines.isEmpty else {
            throw AssistantToolError.malformedArguments(
                tool: tool, detail: "nothing to change - every value given is already the profile's")
        }
        return PendingAssistantWrite(id: call.id, tool: .updateProfile, action: .profile(update))
    }

    /// New bounds for the nutrients given; the rest stay as they are. Kept as
    /// set by hand, so a later profile change doesn't recalculate them away.
    private func proposeRanges(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let tool = AssistantTool.updateDailyRanges.rawValue
        guard let target = context.loadNutritionTarget() else {
            throw AssistantToolError.malformedArguments(tool: tool, detail: "there are no daily ranges yet")
        }
        let raw = (call.arguments["ranges"]?.arrayValue ?? []).compactMap(\.objectValue)
        var changes: [RangesUpdate.Change] = []
        for item in raw {
            guard let name = item["nutrient"]?.stringValue, let nutrient = Nutrient(rawValue: name),
                  let min = item["min"]?.doubleValue, let max = item["max"]?.doubleValue else {
                throw AssistantToolError.malformedArguments(
                    tool: tool, detail: "each range needs a nutrient, a min and a max")
            }
            let ceiling: Double = nutrient == .calories ? 6000 : 600
            guard min >= 0, max > min, max <= ceiling else {
                throw AssistantToolError.malformedArguments(
                    tool: tool, detail: "\(name): min must be below max, and max at most "
                        + "\(Int(ceiling))")
            }
            // The same safety floor the app's own calculation keeps to.
            let floor = NutritionTargetCalculator.calorieFloor(
                for: context.loadUserProfile()?.sex ?? .female)
            if nutrient == .calories, min < floor {
                throw AssistantToolError.malformedArguments(
                    tool: tool, detail: "calories min can't go below \(Int(floor)) kcal")
            }
            let old = target.ranges[nutrient]
            let new = old.withManualMin(min.rounded()).withManualMax(max.rounded())
            changes.append(.init(nutrient: name, old: old, new: new))
        }
        guard !changes.isEmpty else {
            throw AssistantToolError.malformedArguments(tool: tool, detail: "ranges is empty")
        }
        return PendingAssistantWrite(
            id: call.id, tool: .updateDailyRanges,
            action: .ranges(RangesUpdate(changes: changes,
                                         reason: call.arguments["reason"]?.stringValue)))
    }

    /// The full list of health notes to keep.
    private func proposeHealthNotes(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let raw = (call.arguments["notes"]?.arrayValue ?? []).compactMap(\.objectValue)
        let notes = raw.compactMap { item -> HealthNote? in
            guard let condition = item["condition"]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !condition.isEmpty else { return nil }
            let guidance = (item["guidance"]?.arrayValue ?? []).compactMap(\.stringValue)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return HealthNote(condition: condition,
                              details: item["details"]?.stringValue ?? "",
                              guidance: guidance)
        }
        guard notes.count == raw.count else {
            throw AssistantToolError.malformedArguments(
                tool: AssistantTool.saveHealthNotes.rawValue, detail: "every note needs a condition")
        }
        return PendingAssistantWrite(
            id: call.id, tool: .saveHealthNotes,
            action: .healthNotes(HealthNotesUpdate(notes: notes,
                                                   reason: call.arguments["reason"]?.stringValue)))
    }

    /// "The same as on the 23rd": a card holding an exact copy of a logged
    /// entry - every ingredient, portion and figure - at the new time. The app
    /// copies it, so nothing depends on the model retyping the ingredients.
    private func proposeRepeat(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let id = try AssistantArgumentParser.parseEntryID(call.arguments["id"])
        guard let entry = context.fetchEntry(id: id) else {
            throw AssistantToolError.entryNotFound(id: id.uuidString)
        }
        let consumedAt = AssistantArgumentParser.parseDate(call.arguments["consumedAt"]) ?? .now
        // Food can't be eaten in the future; a time ahead of now is a date
        // the model worked out wrongly.
        if consumedAt.timeIntervalSinceNow > 15 * 60 {
            throw AssistantToolError.malformedArguments(
                tool: AssistantTool.repeatFoodEntry.rawValue,
                detail: "consumedAt is in the future - use localDate, yesterdayDate and "
                    + "localTime from the context, or omit it for now")
        }
        let draft: FoodEntryDraft
        if let quantity = call.arguments["quantity"]?.doubleValue {
            guard quantity > 0, quantity <= AssistantArgumentParser.maximumItemGrams else {
                throw AssistantToolError.malformedArguments(
                    tool: AssistantTool.repeatFoodEntry.rawValue,
                    detail: "quantity must be a positive number in the saved entry's unit")
            }
            draft = FoodEntryDraft(entry: entry).repeated(at: consumedAt, quantity: quantity)
        } else {
            let servings = call.arguments["servings"]?.doubleValue ?? 1
            guard servings > 0, servings <= 20 else {
                throw AssistantToolError.malformedArguments(
                    tool: AssistantTool.repeatFoodEntry.rawValue,
                    detail: "servings must be a positive number, 1 for the same amount as before")
            }
            draft = FoodEntryDraft(entry: entry).repeated(at: consumedAt, servings: servings)
        }
        return PendingAssistantWrite(id: call.id, tool: .repeatFoodEntry, action: .add(draft))
    }

    private func proposeEdit(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let id = try AssistantArgumentParser.parseEntryID(call.arguments["id"])

        // The entry may have been deleted in another session since the model
        // last saw the context (spec section 34).
        guard let entry = context.fetchEntry(id: id) else {
            throw AssistantToolError.entryNotFound(id: id.uuidString)
        }

        // Start from the entry as it is and apply only the fields provided, so
        // an edit that mentions one field does not blank the rest.
        var draft = FoodEntryDraft(entry: entry)
        let arguments = call.arguments

        if let name = arguments["name"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            draft.name = name
        }
        if let consumedAt = AssistantArgumentParser.parseDate(arguments["consumedAt"]) {
            draft.consumedAt = consumedAt
        }

        try AssistantArgumentParser.checkItems(arguments["items"], tool: .editFoodEntry)
        try Self.checkLabelFigures(arguments["items"], tool: .editFoodEntry)
        if let items = AssistantArgumentParser.parseItems(arguments["items"]) {
            try Self.requireNutrition(items, tool: .editFoodEntry)
            // A new component list - e.g. with an ingredient the user forgot -
            // replaces what's in the food, and the totals follow from it.
            AssistantArgumentParser.setComponents(Self.keepingKnownFigures(items, from: draft),
                                                  on: &draft)
            if let count = AssistantArgumentParser.parseCount(arguments["count"]),
               let countUnit = AssistantArgumentParser.parseCountUnit(arguments["unit"]) {
                draft.splitIntoUnits(count: count, unit: countUnit)
            }
        } else {
            applyAmountAndNutrition(arguments, to: &draft)
        }

        return PendingAssistantWrite(id: call.id, tool: .editFoodEntry,
                                     action: .edit(entryID: id, draft: draft,
                                                   originalName: entry.name))
    }

    /// Components that were already in the entry keep their identity and
    /// figures - which may have been corrected by hand - and take only the new
    /// amount. Everything else uses the figures the model sent.
    static func keepingKnownFigures(_ items: [IngredientDraft],
                                    from draft: FoodEntryDraft) -> [IngredientDraft] {
        var existing = draft.ingredients.filter { $0.unit == .gram }
        return items.map { item in
            // Newly given label figures replace whatever was there before.
            guard !item.provenance.isDeclared else { return item }
            let key = item.name.trimmingCharacters(in: .whitespaces).lowercased()
            guard let index = existing.firstIndex(where: {
                $0.name.trimmingCharacters(in: .whitespaces).lowercased() == key
            }) else { return item }
            var kept = existing.remove(at: index)
            kept.quantity = item.quantity
            return kept
        }
    }

    /// An edit without a component list: amount, unit and - for a simple
    /// food only - the nutrition figures.
    private func applyAmountAndNutrition(_ arguments: [String: JSONValue],
                                         to draft: inout FoodEntryDraft) {
        if let quantity = arguments["quantity"]?.doubleValue, quantity > 0 {
            draft.quantity = quantity
        }
        if let servingSize = arguments["servingSize"]?.doubleValue, servingSize > 0 {
            draft.servingSize = servingSize
        }
        if let unit = AssistantArgumentParser.parseUnit(arguments["unit"]) {
            draft.unit = unit
        }

        // Nutrition fields are only touched for a simple food: rewriting the
        // parent's figures on a composite food would silently detach it from its
        // ingredients.
        if !draft.isComposite {
            var nutrition = draft.nutritionPerServing
            if let value = arguments["calories"]?.doubleValue { nutrition.calories = value }
            if let value = arguments["protein"]?.doubleValue { nutrition.protein = value }
            if let value = arguments["carbs"]?.doubleValue { nutrition.carbs = value }
            if let value = arguments["fat"]?.doubleValue { nutrition.fat = value }
            if let value = arguments["fibre"]?.doubleValue { nutrition.fibre = value }
            draft.nutritionPerServing = nutrition.sanitised
        }
    }

    private func proposeDelete(call: AssistantToolCall) throws -> PendingAssistantWrite {
        let id = try AssistantArgumentParser.parseEntryID(call.arguments["id"])
        guard let entry = context.fetchEntry(id: id) else {
            throw AssistantToolError.entryNotFound(id: id.uuidString)
        }
        return PendingAssistantWrite(id: call.id, tool: .deleteFoodEntry,
                                     action: .delete(entryID: id,
                                                     name: entry.name,
                                                     calories: entry.total.calories))
    }

    // MARK: Commit (the only method that writes)

    /// Applies a write the user explicitly confirmed. Returns the JSON result to
    /// send back to the model.
    @discardableResult
    func commit(_ write: PendingAssistantWrite) throws -> String {
        switch write.action {
        case .add(let draft):
            let entry = draft.makeEntry()
            context.insert(entry)
            try context.save()
            // The app's own totals, so the model quotes these rather than a
            // figure it made up.
            struct Added: Encodable {
                let status = "added"
                let id: String
                let name: String
                let calories: Double
                let protein: Double
                let carbs: Double
                let fat: Double
            }
            let total = entry.total
            return try encode(Added(id: entry.id.uuidString, name: entry.name,
                                    calories: total.calories.rounded(),
                                    protein: total.protein.rounded(),
                                    carbs: total.carbs.rounded(),
                                    fat: total.fat.rounded()))

        case .edit(let entryID, let draft, _):
            guard let entry = context.fetchEntry(id: entryID) else {
                throw AssistantToolError.entryNotFound(id: entryID.uuidString)
            }
            draft.apply(to: entry, in: context)
            try context.save()
            return try encode(["status": "updated",
                               "id": entry.id.uuidString,
                               "name": entry.name])

        case .delete(let entryID, let name, _):
            guard let entry = context.fetchEntry(id: entryID) else {
                throw AssistantToolError.entryNotFound(id: entryID.uuidString)
            }
            if let photoPath = entry.photoPath {
                ImageStore.delete(relativePath: photoPath)
            }
            context.delete(entry)
            try context.save()
            return try encode(["status": "deleted", "name": name])

        case .profile(let update):
            guard let profile = context.loadUserProfile() else {
                throw AssistantToolError.malformedArguments(
                    tool: AssistantTool.updateProfile.rawValue, detail: "there is no profile")
            }
            let maintenanceBefore = NutritionTargetCalculator.calculate(profile: profile).tdee
            if let weight = update.weightKg { profile.weightKg = weight }
            if let height = update.heightCm { profile.heightCm = height }
            if let target = update.targetWeightKg { profile.targetWeightKg = target }
            if let goal = update.goal { profile.goal = goal }
            if let activity = update.activity { profile.activity = activity }
            // Recalculates the ranges, keeping any set by hand, and saves.
            TargetUpdater.update(for: profile, in: context, previousMaintenance: maintenanceBefore)
            return try encode(["status": "updated",
                               "detail": "Profile updated: " + update.lines.joined(separator: "; ")
                                   + ". Daily ranges recalculated; the new ranges are in the "
                                   + "context of the next message."])

        case .ranges(let update):
            guard let target = context.loadNutritionTarget() else {
                throw AssistantToolError.malformedArguments(
                    tool: AssistantTool.updateDailyRanges.rawValue, detail: "there are no ranges")
            }
            var ranges = target.ranges
            for change in update.changes {
                guard let nutrient = Nutrient(rawValue: change.nutrient) else { continue }
                ranges[nutrient] = change.new
            }
            // From today on only: earlier days keep their ranges.
            context.saveTargetRanges(ranges)
            try context.save()
            return try encode(["status": "updated",
                               "detail": "Daily ranges changed: " + update.changes.map {
                                   "\($0.nutrient) \(AppFormatters.range($0.new))"
                               }.joined(separator: "; ")])

        case .healthNotes(let update):
            HealthNotesStore.shared.save(update.notes)
            return try encode(["status": "saved",
                               "detail": "Health notes saved: "
                                   + update.notes.map(\.condition).joined(separator: ", ")])
        }
    }

    /// Result sent back to the model when the user declines
    /// (spec section 34).
    func declinedResult(for write: PendingAssistantWrite) -> String {
        let action: String = switch write.action {
        case .add: "add"
        case .edit: "edit"
        case .delete: "delete"
        case .profile: "profile change"
        case .ranges: "range change"
        case .healthNotes: "health notes"
        }
        return (try? encode([
            "status": "declined",
            "detail": "The user declined the proposed \(action). Nothing was changed. "
                + "Do not retry unless they ask again."
        ])) ?? "{\"status\":\"declined\"}"
    }

    private func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(value)
        return String(decoding: data, as: UTF8.self)
    }
}

/// A saved entry's component as queryEntries lists it, in addFoodEntry's own
/// item shape, so "the same as yesterday" can be logged again exactly.
private struct SavedIngredientRow: Encodable {
    let name: String
    /// Grams (or ml) eaten; nil for a component counted in pieces or
    /// servings, whose amount is in `amount`.
    let grams: Double?
    let amount: String
    let kcalPer100g: Double?
    let proteinPer100g: Double?
    let carbsPer100g: Double?
    let fatPer100g: Double?
    let fibrePer100g: Double?
    let kcal: Double
    let nutritionSource = "saved"
}
